import AppKit

/// What the main window shows, chosen in the sidebar (shared with the iPad's sidebar).
typealias MacPlace = LibraryPlace

/// The window's content: a sidebar of glass over the content (as Photos: the content pane reaches
/// under it, its pages keep clear of it). A grid's media viewer covers the pages, 浏览's the whole window.
final class MacRootViewController: NSViewController {
    /// The content's split item (its title bar separator follows the page: none on the settings).
    private(set) var mainItem: NSSplitViewItem?
    let split = NSSplitViewController()
    let sidebar = MacSidebarViewController()
    let content: MacContentController
    /// The media viewer opened (true) or closed (false); the window updates its toolbar chrome.
    var onViewerChanged: ((Bool) -> Void)?

    init(feed: MacFeedViewController) {
        content = MacContentController(feed: feed)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 1180, height: 820))
        let side = NSSplitViewItem(sidebarWithViewController: sidebar)
        side.minimumThickness = 190
        side.maximumThickness = 320
        // the sidebar is always there: no button, menu item or narrow window folds it away
        side.canCollapse = false
        // the content gives way when the window resizes or its page changes, not the sidebar
        side.holdingPriority = .init(rawValue: 260)
        let main = NSSplitViewItem(viewController: content)
        mainItem = main
        main.minimumThickness = 480
        main.canCollapse = false
        // the pane reaches under the sidebar's glass (its safe area keeps the pages clear of it):
        // what a grid draws past its edge while zooming shows through the glass, as in Photos
        main.automaticallyAdjustsSafeAreaInsets = true
        split.addSplitViewItem(side)
        split.addSplitViewItem(main)
        split.splitView.autosaveName = "MainSplit.v2"
        addChild(split)
        split.view.frame = view.bounds
        split.view.autoresizingMask = [.width, .height]
        view.addSubview(split.view)
        // what runs (downloads, imports, AI tagging, sync…) floats over every page, not only 浏览
        let activity = MacActivityPanel()
        activity.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(activity)
        NSLayoutConstraint.activate([
            activity.trailingAnchor.constraint(equalTo: content.view.trailingAnchor, constant: -18),
            activity.bottomAnchor.constraint(equalTo: content.view.bottomAnchor, constant: -18),
        ])
        let pet = MascotPetView(frame: view.bounds)
        content.feed.onViewer = { [weak self, weak activity, weak pet] open in
            activity?.suppressed = open
            pet?.suppressed = open
            self?.onViewerChanged?(open)
        }
        view.addSubview(pet)
        main.isCollapsed = false
        sidebar.onSelect = { [weak self] p in self?.content.show(p) }
        content.onOpenPlace = { [weak self] p in self?.sidebar.select(p) }
    }

    /// How far the sidebar reaches into the window.
    var sidebarEdge: CGFloat { sidebar.view.window == nil ? 0 : max(0, sidebar.view.convert(sidebar.view.bounds, to: split.view).maxX) }

    /// Goes somewhere: the sidebar selects it, the content follows.
    func go(_ p: MacPlace) { sidebar.select(p) }
}

// MARK: - Sidebar

