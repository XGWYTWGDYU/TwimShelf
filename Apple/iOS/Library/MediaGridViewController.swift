import UIKit
import SwiftUI

/// The media of one folder or collection as a square grid, like an album in Photos.
///  * A post is one tile (its first media) with a count badge.
///  * Pinch to zoom between 10 / 5 / 3 / 1 columns exactly as Photos does (see `MediaGridView`).
///  * The name and the number of media stand above the pictures, in a folder and for the media kinds on
///    one of them, and scroll away with them; then a small name stands beside the back button, and
///    the pictures behind it grow soft.
///  * The recycle bin is the same grid over the binned media (`bin`): 还原 and 永久删除 instead of
///    the folder and bin actions.
///  * L("common.select"): tap tiles, or drag sideways across them, to select; share, add to a folder, take
///    out of this folder, or move to the recycle bin from the toolbar.
final class MediaGridViewController: UIViewController, MediaGridViewDelegate {
    var onShowInBrowse: ((FeedFilter) -> Void)?
    /// Shows the post of a media in 浏览 (not offered in the recycle bin).
    var onRevealPost: ((FeedItem) -> Void)?
    /// A place of the sidebar: there is nothing to go back to.
    var isTopLevel = false { didSet { navigationItem.hidesBackButton = isTopLevel } }
    private let filter: FeedFilter
    private let folder: String?
    private let bin: Bool
    private var trashedAt: [String: Date] = [:]
    private var entries: [[FeedItem]] = []
    private var items: [FeedItem] = []
    private var grid: any MediaGridPage = MediaGridView()
    private var gridLayout = LibraryPrefs.GridLayout.grid
    private var gridSides: [NSLayoutConstraint] = []
    private let emptyLabel = UILabel()
    private var observers: [NSObjectProtocol] = []
    private let reloadWork = LatestWork()
    private var generation = 0
    private var placeHost: UIHostingController<PlaceHeader>?
    private let placeName = UILabel(), placeCount = UILabel()
    private lazy var placeStack = UIStackView(arrangedSubviews: [placeName, placeCount])
    private var titleLine, titleLead: NSLayoutConstraint?
    private var coverIsDark = true