/// A source list: 资料库 (浏览, 最近添加), 媒体类型, 文件夹 (all of them, then each), 其他. Counts
/// in secondary text; a folder's menu deletes it; ⇧⌘N / the 文件夹 header's menu makes one.
final class MacSidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var onSelect: ((MacPlace) -> Void)?
    private let outline = NSOutlineView()

    private final class Section { let title: String; var rows: [Row]; init(_ t: String, _ r: [Row]) { title = t; rows = r } }
    private final class Row { let place: MacPlace; let count: Int?; init(_ p: MacPlace, _ c: Int?) { place = p; count = c } }
    private var sections: [Section] = []
    private var current: MacPlace = .browse
    private var lastKey = ""

    override func loadView() {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        // (it scrolls when the window is low, but shows no scroll bar)
        scroll.hasVerticalScroller = false
        let col = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(col)
        outline.outlineTableColumn = col
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.floatsGroupRows = false
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(pulseClickedRow)
        outline.menu = NSMenu()
        outline.menu?.delegate = self
        outline.setAccessibilityIdentifier("sidebar")
        scroll.documentView = outline
        view = scroll
        reload()
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .libraryChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: ActivityCenter.statsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: LibraryPrefs.changed, object: nil)
    }

    private let reloadWork = LatestWork()
    @objc func reload() {
        reloadWork.submit { [weak self] isCurrent in
            let o = await Task.detached(priority: .userInitiated) { Core.folderOverview() }.value
            guard isCurrent() else { return }
            self?.build(o)
        }
    }

    private func build(_ o: FolderOverview?) {
        let stats = ActivityCenter.shared.stats
        let key = "\(String(describing: o))|\(stats?.bad ?? 0)|\(stats?.trashed ?? 0)|\(LibraryPrefs.aboutExtras)"
        guard key != lastKey else { return }
        lastKey = key
        var other: [Row] = [Row(.loose, nil), Row(.album, nil), Row(.favorites, nil), Row(.unreviewed, nil), Row(.reviewed, nil)]
        if LibraryPrefs.aboutExtras { other.append(Row(.bad, (stats?.bad ?? 0) > 0 ? stats?.bad : nil)) }
        other.append(Row(.trash, (stats?.trashed ?? 0) > 0 ? stats?.trashed : nil))
        sections = [
            Section(L("sidebar.library"), [Row(.browse, nil)]),
            Section(L("sidebar.mediaTypes"), [Row(.photos, o?.photos), Row(.videos, o?.videos)]),
            Section(L("place.folders"), [Row(.allFolders, nil)] + (o?.folders ?? []).map { Row(.folder($0.name), $0.count) }),
            Section(L("sidebar.other"), other),
            Section(L("sidebar.app"), [Row(.settings, nil)]),
        ]
        outline.reloadData()
        for s in sections { outline.expandItem(s) }
        // a deleted folder that was open: back to the folders
        if case .folder(let n) = current, o?.folders.contains(where: { $0.name == n }) == false { select(.allFolders); return }
        selectRow(current)
    }

    /// Selects a place (and shows it).
    func select(_ p: MacPlace) {
        current = p
        if !selectRow(p) { reload() }
        onSelect?(p)
    }

    @discardableResult
    private func selectRow(_ p: MacPlace) -> Bool {
        for s in sections { for r in s.rows where r.place == p {
            let i = outline.row(forItem: r)
            if i >= 0 { if outline.selectedRow != i { outline.selectRowIndexes([i], byExtendingSelection: false) }; return true }
        } }
        return false
    }

    // MARK: Outline

    func outlineView(_ o: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return sections.count }
        return (item as? Section)?.rows.count ?? 0
    }
    func outlineView(_ o: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return sections[index] }
        return (item as! Section).rows[index]
    }
    func outlineView(_ o: NSOutlineView, isItemExpandable item: Any) -> Bool { item is Section }
    func outlineView(_ o: NSOutlineView, isGroupItem item: Any) -> Bool { item is Section }
    func outlineView(_ o: NSOutlineView, shouldSelectItem item: Any) -> Bool { item is Row }
    // the sections always stay open: no disclosure arrows, no folding
    func outlineView(_ o: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { false }
    func outlineView(_ o: NSOutlineView, shouldCollapseItem item: Any) -> Bool { false }

    func outlineView(_ o: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let s = item as? Section {
            let v = o.makeView(withIdentifier: .init("header"), owner: self) as? NSTableCellView ?? {
                let c = NSTableCellView()
                c.identifier = .init("header")
                let t = NSTextField(labelWithString: "")
                t.translatesAutoresizingMaskIntoConstraints = false
                c.addSubview(t)
                c.textField = t
                NSLayoutConstraint.activate([t.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2), t.centerYAnchor.constraint(equalTo: c.centerYAnchor)])
                return c
            }()
            v.textField?.stringValue = s.title
            return v
        }
        guard let r = item as? Row else { return nil }
        let v = o.makeView(withIdentifier: .init("row"), owner: self) as? SidebarCell ?? SidebarCell()
        v.identifier = .init("row")
        let tint: NSColor? = r.place == .bad ? .systemRed : nil
        v.set(title: r.place.title, symbol: r.place.symbol, count: r.count, tint: tint)
        v.setAccessibilityIdentifier("side-" + r.place.id)
        return v
    }

    func outlineViewSelectionDidChange(_ n: Notification) {
        guard let r = outline.item(atRow: outline.selectedRow) as? Row, r.place != current else { return }
        pulseRow(outline.selectedRow)
        current = r.place
        onSelect?(r.place)
    }

    @objc private func pulseClickedRow() {
        pulseRow(outline.clickedRow)
        if outline.clickedRow >= 0, let r = outline.item(atRow: outline.clickedRow) as? Row, r.place == current {
            onSelect?(r.place)
        }
    }

    private func pulseRow(_ row: Int) {
        guard row >= 0, Mascot.isOn, let place = (outline.item(atRow: row) as? Row)?.place,
              let name = Mascot.name(for: place) else { return }
        (outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell)?.pulse(name)
    }

    /// A row's menu: a folder can be deleted; the 文件夹 rows offer a new one.
    private func menuFor(row i: Int) -> NSMenu {
        let m = NSMenu()
        let item = i >= 0 ? outline.item(atRow: i) : nil
        if let r = item as? Row, case .folder(let n) = r.place {
            m.addItem(ClosureMenuItem(L("folder.renameShort")) { [weak self] in
                MacFolderActions.rename(n, in: self?.view.window) { new in if self?.current == .folder(n) { self?.select(.folder(new)) } }
            })
            m.addItem(ClosureMenuItem(L("folder.deleteNamed", n)) { [weak self] in MacFolderActions.delete(n, in: self?.view.window) })
        }
        if item == nil || (item as? Row)?.place == .allFolders || (item as? Row)?.place.folderName != nil || (item as? Section)?.title == L("place.folders") {
            if !m.items.isEmpty { m.addItem(.separator()) }
            m.addItem(ClosureMenuItem(L("common.newFolderEllipsis")) { [weak self] in MacFolderActions.create(in: self?.view.window) })
        }
        return m
    }
}

extension MacSidebarViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for it in menuFor(row: outline.clickedRow).items { it.menu?.removeItem(it); menu.addItem(it) }
    }
}

/// A sidebar row: symbol, title, and a count on the trailing side.
private final class SidebarCell: NSTableCellView {
    private let icon = NSImageView()
    private var normalIcon: NSImage?
    private var press: MascotPulse?
    private let title = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        count.textColor = .secondaryLabelColor
        count.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        count.alignment = .right
        for v in [icon, title, count] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        imageView = icon
        textField = title
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6), title.centerYAnchor.constraint(equalTo: centerYAnchor),
            count.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 6),
            count.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), count.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(title t: String, symbol: String, count c: Int?, tint: NSColor?) {
        title.stringValue = t
        press?.cancel()
        normalIcon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.image = normalIcon
        icon.contentTintColor = tint     // nil: the accent colour, as sidebar icons should be
        count.stringValue = c.map { "\($0)" } ?? ""
        count.isHidden = c == nil
        setAccessibilityLabel(c.map { L("format.commaJoin", t, $0) } ?? t)
    }

    func pulse(_ name: String) {
        press?.cancel()
        guard let normalIcon else { return }
        press = MascotPulse(name, side: 20, normal: normalIcon, show: { [weak self] in self?.icon.image = $0 })
    }
}

// MARK: - Content