    init(title: String, filter: FeedFilter, folder: String? = nil, bin: Bool = false) {
        self.filter = filter
        self.folder = folder
        self.bin = bin
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.largeTitleDisplayMode = .never
        // no name and nothing frosted at the top (iPhone and iPad): the buttons float over the
        // grid. The title stays the page's own (the back button's menu, VoiceOver).
        navigationItem.titleView = UIView()
        let clear = UINavigationBarAppearance()
        clear.configureWithTransparentBackground()
        navigationItem.standardAppearance = clear
        navigationItem.scrollEdgeAppearance = clear
        navigationItem.compactAppearance = clear
        registerForTraitChanges([UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]) { (me: Self, _) in me.grid.roomy = me.traitCollection.isRoomy }
        emptyLabel.text = bin ? L("grid.trashEmpty") : L("grid.empty")
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isHidden = true
        view.addSubview(emptyLabel)
        NSLayoutConstraint.activate([emptyLabel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor)])
        toast.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toast)
        NSLayoutConstraint.activate([
            toast.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            toast.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            toast.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -32),
        ])
        observers = [
            NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } },
            NotificationCenter.default.addObserver(forName: LibraryPrefs.changed, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.rebuild() } },
            NotificationCenter.default.addObserver(forName: LibraryPrefs.gridLayoutChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.changeLayout() } },
            NotificationCenter.default.addObserver(forName: LibraryPrefs.gridSortChanged, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { if self?.bin == false { self?.reload() } } },
        ]
        setupPlace()
        gridLayout = LibraryPrefs.gridLayout
        placeGrid()
        updateBarItems()
        reload()
        // media past the retention period leave the bin
        if bin {
            DispatchQueue.global(qos: .userInitiated).async { if Core.expireTrash() > 0 { DispatchQueue.main.async { NotificationCenter.default.post(name: .libraryChanged, object: nil) } } }
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// The view for the chosen layout, under everything else on the page.
    private func placeGrid() {
        let g: any MediaGridPage
        switch gridLayout {
        case .grid:
            let m = MediaGridView()
            m.initialLevel = GridConfig.savedLevel("grid")
            g = m
        case .bento: g = PostGridView(style: .bento)
        case .titled: g = PostGridView(style: .titled)
        }
        NSLayoutConstraint.deactivate(gridSides)
        grid.setHeader(nil)
        grid.removeFromSuperview()
        g.settledIn = grid.settledIn
        grid = g
        // full height (it scrolls under the bars), but within the safe area at the sides: a tab
        // rail or a notch in landscape would cover its outer columns
        g.translatesAutoresizingMaskIntoConstraints = false
        g.delegate = self
        g.roomy = traitCollection.isRoomy
        view.insertSubview(g, at: 0)
        gridSides = [
            g.topAnchor.constraint(equalTo: view.topAnchor), g.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            g.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            g.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ]
        NSLayoutConstraint.activate(gridSides)
        if let header = placeHost?.view { g.setHeader(header) }
        // (there the page's own colour may lie behind the name)
        placeStack.layer.shadowOpacity = gridLayout == .grid ? 0 : 0.7
        g.headerHeight = { [weak self] size, safe in
            guard let self else { return 0 }
            return self.placeHost?.rootView.cover != nil ? (size.height * (self.traitCollection.isRoomy ? 0.55 : 0.48)).rounded() : safe.top + 74
        }
        g.onScrolled = { [weak self] in self?.updatePlace() }
        g.onHeaderMoved = { [weak self] in self?.updatePlace() }
    }

    private func changeLayout() {
        guard LibraryPrefs.gridLayout != gridLayout else { return }
        if grid.selecting { setSelecting(false) }
        gridLayout = LibraryPrefs.gridLayout
        placeGrid()
        rebuild()
        view.setNeedsLayout()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        grid.forceRedraw()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        grid.settledIn = true
        grid.forceRedraw()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if grid.selecting { setSelecting(false) }
    }

    private typealias Contents = (items: [FeedItem], trashedAt: [String: Date])

    private func read() async -> Contents {
        let req = FeedRequest(sort: LibraryPrefs.gridSort, filter: filter)
        let bin = self.bin
        return await Task.detached(priority: .userInitiated) { () -> Contents in
            guard bin else { return ((try? Core.feed(req)) ?? [], [:]) }
            let t = Core.trashList()
            return (t.map(\.asFeedItem), Dictionary(t.map { ($0.mediaId, $0.trashedAt) }, uniquingKeysWith: { a, _ in a }))
        }.value
    }

    /// Read before the page was opened, for its first sight.
    private var ready: Contents?

    /// Reads what the page shows, then calls `open`: a page that opens first and reads after comes
    /// in blank. A slow library does not hold it up for long.
    func prepare(then open: @escaping () -> Void) {
        var opened = false
        let go = { if !opened { opened = true; open() } }
        Task { [weak self] in
            let contents = await self?.read()
            if !opened { self?.ready = contents }
            go()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: go)
    }

    private func reload() {
        generation += 1
        let gen = generation
        if let contents = ready {
            ready = nil
            show(contents)
            return
        }
        reloadWork.submit { [weak self] isCurrent in
            guard let self, isCurrent() else { return }
            let contents = await self.read()
            guard isCurrent(), gen == self.generation else { return }
            self.show(contents)
        }
    }

    private func show(_ contents: Contents) {
        items = contents.items
        trashedAt = contents.trashedAt
        rebuild()
    }

    private func rebuild() {
        var order: [String] = []
        var byPost: [String: [FeedItem]] = [:]
        for it in items {
            if byPost[it.postId] == nil { order.append(it.postId) }
            byPost[it.postId, default: []].append(it)
        }
        entries = order.map { byPost[$0]!.sorted { $0.ordinal < $1.ordinal } }
        emptyLabel.isHidden = !entries.isEmpty
        let videos = items.filter { $0.kind == .video }.count
        let photos = items.count - videos
        var parts: [String] = []
        if photos > 0 { parts.append(L("grid.photos", photos)) }
        if videos > 0 { parts.append(L("grid.videos", videos)) }
        showPlace()
        let footer = parts.joined(separator: L("list.separator"))
        if let g = grid as? MediaGridView {
            g.setTiles(entries.compactMap { e in e.first.map { ZoomGridTile(item: $0, count: e.count, favorited: e.contains(where: \.isFavorite)) } }, footer: footer)
        } else if let g = grid as? PostGridView {
            // (there an entry is what one tile stands for)
            entries = g.setPosts(entries, footer: footer)
        }
        updateSelectionUI()
    }

    // MARK: The name above the pictures

    private var place: LibraryPlace {
        if bin { return .trash }
        if let folder { return .folder(folder) }
        return [.photos, .videos, .loose, .album, .favorites, .unreviewed, .reviewed].first { $0.filter == filter } ?? .browse
    }
    /// A folder and the media kinds have a picture behind their name, in the plain grid.
    private var hasCover: Bool {
        guard gridLayout == .grid else { return false }
        switch place { case .folder, .photos, .videos: return true; default: return false }
    }

    private func setupPlace() {
        placeStack.axis = .vertical
        placeStack.alpha = 0
        placeStack.layer.shadowRadius = 3
        placeStack.layer.shadowOffset = .zero
        placeStack.isUserInteractionEnabled = false
        placeStack.isAccessibilityElement = false
        placeStack.accessibilityElementsHidden = true      // (the page's own title says it)
        placeStack.translatesAutoresizingMaskIntoConstraints = false
        for l in [placeName, placeCount] { l.textColor = .white }
        placeName.font = .systemFont(ofSize: 17, weight: .semibold)
        placeCount.font = .systemFont(ofSize: 12, weight: .medium)
        view.addSubview(placeStack)
        let line = placeStack.centerYAnchor.constraint(equalTo: view.topAnchor, constant: 84)
        let lead = placeStack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 70)
        NSLayoutConstraint.activate([line, lead, placeStack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -190)])
        titleLine = line
        titleLead = lead
        let h = UIHostingController(rootView: PlaceHeader(title: title ?? "", symbol: place.symbol, count: 0))
        h.safeAreaRegions = []
        h.view.backgroundColor = .clear
        addChild(h)
        placeHost = h
        h.didMove(toParent: self)
    }

    private func showPlace() {
        guard let h = placeHost else { return }
        let had = h.rootView.cover != nil
        h.rootView = PlaceHeader(title: title ?? "", symbol: place.symbol, count: items.count, cover: hasCover ? PlaceHeader.cover(items) : nil, side: traitCollection.isRoomy ? 20 : 17) { [weak self] dark in
            self?.coverIsDark = dark
            self?.setNeedsStatusBarAppearanceUpdate()
        }
        if had != (h.rootView.cover != nil) { grid.setNeedsLayout(); setNeedsStatusBarAppearanceUpdate() }
        placeName.text = title
        placeCount.text = items.isEmpty ? nil : L("place.count", items.count)
        updatePlace()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let header = grid.headerHeight?(view.bounds.size, view.safeAreaInsets) {
            // the header is gone once it has scrolled up under the buttons
            grid.veilFrom = max(4, header - view.safeAreaInsets.top - 20)
            grid.veil = view.safeAreaInsets.top + 12
            updatePlace()
        }
        guard let bar = navigationController?.navigationBar else { return }
        let y = bar.convert(CGPoint(x: 0, y: 22), to: view).y
        if let line = titleLine, !bar.isHidden, y > 0, line.constant != y { line.constant = y }
        // (beside the back button, if there is one)
        let x: CGFloat = isTopLevel ? 17 : 70
        if let lead = titleLead, lead.constant != x { lead.constant = x }
    }

    /// The page has scrolled up under the buttons; its name stands beside them.
    private var namedAtTop = false, nameShown = false
    private func updatePlace() {
        // the small name comes once the large one has left the screen: the two would lie over each other
        let header = grid.headerHeight?(view.bounds.size, view.safeAreaInsets) ?? 0
        let foot = placeHost?.rootView.cover != nil ? PlaceHeader.coverFoot : PlaceHeader.plainFoot
        // (while selecting, 全选 has its place)
        let name = grid.scrolled >= header - foot && !grid.selecting
        if name != nameShown {
            nameShown = name
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.placeStack.alpha = name ? 1 : 0 }
        }
        let on = grid.scrolled > grid.veilFrom
        guard on != namedAtTop else { return }
        namedAtTop = on
        setNeedsStatusBarAppearanceUpdate()
    }
    override var preferredStatusBarStyle: UIStatusBarStyle {
        if namedAtTop { return .lightContent }
        guard placeHost?.rootView.cover != nil else { return .default }
        return coverIsDark ? .lightContent : .darkContent
    }

    // MARK: Grid

    /// Tap queued while the previous media viewer is finishing its dismiss settle.
    private var pendingGridOpen: (() -> Void)?

    func mediaGrid(_ g: any MediaGridPage, didTap i: Int) {
        if presentedViewController != nil {
            if presentedViewController?.isBeingDismissed == true {
                pendingGridOpen = { [weak self, weak g] in
                    guard let self, let g else { return }
                    self.mediaGrid(g, didTap: i)
                }
            }
            return
        }
        guard i < entries.count, let first = entries[i].first else { return }
        pendingGridOpen = nil
        // swipe through every media of the grid, photos and videos alike, starting here
        let all = entries.flatMap { $0 }
        let vc = PhotoViewController(items: all, index: all.firstIndex(of: first) ?? 0)
        vc.setGridTransition(
            source: { [weak self] item, space, scrollToVisible in
                guard let self else { return nil }
                let tile = self.entries.first { $0.contains { $0.mediaId == item.mediaId } }?.first
                if let tile, let info = self.grid.transitionInfo(for: tile.mediaId, in: space, scrollToVisible: scrollToVisible) {
                    return info
                }
                if item.mediaId == first.mediaId, let info = self.grid.transitionInfo(for: first.mediaId, in: space, scrollToVisible: scrollToVisible) {
                    return info
                }
                return nil
            },
            setHiddenMediaId: { [weak self] mediaId in
                self?.grid.setHiddenMediaId(mediaId)
            }
        )
        vc.onEnteringPiP = { [weak self] in
            self?.grid.setHiddenMediaId(nil)
            self?.grid.forceRedraw()
        }
        vc.onDismissed = { [weak self] in
            self?.grid.setHiddenMediaId(nil)
            self?.grid.forceRedraw()
            self?.flushPendingGridOpen()
        }
        present(vc, animated: true)
    }

    /// One of several selected takes all of them along; a post goes whole.
    func mediaGrid(_ g: any MediaGridPage, dragFrom i: Int) -> DragExport? {
        guard !bin, entries.indices.contains(i), let id = entries[i].first?.mediaId else { return nil }
        return DragExport(grid.selecting && grid.selected.contains(id) ? selectedMedia : entries[i])
    }

    /// Runs a queued tile tap once UIKit finishes clearing `presentedViewController` after dismissal.
    private func flushPendingGridOpen(attempts: Int = 20) {
        guard let next = pendingGridOpen else { return }
        if presentedViewController == nil {
            pendingGridOpen = nil
            next()
            return
        }
        guard attempts > 0 else {
            pendingGridOpen = nil
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingGridOpen(attempts: attempts - 1)
        }
    }

    func mediaGrid(_ g: any MediaGridPage, didSettleAt level: Int) {
        UserDefaults.standard.set(level, forKey: "grid.step")
    }

    func mediaGridSelectionChanged(_ g: any MediaGridPage) { updateSelectionUI() }

    func mediaGrid(_ g: any MediaGridPage, menuFor i: Int) -> UIMenu? {
        guard i < entries.count, let id = entries[i].first?.mediaId else { return nil }
        // on a selected one the menu is for everything selected, on another one for that one alone
        // (as in Photos)
        let chosen = grid.selecting && grid.selected.contains(id), several = chosen && grid.selected.count > 1
        let entry = chosen ? selectedMedia : entries[i], ids = entry.map(\.mediaId)
        let settle = { [weak self] in if chosen { self?.setSelecting(false) } }
        var acts: [UIMenuElement] = [UIAction(title: L(chosen ? "common.deselect" : "common.select"), image: UIImage(systemName: chosen ? "circle" : "checkmark.circle")) { [weak self] _ in
            guard let self else { return }
            if !self.grid.selecting { self.setSelecting(true); self.grid.selected = [id] } else if chosen { self.grid.selected.remove(id) } else { self.grid.selected.insert(id) }
            self.updateSelectionUI()
        }]
        if bin {
            let n = ids.count > 1 ? L("grid.countSuffix", ids.count) : ""
            var left: [UIMenuElement] = []
            if let l = daysLeft(entry) { left.append(UIAction(title: l, image: UIImage(systemName: "clock"), attributes: .disabled) { _ in }) }
            return UIMenu(children: left + acts + [
                UIAction(title: L("common.restore") + n, image: UIImage(systemName: "arrow.uturn.backward")) { [weak self] _ in self?.grid.afterMenuCloses { self?.restore(ids) } },
                UIAction(title: L("common.deletePermanently") + n, image: UIImage(systemName: "trash.slash"), attributes: .destructive) { [weak self] _ in self?.confirmPurge(ids) },
            ])
        }
        acts.append(UIAction(title: L("viewer.share"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in self?.grid.afterMenuCloses { self?.share(entry, from: id) } })
        // the post in 浏览, found among the cards (or the media itself, for a loose one)
        if let first = entry.first, !several, onRevealPost != nil {
            acts.append(UIAction(title: first.isLoose ? L("grid.revealMedia") : L("grid.revealPost"), image: UIImage(systemName: "rectangle.stack")) { [weak self] _ in
                self?.grid.afterMenuCloses { self?.onRevealPost?(first) }
            })
        }
        // tags and folders, as on a card in 浏览 (the same in every app)
        do {
            let fav = entry.contains(where: \.isFavorite)
            acts.append(UIAction(title: fav ? L("common.unfavorite") : L("common.favorite"), image: UIImage(systemName: fav ? "star.slash" : "star.fill")) { [weak self] _ in
                self?.grid.afterMenuCloses { settle(); self?.setFavorite(!fav, media: ids) }
            })
        }
        if let first = entry.first, !several {
            acts.append(UIAction(title: L("card.menu.tagMedia"), image: UIImage(systemName: "tag")) { [weak self] _ in
                self?.grid.afterMenuCloses { self?.showTagPicker(first, wholePost: false) }
            })
            if !first.isLoose {
                acts.append(UIAction(title: L("card.menu.tagPost"), image: UIImage(systemName: "square.stack")) { [weak self] _ in
                    self?.grid.afterMenuCloses { self?.showTagPicker(first, wholePost: true) }
                })
            }
        }
        acts.append(UIMenu(title: L("common.addToFolder"), image: UIImage(systemName: "folder.badge.plus"),
                           children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.addToFolderItems(ids) ?? []) }]))
        if let folder {
            acts.append(UIAction(title: L("common.removeFromFolder"), image: UIImage(systemName: "folder.badge.minus")) { [weak self] _ in
                // the grid closes the gap once the menu has flown back to the tile
                self?.grid.afterMenuCloses {
                    guard let self, let receipt = try? Core.action(.folderRemove, media: ids, folder: folder), receipt.count > 0 else { return }
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                    settle()
                    self.notice(L("folder.removed", receipt.count, folder), undo: receipt)
                }
            })
        }
        // "the whole post" goes by post id, so media this grid does not show (a video while only
        // photos are listed, say) go to the bin too
        acts.append(UIAction(title: L(ids.count > 1 ? "grid.moveToTrash" : "grid.trashMedia"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            self?.grid.afterMenuCloses {
                guard let self, let receipt = try? Core.action(.trash, media: ids), receipt.count > 0 else { return }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                settle()
                self.notice(L("trash.moved", receipt.count), undo: receipt)
            }
        })
        if let first = entry.first, !several, !first.isLoose, case let post = first.postId {
            acts.append(UIAction(title: L("grid.trashPost"), subtitle: L("grid.trashPost.detail"), image: UIImage(systemName: "trash.square"), attributes: .destructive) { [weak self] _ in
                self?.grid.afterMenuCloses {
                    guard let self, let receipt = try? Core.action(.trash, posts: [post]), receipt.count > 0 else { return }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                    self.notice(L("trash.moved", receipt.count), undo: receipt)
                }
            })
        }
        return UIMenu(children: acts)
    }

    // MARK: Recycle bin

    /// How long the media of an entry stay (the first of them to go counts).
    private func daysLeft(_ entry: [FeedItem]) -> String? {
        let keep = Core.trashKeepDays
        guard let first = entry.compactMap({ trashedAt[$0.mediaId] }).min() else { return nil }
        if keep == 0 { return L("trash.keepForever") }
        let d = Double(keep) - Date().timeIntervalSince(first) / 86_400
        return d < 1 ? L("trash.deletingSoon") : L("trash.daysLeft", Int(d.rounded(.up)))
    }

    private func restore(_ ids: [String]? = nil) {
        do {
            let snapshot = try Core.binSnapshot(media: ids)
            let offloadedIds = snapshot.entries.map(\.id).filter { Core.mediaViewPath($0)?.original != true }
            if offloadedIds.isEmpty {
                let result = try Core.action(.restore, snapshot: snapshot)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                ActivityCenter.shared.refreshStats()
                if grid.selecting { setSelecting(false) }
                notice(L("trash.restored", result.count), undo: result)
                return
            }
            let alert = UIAlertController(title: L("offload.restore.fetching"), message: "0 / \(offloadedIds.count)", preferredStyle: .alert)
            var task: Task<Void, Never>?
            alert.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel) { _ in task?.cancel() })
            present(alert, animated: true)
            task = Task { [weak self] in
                var unavailable = 0
                var doneCount = 0
                for mediaId in offloadedIds {
                    if Task.isCancelled { break }
                    let outcome = await OffloadSupport.ensureOriginal(mediaId) { _ in }
                    if case .done = outcome { doneCount += 1 }
                    else if case .cancelled = outcome { break }
                    else { unavailable += 1 }
                    await MainActor.run { alert.message = "\(doneCount + unavailable) / \(offloadedIds.count)" }
                }
                // (read here: the dismissal's completion runs outside this task, where it is never set)
                let cancelled = Task.isCancelled
                await MainActor.run {
                    alert.dismiss(animated: true) {
                        guard let self, !cancelled else { return }
                        do {
                            let fresh = try Core.binSnapshot(media: ids)
                            let result = try Core.action(.restore, snapshot: fresh)
                            NotificationCenter.default.post(name: .libraryChanged, object: nil)
                            ActivityCenter.shared.refreshStats()
                            if self.grid.selecting { self.setSelecting(false) }
                            if unavailable > 0 {
                                let a = UIAlertController(title: L("common.restore"), message: L("offload.restore.unavailable", unavailable), preferredStyle: .alert)
                                a.addAction(UIAlertAction(title: L("common.ok"), style: .default))
                                self.present(a, animated: true)
                            } else {
                                self.notice(L("trash.restored", result.count), undo: result)
                            }
                        } catch {
                            self.notice(L("trash.restoreFailed", error.localizedDescription))
                        }
                    }
                }
            }
        } catch { notice(L("trash.restoreFailed", error.localizedDescription)) }
    }

    private func confirmPurge(_ ids: [String]) { confirmBinDeletion(media: ids) }
    private func confirmEmpty() { confirmBinDeletion(media: nil) }
    private func confirmBinDeletion(media: [String]?) {
        do {
            let snapshot = try Core.binSnapshot(media: media)
            guard snapshot.count > 0 else { return }
            let a = UIAlertController(title: media == nil ? L("trash.emptyTitle") : L("trash.purgeTitle"), message: L("trash.purgeMessage", snapshot.description), preferredStyle: .alert)
            a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
            a.addAction(UIAlertAction(title: L("common.deletePermanently"), style: .destructive) { [weak self] _ in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result { try Core.action(.purge, snapshot: snapshot) }
                    DispatchQueue.main.async {
                        self?.setSelecting(false)
                        NotificationCenter.default.post(name: .libraryChanged, object: nil); ActivityCenter.shared.refreshStats()
                        switch result {
                        case .success(let r): self?.notice(L("trash.purged", r.count) + (r.count < snapshot.count ? L("trash.purged.skipped") : ""))
                        case .failure(let e): self?.notice(L("trash.purgeFailed", e.localizedDescription))
                        }
                    }
                }
            })
            present(a, animated: true)
        } catch { notice(L("trash.unreadable", error.localizedDescription)) }
    }

    /// 自动永久删除 (retention), 全部还原 and 清空回收站 in the "…" menu.
    private func binMenuItems() -> [UIMenuElement] {
        let keep = Core.trashKeepDays
        let retention = UIMenu(title: L("trash.autoDelete", LibraryPrefs.keepTitle(keep)), image: UIImage(systemName: "clock.arrow.circlepath"), children: LibraryPrefs.keepChoices.map { c in
            UIAction(title: c.days == 0 ? L("trash.never") : L("trash.after", c.title), state: c.days == keep ? .on : .off) { _ in
                Core.trashKeepDays = c.days
                DispatchQueue.global(qos: .userInitiated).async { Core.expireTrash(); DispatchQueue.main.async { NotificationCenter.default.post(name: .libraryChanged, object: nil); ActivityCenter.shared.refreshStats() } }
            }
        })
        return [
            retention,
            UIAction(title: L("trash.restoreAll"), image: UIImage(systemName: "arrow.uturn.backward")) { [weak self] _ in self?.restore() },
            UIMenu(options: .displayInline, children: [
                UIAction(title: L("trash.emptyEllipsis"), image: UIImage(systemName: "trash.slash"), attributes: .destructive) { [weak self] _ in self?.confirmEmpty() },
            ]),
        ]
    }

    // MARK: Selection

    /// Selected tiles, as whole posts (or, in the layouts of posts, what each stands for).
    private var selectedMedia: [FeedItem] {
        entries.filter { grid.selected.contains($0.first?.mediaId ?? "") }.flatMap { $0 }
    }

    private func setSelecting(_ on: Bool) {
        grid.selecting = on
        updatePlace()
        // the home bar makes room for the selection toolbar
        tabBarController?.setTabBarHidden(on, animated: true)
        navigationController?.setToolbarHidden(!on, animated: true)
        updateBarItems()
        updateSelectionUI()
    }

    private func updateBarItems() {
        if grid.selecting {
            let done = UIBarButtonItem(title: L("common.cancel"), primaryAction: UIAction { [weak self] _ in self?.setSelecting(false) })
            done.accessibilityIdentifier = "gridSelectDone"
            navigationItem.rightBarButtonItems = [done]
            let all = UIBarButtonItem(title: L("grid.selectAll"), primaryAction: UIAction { [weak self] _ in
                guard let self else { return }
                self.grid.selectAll(self.grid.selected.count != self.entries.count)
            })
            all.accessibilityIdentifier = "gridSelectAll"
            navigationItem.leftBarButtonItem = all
            navigationItem.hidesBackButton = true
        } else {
            let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.menuItems() ?? []) }]))
            more.accessibilityLabel = L("grid.more")
            more.accessibilityIdentifier = "gridMore"
            let select = UIBarButtonItem(title: L("common.select"), primaryAction: UIAction { [weak self] _ in self?.setSelecting(true) })
            select.accessibilityIdentifier = "gridSelect"
            var right: [UIBarButtonItem] = [select]
            if !bin {
                let sort = UIBarButtonItem(image: UIImage(systemName: "arrow.up.arrow.down"), menu: UIMenu(children: [UIDeferredMenuElement.uncached { done in done(Self.sortMenu().children) }]))
                sort.accessibilityLabel = L("grid.sort")
                sort.accessibilityIdentifier = "gridSort"
                right += [.fixedSpace(8), sort]
            }
            // (a media kind has nothing more to offer)
            navigationItem.rightBarButtonItems = filter.kind == nil || bin ? right + [.fixedSpace(8), more] : right
            navigationItem.leftBarButtonItem = nil
            navigationItem.hidesBackButton = isTopLevel
        }
    }

    /// The system may put the bar elsewhere for the new size, and leaves the count's text behind: it is made anew.
    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.updateSelectionUI() }
    }

    private func selectionCountItem(_ count: Int) -> UIBarButtonItem {
        let label = UILabel()
        label.text = count == 0 ? L("grid.selectItems") : L("grid.selected", count)
        label.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .semibold)
        label.sizeToFit()
        let pad: CGFloat = 8
        let container = UIView(frame: CGRect(x: 0, y: 0, width: ceil(label.bounds.width) + pad * 2, height: max(28, ceil(label.bounds.height))))
        label.frame = CGRect(x: pad, y: (container.bounds.height - label.bounds.height) / 2, width: ceil(label.bounds.width), height: ceil(label.bounds.height))
        container.addSubview(label)
        return UIBarButtonItem(customView: container)
    }

    private func updateSelectionUI() {
        guard grid.selecting else { return }
        let n = selectedMedia.count
        navigationItem.leftBarButtonItem?.title = !entries.isEmpty && grid.selected.count == entries.count ? L("grid.deselectAll") : L("grid.selectAll")
        let count = selectionCountItem(n)
        if bin {
            let restore = UIBarButtonItem(title: L("common.restore"), image: UIImage(systemName: "arrow.uturn.backward"), primaryAction: UIAction { [weak self] _ in self?.restore(self?.selectedMedia.map(\.mediaId) ?? []) })
            restore.accessibilityIdentifier = "gridRestore"
            let purge = UIBarButtonItem(title: L("common.deletePermanently"), image: UIImage(systemName: "trash.slash"), primaryAction: UIAction { [weak self] _ in self?.confirmPurge(self?.selectedMedia.map(\.mediaId) ?? []) })
            purge.accessibilityIdentifier = "gridPurge"
            purge.tintColor = .systemRed
            restore.isEnabled = n > 0
            purge.isEnabled = n > 0
            setToolbarItems([restore, .flexibleSpace(), count, .flexibleSpace(), purge], animated: false)
            return
        }
        let share = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"), primaryAction: UIAction { [weak self] _ in self?.shareSelected() })
        share.accessibilityLabel = L("viewer.share")
        share.accessibilityIdentifier = "gridShare"
        let addTo = UIBarButtonItem(image: UIImage(systemName: "folder.badge.plus"), menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in done(self?.addToFolderItems() ?? []) }]))
        addTo.accessibilityLabel = L("common.addToFolder")
        addTo.accessibilityIdentifier = "gridAddToFolder"
        let trash = UIBarButtonItem(image: UIImage(systemName: "trash"), primaryAction: UIAction { [weak self] _ in self?.trashSelected() })
        trash.accessibilityLabel = L("grid.moveToTrash")
        trash.accessibilityIdentifier = "gridTrash"
        // Balanced 3-zone toolbar (matching Photos): Share on the left, count centered, and
        // folder/trash actions grouped cleanly together on the right.
        var trailing: [UIBarButtonItem] = [addTo]
        if folder != nil {
            let out = UIBarButtonItem(image: UIImage(systemName: "folder.badge.minus"), primaryAction: UIAction { [weak self] _ in self?.removeSelectedFromFolder() })
            out.accessibilityLabel = L("common.removeFromFolder")
            out.accessibilityIdentifier = "gridRemoveFromFolder"
            trailing.append(out)
        }
        if filter.favoriteOnly {
            let unfav = UIBarButtonItem(image: UIImage(systemName: "star.slash"), primaryAction: UIAction { [weak self] _ in self?.unfavoriteSelected() })
            unfav.accessibilityLabel = L("common.unfavorite")
            unfav.accessibilityIdentifier = "gridUnfavorite"
            trailing.append(unfav)
        }
        trailing.append(trash)
        for i in [share] + trailing { i.isEnabled = n > 0 }
        setToolbarItems([share, .flexibleSpace(), count, .flexibleSpace()] + trailing, animated: false)
    }

    private func shareSelected() { share(selectedMedia) }

    /// `tile`: asked for from that one's menu, not from the toolbar.
    private func share(_ items: [FeedItem], from tile: String? = nil) {
        guard !items.isEmpty else { return }
        let place = { [weak self] (sheet: UIActivityViewController) in
            guard let self, let pop = sheet.popoverPresentationController else { return }
            if let tile {
                pop.sourceView = self.grid
                pop.sourceRect = self.grid.transitionInfo(for: tile, in: self.grid, scrollToVisible: false)?.frame ?? CGRect(x: self.grid.bounds.midX, y: self.grid.bounds.midY, width: 1, height: 1)
            } else { pop.barButtonItem = self.toolbarItems?.first }
        }
        var ready: [URL] = []
        var toFetch: [FeedItem] = []
        for it in items {
            if let vp = Core.mediaViewPath(it.mediaId), vp.original {
                ready.append(vp.url)
            } else {
                toFetch.append(it)
            }
        }
        if toFetch.isEmpty {
            guard !ready.isEmpty else { return }
            let sheet = UIActivityViewController(activityItems: ready, applicationActivities: nil)
            place(sheet)
            present(sheet, animated: true)
            return
        }
        let alert = UIAlertController(title: L("offload.share.fetching"), message: "0 / \(toFetch.count)", preferredStyle: .alert)
        var task: Task<Void, Never>?
        alert.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel) { _ in task?.cancel() })
        present(alert, animated: true)
        task = Task { [weak self] in
            var fetched: [URL] = []
            var unavailable = 0
            for it in toFetch {
                if Task.isCancelled { break }
                let outcome = await OffloadSupport.ensureOriginal(it.mediaId) { _ in }
                switch outcome {
                case .done(let url): fetched.append(url)
                case .cancelled: break
                case .unavailable, .failed: unavailable += 1
                }
                await MainActor.run { alert.message = "\(fetched.count + unavailable) / \(toFetch.count)" }
            }
            // (read here: the dismissal's completion runs outside this task, where it is never set)
            let cancelled = Task.isCancelled
            await MainActor.run {
                alert.dismiss(animated: true) {
                    guard let self, !cancelled else { return }
                    let all = ready + fetched
                    if !fetched.isEmpty { NotificationCenter.default.post(name: .libraryChanged, object: nil) }
                    if all.isEmpty {
                        let err = UIAlertController(title: L("common.notDone"), message: L("offload.share.unavailable"), preferredStyle: .alert)
                        err.addAction(UIAlertAction(title: L("common.ok"), style: .default))
                        self.present(err, animated: true)
                        return
                    }
                    if unavailable > 0 {
                        self.notice(L("offload.share.someUnavailable", unavailable))
                    }
                    let sheet = UIActivityViewController(activityItems: all, applicationActivities: nil)
                    place(sheet)
                    self.present(sheet, animated: true)
                }
            }
        }
    }

    /// The folders to add `media` to (the selection when nil), and a new one.
    private func addToFolderItems(_ media: [String]? = nil) -> [UIMenuElement] {
        let ids = media ?? selectedMedia.map(\.mediaId)
        var acts: [UIMenuElement] = Core.folders().filter { $0.name != folder }.map { f in
            UIAction(title: f.name, image: UIImage(systemName: "folder")) { [weak self] _ in self?.add(ids, to: f.name) }
        }
        acts.append(UIAction(title: L("common.newFolderEllipsis"), image: UIImage(systemName: "folder.badge.plus")) { [weak self] _ in
            let a = UIAlertController(title: L("common.newFolder"), message: nil, preferredStyle: .alert)
            a.addTextField { $0.placeholder = L("common.folderName") }
            a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
            a.addAction(UIAlertAction(title: L("grid.createAndAdd"), style: .default) { _ in
                let n = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
                if !n.isEmpty { self?.add(ids, to: n) }
            })
            self?.present(a, animated: true)
        })
        return acts
    }

    /// The tag picker for `item` (or its whole post), as on a card in 浏览.
    private func showTagPicker(_ item: FeedItem, wholePost: Bool) {
        guard let scope = try? Core.postScope(item.postId) else { notice(L("post.unreadable.title")); return }
        let model = TagPickerModel(media: item, scope: scope, wholePost: wholePost)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.rootView = AnyView(TagPickerView(model: model) { [weak host] in
            host?.dismiss(animated: true)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        })
        host.view.backgroundColor = .clear
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }

    private let toast = ToastView()

    private func add(_ ids: [String], to name: String) {
        do {
            let receipt = try Core.action(.folderAdd, media: ids, folder: name)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            setSelecting(false)
            if receipt.count == 0 {
                notice(L("folder.allAlready", name))
            } else {
                notice(L("folder.added", receipt.count, name), undo: receipt)
            }
        } catch { notice(L("folder.addFailed", error.localizedDescription)) }
    }

    private func removeSelectedFromFolder() {
        guard let folder else { return }
        let ids = selectedMedia.map(\.mediaId)
        guard let receipt = try? Core.action(.folderRemove, media: ids, folder: folder), receipt.count > 0 else { return }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        setSelecting(false)
        notice(L("folder.removed", receipt.count, folder), undo: receipt)
    }

    private func setFavorite(_ on: Bool, media ids: [String]) {
        guard let receipt = try? Core.action(on ? .favorite : .unfavorite, media: ids), receipt.count > 0 else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        notice(L(on ? "favorite.added" : "favorite.removed", receipt.count), undo: receipt)
    }

    private func unfavoriteSelected() {
        let ids = selectedMedia.map(\.mediaId)
        guard !ids.isEmpty else { return }
        setSelecting(false)
        setFavorite(false, media: ids)
    }

    private func trashSelected() {
        let ids = selectedMedia.map(\.mediaId)
        guard !ids.isEmpty else { return }
        let a = UIAlertController(title: nil, message: L("grid.trashConfirm", ids.count), preferredStyle: .actionSheet)
        a.addAction(UIAlertAction(title: L("grid.moveToTrash"), style: .destructive) { [weak self] _ in
            guard let self, let receipt = try? Core.action(.trash, media: ids), receipt.count > 0 else { return }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            self.setSelecting(false)
            self.notice(L("trash.moved", receipt.count), undo: receipt)
        })
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.popoverPresentationController?.barButtonItem = toolbarItems?.last
        present(a, animated: true)
    }

    private func notice(_ text: String, undo receipt: Core.ActionReceipt? = nil) {
        if let receipt {
            toast.show(text, action: L("common.undo")) { [weak self] in
                do {
                    let msg = try Core.undo(receipt)
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                    ActivityCenter.shared.refreshStats()
                    self?.toast.show(msg)
                } catch {
                    self?.toast.show(error.localizedDescription)
                }
            }
        } else {
            toast.show(text)
        }
    }

    // MARK: Menu

    /// 排序方式 ▸ 默认 / 添加时间 / 发布时间, then 最新的在前 / 最早的在前 (greyed for 默认), as the
    /// Mac's More menu. Every grid follows the choice (`LibraryPrefs.gridSort`).
    static func sortMenu() -> UIMenu {
        let key = LibraryPrefs.gridSortKey
        let keys = LibraryPrefs.GridSortKey.allCases.map { k in
            UIAction(title: LibraryPrefs.gridSortTitle(k), state: k == key ? .on : .off) { _ in LibraryPrefs.gridSortKey = k }
        }
        let dirs = [true, false].map { newest in
            UIAction(title: L(newest ? "grid.sort.newest" : "grid.sort.oldest"), attributes: key == .none ? .disabled : [],
                     state: key != .none && LibraryPrefs.gridSortNewest == newest ? .on : .off) { _ in LibraryPrefs.gridSortNewest = newest }
        }
        let m = UIMenu(title: L("grid.sort"), image: UIImage(systemName: "arrow.up.arrow.down"), children: [
            UIMenu(options: .displayInline, children: keys), UIMenu(options: .displayInline, children: dirs),
        ])
        m.subtitle = LibraryPrefs.gridSortTitle(key)
        return m
    }

    private func menuItems() -> [UIMenuElement] {
        // (a media kind or a folder is not offered in 浏览)
        var acts: [UIMenuElement] = bin ? binMenuItems() : folder != nil || filter.kind != nil ? [] : [
            UIAction(title: L("grid.revealMedia"), image: UIImage(systemName: "rectangle.stack")) { [weak self] _ in
                guard let self else { return }
                self.onShowInBrowse?(self.filter)
            },
        ]
        if let folder {
            acts.append(UIAction(title: L("folder.exportZip"), image: UIImage(systemName: "doc.zipper")) { [weak self] _ in self?.exportFolderZip(folder) })
            // renamed: back to the folders, where it shows under its new name
            acts.append(UIAction(title: L("folder.renameEllipsis"), image: UIImage(systemName: "pencil")) { [weak self] _ in
                self?.renameFolder(folder) { _ in self?.navigationController?.popViewController(animated: true) }
            })
            acts.append(UIMenu(options: .displayInline, children: [
                UIAction(title: L("folder.deleteEllipsis"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    self?.confirmDeleteFolder(folder) { self?.navigationController?.popViewController(animated: true) }
                },
            ]))
        }
        return acts
    }
}