/// The content beside the sidebar: 浏览, or a grid of a collection, all folders, or the
/// recycle bin. 浏览 stays loaded underneath (its position and filters survive).
final class MacContentController: NSViewController {
    let feed: MacFeedViewController
    private(set) var place: MacPlace = .browse
    private(set) var page: MacMediaGridPage?
    private var overview: MacFoldersOverview?
    /// Every visited sidebar page stays alive in memory (hidden when inactive) so switching
    /// between places is instantaneous with no blank frame or re-query.
    private var gridPages: [MacPlace: MacMediaGridPage] = [:]
    private var foldersOverview: MacFoldersOverview?
    private var settingsSurface: NSView?
    /// The settings panel, shown here when 设置 is chosen (it lives on in the settings controller).
    var settingsPanel: MacSettingsPanel?
    private var cover: NSView?
    /// Where a grid's media viewer goes: over every page and as far as the pane, under the sidebar.
    let stage: NSView = Stage()
    private final class Stage: NSView { override func hitTest(_ p: NSPoint) -> NSView? { let v = super.hitTest(p); return v === self ? nil : v } }
    /// The place, the selection or the counts changed: the window updates its title and toolbar.
    var onChange: (() -> Void)?
    var onOpenPlace: ((MacPlace) -> Void)?

    init(feed: MacFeedViewController) {
        self.feed = feed
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(pruneDeletedFolders), name: .libraryChanged, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func pruneDeletedFolders() {
        let folderKeys = gridPages.keys.filter { $0.folderName != nil }
        guard !folderKeys.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            let live = Set(Core.folders().map(\.name))
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for key in folderKeys {
                    if let name = key.folderName, !live.contains(name), let stale = self.gridPages.removeValue(forKey: key) {
                        stale.setActive(false)
                        if self.page === stale { self.page = nil }
                        if self.cover === stale { self.cover = nil }
                        stale.removeFromSuperview()
                    }
                }
            }
        }
    }

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        addChild(feed)
        feed.view.frame = pageFrame
        feed.view.autoresizingMask = [.width, .height]
        view.addSubview(feed.view)
        stage.frame = view.bounds
        stage.autoresizingMask = [.width, .height]
        view.addSubview(stage)
    }

    /// Where a page goes: the pane less the part under the sidebar (its safe area).
    private var pageFrame: NSRect {
        let inset = min(max(0, view.safeAreaInsets.left), view.bounds.width)
        return NSRect(x: inset, y: 0, width: view.bounds.width - inset, height: view.bounds.height)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let r = pageFrame
        for v in view.subviews where v !== stage && v.frame != r { v.frame = r }
        if stage.frame != view.bounds { stage.frame = view.bounds }
    }

    func show(_ p: MacPlace) {
        if feed.isShowingViewer { feed.dismissViewerImmediately() }
        let same = p == place && (page != nil || overview != nil || p == .browse || (p == .settings && cover != nil))
        let previousPlace = place
        place = p
        guard !same else { onChange?(); return }
        page?.setActive(false)
        overview?.setActive(false)
        if previousPlace == .settings, let sp = settingsPanel { sp.didHide() }
        cover?.isHidden = true
        cover = nil
        page = nil
        overview = nil
        let v: NSView?
        if p.filter != nil || p == .trash {
            let g: MacMediaGridPage
            if let cached = gridPages[p] {
                g = cached
            } else {
                // the recycle bin is the same grid, over the binned media
                g = MacMediaGridPage(title: p.title, filter: p.filter ?? FeedFilter(), folder: p.folderName, bin: p == .trash)
                g.onOpenMedia = { [weak self, weak g] it, list in
                    self?.feed.openMedia(
                        it,
                        in: list,
                        source: { [weak g] item in g?.viewerSourceFrame(for: item) },
                        gridTransition: { [weak g] item, scrollToVisible in g?.gridTransitionInfo(for: item, scrollToVisible: scrollToVisible) },
                        setHiddenMediaId: { [weak g] mediaId in g?.setHiddenMediaId(mediaId) }
                    )
                }
                g.onShowInBrowse = { [weak self] f, _ in
                    self?.feed.showFromFolders(f, title: p.title)
                    self?.onOpenPlace?(.browse)
                }
                g.onStateChanged = { [weak self] in self?.onChange?() }
                g.onFolderRenamed = { [weak self] new in self?.onOpenPlace?(.folder(new)) }
                if p != .trash {
                    g.onRevealPost = { [weak self] it in
                        self?.onOpenPlace?(.browse)
                        self?.feed.reveal(it)
                    }
                }
                g.frame = pageFrame
                g.autoresizingMask = [.width, .height]
                view.addSubview(g, positioned: .below, relativeTo: stage)
                gridPages[p] = g
            }
            page = g
            v = g
            g.isHidden = false
            g.setActive(true)
        } else if p == .allFolders {
            let o: MacFoldersOverview
            if let cached = foldersOverview {
                o = cached
            } else {
                o = MacFoldersOverview()
                o.onOpen = { [weak self] name in self?.onOpenPlace?(.folder(name)) }
                o.frame = pageFrame
                o.autoresizingMask = [.width, .height]
                view.addSubview(o, positioned: .below, relativeTo: stage)
                foldersOverview = o
            }
            overview = o
            v = o
            o.isHidden = false
            o.setActive(true)
        } else if p == .settings, let sp = settingsPanel {
            let surface: NSView
            if let cached = settingsSurface {
                surface = cached
            } else {
                sp.embedded = true
                sp.onStackChanged = { [weak self] in self?.onChange?() }
                addChild(sp)
                // The form owns its margins. Keep the scroll view at the detail area's
                // edges so wide windows are usable and the scroller stays at the edge.
                let s = MacOpaqueView(color: .windowBackgroundColor)
                sp.view.translatesAutoresizingMaskIntoConstraints = false
                s.addSubview(sp.view)
                NSLayoutConstraint.activate([
                    sp.view.leadingAnchor.constraint(equalTo: s.leadingAnchor),
                    sp.view.trailingAnchor.constraint(equalTo: s.trailingAnchor),
                    // under the toolbar: the pages inset their content by the toolbar's safe area, and
                    // what scrolls beneath it softens into the toolbar's edge blur (System Settings)
                    sp.view.topAnchor.constraint(equalTo: s.topAnchor),
                    sp.view.bottomAnchor.constraint(equalTo: s.bottomAnchor),
                ])
                s.frame = pageFrame
                s.autoresizingMask = [.width, .height]
                view.addSubview(s, positioned: .below, relativeTo: stage)
                settingsSurface = s
                surface = s
            }
            v = surface
            surface.isHidden = false
            sp.willShow()
        } else {
            v = nil
        }
        cover = v
        feed.setCovered(v != nil)
        page?.grid.focus()
        onChange?()
    }

    /// The title and subtitle of the window for what is shown.
    var titles: (String, String) {
        switch place {
        // 浏览 shows no title or totals in the toolbar: the cards run up under it on their own
        case .browse: return ("", "")
        case .allFolders: return (L("place.folders"), overview?.subtitle ?? "")
        case .settings: return (settingsPanel?.currentTitle ?? L("place.settings"), "")
        default: return (place.title, page?.subtitle ?? "")
        }
    }
}

// MARK: - Folders

/// Creating and deleting folders, from the sidebar, the overview and the menu bar.
enum MacFolderActions {
    static func create(in window: NSWindow?, then: ((String) -> Void)? = nil) {
        macPrompt(window, title: L("common.newFolder"), placeholder: L("common.name")) { name in
            let n = name.trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty else { return }
            do { try Core.createFolder(n); NotificationCenter.default.post(name: .libraryChanged, object: nil); then?(n) }
            catch { macAlert(window, L("common.couldNotCreate"), error.localizedDescription) }
        }
    }

    /// Renames a folder; a name that is already taken merges the two (asked first). `then`
    /// gets the new name (the page showing the folder follows it).
    static func rename(_ name: String, in window: NSWindow?, then: ((String) -> Void)? = nil) {
        macPrompt(window, title: L("folder.rename.title"), placeholder: L("common.name"), initial: name) { input in
            let new = input.trimmingCharacters(in: .whitespaces)
            guard !new.isEmpty, new != name else { return }
            let apply = {
                do { try Core.renameFolder(name, to: new); then?(new); NotificationCenter.default.post(name: .libraryChanged, object: nil) }
                catch { macAlert(window, L("common.couldNotRename"), error.localizedDescription) }
            }
            if Core.folders().contains(where: { $0.name == new }) {
                DispatchQueue.main.async {
                    macChoose(window, title: L("folder.merge.title", new), message: L("folder.merge.message", new, name, name), options: [L("folder.merge")]) { _ in apply() }
                }
            } else { apply() }
        }
    }

    static func delete(_ name: String, in window: NSWindow?) {
        macChoose(window, title: L("folder.delete.title", name), message: L("folder.delete.message"), options: [L("folder.delete.confirm")]) { _ in
            try? Core.deleteFolder(name)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
    }
}

/// All folders as cover tiles, like the albums in Photos: as many columns as the width allows
/// (tiles 170–240 pt), each a square cover with the name and count beneath. The content scrolls
/// under the toolbar.
final class MacFoldersOverview: NSView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var onOpen: ((String) -> Void)?
    private let scroll = NSScrollView()
    private let collection = NSCollectionView()
    private let flow = NSCollectionViewFlowLayout()
    private let emptyLabel = NSTextField(labelWithString: L("folders.empty.mac"))
    private var folders: [FolderOverview.Folder] = []
    private(set) var subtitle = ""
    private var isActive = true
    private var needsReload = false
    private static let margin: CGFloat = 20, gap: CGFloat = 16, minTile: CGFloat = 170, caption: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        setAccessibilityIdentifier("foldersOverview")
        flow.minimumInteritemSpacing = Self.gap
        flow.minimumLineSpacing = Self.gap + 6
        flow.sectionInset = NSEdgeInsets(top: 12, left: Self.margin, bottom: 24, right: Self.margin)
        collection.collectionViewLayout = flow
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.backgroundColors = [.clear]
        collection.register(FolderCoverItem.self, forItemWithIdentifier: FolderCoverItem.id)
        scroll.documentView = collection
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.automaticallyAdjustsContentInsets = true     // starts below the toolbar, scrolls under it
        scroll.frame = bounds
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isHidden = true
        addSubview(emptyLabel)
        NSLayoutConstraint.activate([emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -80)])
        NotificationCenter.default.addObserver(self, selector: #selector(reload), name: .libraryChanged, object: nil)
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active, needsReload {
            needsReload = false
            reload()
        }
    }

    @objc private func reload() {
        guard isActive else { needsReload = true; return }
        needsReload = false
        DispatchQueue.global(qos: .userInitiated).async {
            let o = Core.folderOverview()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.folders = o?.folders ?? []
                self.subtitle = self.folders.isEmpty ? "" : L("folders.count", self.folders.count)
                self.emptyLabel.isHidden = !self.folders.isEmpty
                self.collection.reloadData()
            }
        }
    }

    override func layout() {
        super.layout()
        // tiles as wide as the columns that fit, so rows always fill the width
        let w = max(bounds.width - 2 * Self.margin, Self.minTile)
        let cols = max(1, Int((w + Self.gap) / (Self.minTile + Self.gap)))
        let side = floor((w - Self.gap * CGFloat(cols - 1)) / CGFloat(cols))
        let size = NSSize(width: side, height: side + Self.caption)
        if flow.itemSize != size { flow.itemSize = size; flow.invalidateLayout() }
    }

    func numberOfSections(in c: NSCollectionView) -> Int { 1 }
    func collectionView(_ c: NSCollectionView, numberOfItemsInSection s: Int) -> Int { folders.count }
    func collectionView(_ c: NSCollectionView, itemForRepresentedObjectAt i: IndexPath) -> NSCollectionViewItem {
        let item = c.makeItem(withIdentifier: FolderCoverItem.id, for: i) as! FolderCoverItem
        let f = folders[i.item]
        item.set(f)
        item.onMenu = { [weak self] in
            let m = NSMenu()
            m.addItem(ClosureMenuItem(L("common.open")) { self?.onOpen?(f.name) })
            m.addItem(.separator())
            m.addItem(ClosureMenuItem(L("folder.renameShort")) { MacFolderActions.rename(f.name, in: self?.window) })
            m.addItem(ClosureMenuItem(L("folder.deleteEllipsis")) { MacFolderActions.delete(f.name, in: self?.window) })
            return m
        }
        return item
    }
    func collectionView(_ c: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) {
        guard let i = paths.first?.item, i < folders.count else { return }
        c.deselectAll(nil)
        onOpen?(folders[i].name)
    }
}

/// One folder: its cover (rounded, filled) with the name overlaid at the bottom-left.
private final class FolderCoverItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("folderCover")
    private let cover = NSView()
    private let scrim = NSView()
    private let scrimGrad = CAGradientLayer()
    private let name = NSTextField(labelWithString: "")
    private var path: String?
    var onMenu: (() -> NSMenu)?

    override func loadView() {
        let v = CoverItemView()
        v.item = self
        cover.wantsLayer = true
        cover.layer?.cornerRadius = 10
        cover.layer?.cornerCurve = .continuous
        cover.layer?.masksToBounds = true
        cover.layer?.contentsGravity = .resizeAspectFill
        scrim.wantsLayer = true
        scrimGrad.colors = [NSColor.clear.cgColor, NSColor.black.withAlphaComponent(0.55).cgColor]
        scrim.layer?.addSublayer(scrimGrad)
        name.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        name.textColor = .white
        name.lineBreakMode = .byTruncatingTail
        name.shadow = { let s = NSShadow(); s.shadowColor = NSColor.black.withAlphaComponent(0.45); s.shadowBlurRadius = 3; s.shadowOffset = NSSize(width: 0, height: -1); return s }()
        cover.translatesAutoresizingMaskIntoConstraints = false
        scrim.translatesAutoresizingMaskIntoConstraints = false
        name.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(cover)
        cover.addSubview(scrim)
        cover.addSubview(name)
        NSLayoutConstraint.activate([
            cover.topAnchor.constraint(equalTo: v.topAnchor), cover.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: v.trailingAnchor), cover.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: cover.leadingAnchor), scrim.trailingAnchor.constraint(equalTo: cover.trailingAnchor),
            scrim.bottomAnchor.constraint(equalTo: cover.bottomAnchor), scrim.heightAnchor.constraint(equalToConstant: 48),
            name.leadingAnchor.constraint(equalTo: cover.leadingAnchor, constant: 10),
            name.trailingAnchor.constraint(lessThanOrEqualTo: cover.trailingAnchor, constant: -10),
            name.bottomAnchor.constraint(equalTo: cover.bottomAnchor, constant: -8),
        ])
        view = v
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        scrimGrad.frame = scrim.bounds
    }

    func set(_ f: FolderOverview.Folder) {
        name.stringValue = f.name
        view.setAccessibilityLabel(f.name)
        view.setAccessibilityIdentifier("folder-\(f.name)")
        cover.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        cover.layer?.contents = nil
        let resolved: (path: String, isVideo: Bool)?
        if let p = f.coverPath, FileManager.default.fileExists(atPath: p) {
            resolved = (p, f.coverVideo)
        } else if let id = f.coverId, let vp = Core.mediaViewPath(id) {
            resolved = (vp.path, vp.original && f.coverVideo)
        } else {
            resolved = nil
        }
        path = resolved?.path
        guard let src = resolved else { return }
        _ = MacMediaLoader.shared.load(path: src.path, isVideo: src.isVideo, maxPixel: 480) { [weak self] img in
            guard let self, self.path == src.path else { return }
            self.cover.layer?.contents = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
    }
}

private final class CoverItemView: NSView {
    weak var item: FolderCoverItem?
    override var isFlipped: Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { item?.onMenu?() }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func isAccessibilityElement() -> Bool { true }
}
