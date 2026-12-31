import AppKit
import SwiftUI
import AVFoundation

/// Main window content: highlighted search chips, then the random card grid, shown once to its end.
final class MacFeedViewController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate, NSMenuDelegate {
    /// Settings asks the feed to show one folder (object: name, or nil for everything).
    static let showFolderNote = Notification.Name("MacShowFolder")
    /// object = a tag label: show only media with that tag.
    static let showLabelNote = Notification.Name("MacShowLabel")
    private var allItems: [FeedItem] = []
    private var entries: [[FeedItem]] = []
    /// The search, from the toolbar's token field (as on iOS): texts, tag source, fields, and
    /// the conditions 文件夹 / 最近 / 外部导入.
    private(set) var query = TokenQuery() { didSet { collection.visibleItems().forEach { ($0 as? FeedCard)?.highlight = query.marks } } }
    var terms: [String] { query.terms }
    /// Settings → 语义模糊搜索.
    /// A tag clicked on a card (or L("card.menu.searchTag")) goes into the toolbar's search field.
    var onSearchTag: ((String) -> Void)?
    /// A tag was renamed: the search field's capsule follows.
    var onRenameTerm: ((String, String) -> Void)?
    /// Ends the toolbar's search (`reveal` shows a media the search hid).
    var onClearSearch: (() -> Void)?
    /// A media to show once the next result is on screen (`reveal`).
    private var pendingReveal: FeedItem?
    /// Random order from the system RNG; ranks survive reloads until the next reshuffle.
    private var order = FeedOrder()
    /// "Only this author" / "only this tag" filters set from the right-click menus.
    private var sectionCount: Int { entries.isEmpty ? 0 : 1 }
    let toast = MacToast()
    /// Position in the unfiltered feed before a search/filter, restored when it is closed.
    private var savedBrowse: NSPoint?
    private var lastUnfiltered = true
    /// The viewer covering the feed (nil when browsing).
    private var viewer: MacPhotoView?
    private var viewerSource: ((FeedItem) -> NSRect?)?
    private var gridTransitionInfo: ((FeedItem, Bool) -> MacGridTileTransitionInfo?)?
    private var gridSetHiddenMediaId: ((String?) -> Void)?
    private var gridTransitionOverlay: NSView?
    private var isClosingViewer = false
    private let scroll = NSScrollView()
    let collection = ResizingFeedCollectionView()
    /// The row above the cards (the statistics on its right).
    private let emptyLabel = NSTextField(labelWithString: "")
    /// Every video card at least half in view plays, muted, with a player of its own.
    private lazy var inline: InlineVideos<FeedCard> = InlineVideos(
        attach: { [weak self] card, player in self?.attachInline(card, player) },
        detach: { _, card in card?.setInlinePlayer(nil) },
        frameReady: { [weak self] url, image in
            for case let card as FeedCard in self?.collection.visibleItems() ?? [] where card.current?.fileURL == url {
                card.showInlineStill(image)
            }
        })
    private var generation = 0

    override func viewDidLayout() {
        super.viewDidLayout()
        // the toolbar's height (the page's safe area) is the room above the first cards
        let top = view.safeAreaInsets.top
        if abs(scroll.contentInsets.top - top) > 0.5 {
            let atTop = scroll.contentView.bounds.origin.y <= -scroll.contentInsets.top + 1
            scroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: 0, right: 0)
            // (the scroll bar keeps clear of the toolbar by the same inset: with one of its own as well
            // it began that much lower again, and looked as if the page never got to its top)
            scroll.scrollerInsets = NSEdgeInsets()
            if atTop { scrollToTop() }
        }
    }

    /// The first row of cards just below the toolbar (the page runs up under it: its top is the
    /// scroll view's top inset, not the document's origin).
    private func scrollToTop() { scroll(to: -scroll.contentInsets.top) }
    private func scroll(to y: CGFloat) {
        let c = scroll.contentView
        c.scroll(to: c.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: c.bounds.size)).origin)
        scroll.reflectScrolledClipView(c)
    }

    /// What is being looked at, to find again once the cards changed: the page's top (which then
    /// shows the newest), or the first cards on screen and how far they are from its edge.
    private enum Place { case top, cards([(key: String, y: CGFloat)]) }
    private func place(of list: [[FeedItem]]) -> Place {
        let y = scroll.contentView.bounds.minY
        guard y > -scroll.contentInsets.top + 1 else { return .top }
        let seen = NSRect(x: 0, y: y + scroll.contentInsets.top, width: collection.bounds.width, height: max(1, scroll.contentView.bounds.height - scroll.contentInsets.top))
        let shown = masonry.layoutAttributesForElements(in: seen).filter { $0.representedElementCategory == .item }
            .compactMap { a in a.indexPath.map { (item: $0.item, y: a.frame.minY - y) } }.filter { list.indices.contains($0.item) }.sorted { abs($0.y) < abs($1.y) }
        return .cards(shown.map { (entryKey(list[$0.item]), $0.y) })
    }
    /// Back to it. (None of those cards is left: the page stays where it was.)
    private func goBack(to place: Place) {
        collection.layoutSubtreeIfNeeded()
        guard case .cards(let seen) = place else { return scrollToTop() }
        let now = Dictionary(entries.enumerated().map { (entryKey($1), $0) }, uniquingKeysWith: { a, _ in a })
        for s in seen {
            if let i = now[s.key], let f = masonry.layoutAttributesForItem(at: IndexPath(item: i, section: 0))?.frame { return scroll(to: f.minY - s.y) }
        }
        scroll(to: scroll.contentView.bounds.minY)
    }

    override func loadView() {
        // one background from the window's top edge down, under the toolbar and the chip row
        let root = MacOpaqueView(color: MacCardView.feedBackground)
        let layout = masonry
        layout.height = { [weak self] i, w in
            guard let self, i < self.entries.count else { return w * FeedCard.mediaRatio }
            let e = self.entries[i]
            self.cardHeights.prepare(width: w, sizeKey: "")
            let key = self.entryKey(e)
            let caption = self.cardHeights.height(key + "#\(e.first?.cardContentKey ?? 0)") { MacCardLayout(item: e.first, width: w).captionHeight }
            return caption + cardMediaHeight(e, width: w, position: CGFloat(self.cardPages.page(of: key, count: e.count)), exact: true)
        }
        layout.mediaHeight = { [weak self] i, w in
            guard let self, i < self.entries.count else { return w * FeedCard.mediaRatio }
            let e = self.entries[i]
            return cardMediaHeight(e, width: w, position: CGFloat(self.cardPages.page(of: self.entryKey(e), count: e.count)), exact: true)
        }
        collection.collectionViewLayout = layout
        collection.dataSource = self
        collection.delegate = self
        collection.backgroundColors = [MacCardView.feedBackground]
        collection.register(FeedCard.self, forItemWithIdentifier: FeedCard.id)
        collection.register(MacFeedEnd.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionFooter, withIdentifier: MacFeedEnd.id)
        let menu = NSMenu()
        menu.delegate = self
        collection.menu = menu
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.font = .systemFont(ofSize: 15)
        [scroll, emptyLabel, toast].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; root.addSubview($0) }
        // the cards fill the whole page, up to the window's top edge: they start below the
        // toolbar (a top inset as tall as it, `viewDidLayout`) and scroll on under it
        scroll.automaticallyAdjustsContentInsets = false
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor), emptyLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            toast.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            toast.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -24),
        ])
        view = root
        #if DEBUG
        if ProcessInfo.processInfo.environment["TL_SCROLL_TOUR"] != nil { debugScrollTour() }
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(libraryChanged), name: .libraryChanged, object: nil)
        NotificationCenter.default.addObserver(forName: LibraryPrefs.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        NotificationCenter.default.addObserver(forName: Self.showLabelNote, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let l = n.object as? String else { return }
                var f = FeedFilter(); f.labels = [l]
                self.search(f, replacing: true)
            }
        }
        NotificationCenter.default.addObserver(forName: Self.showFolderNote, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { self?.showFolder(n.object as? String); self?.view.window?.makeKeyAndOrderFront(nil) }
        }
        NotificationCenter.default.addObserver(forName: SyncService.warning, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let text = n.userInfo?["text"] as? String else { return }
                if n.userInfo?["settings"] as? Bool == true {
                    self.toast.show(text, action: L("feed.openSystemSettings")) { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!) }
                } else { self.toast.show(text) }
            }
        }
        reload()
    }

    /// Card heights by entry (measuring post text is the costly part of laying out the grid).
    private let cardHeights = CardHeightCache()
    private let masonry = MacFeedMasonryLayout()

    private func entryKey(_ e: [FeedItem]) -> String { e.first?.postId ?? "" }

    /// After a change in the library, updates the grid without reloading it: removed cards fade
    /// out, changed cards update in place (no flash, no lost position). False when
    /// cards were added or reordered; the caller then reloads.
    private func incrementalUpdate(from old: [[FeedItem]]) -> Bool {
        guard !old.isEmpty, !entries.isEmpty, collection.numberOfSections == 1,
              collection.numberOfItems(inSection: 0) == old.count else { return false }
        let oldKeys = old.map(entryKey), newKeys = entries.map(entryKey)
        let keep = Set(newKeys), had = Set(oldKeys)
        // what stays keeps its order (a new order reloads); what came in (a sync, a download) is
        // inserted, so the cards already there are not loaded again: a reload made them all flash
        guard oldKeys.filter({ keep.contains($0) }) == newKeys.filter({ had.contains($0) }) else { return false }
        let removed = Set(oldKeys.indices.filter { !keep.contains(oldKeys[$0]) }.map { IndexPath(item: $0, section: 0) })
        let added = Set(newKeys.indices.filter { !had.contains(newKeys[$0]) }.map { IndexPath(item: $0, section: 0) })
        if !removed.isEmpty || !added.isEmpty {
            // The grid finishes any pending layout before a batch, asking for cards at their old
            // places: they have to get the old entries, or a card moves up showing the next one's.
            let fresh = entries
            entries = old
            collection.layoutSubtreeIfNeeded()
            let place = added.isEmpty ? nil : place(of: old)
            let batch = {
                self.entries = fresh
                self.collection.deleteItems(at: removed)
                self.collection.insertItems(at: added)
            }
            // a card taken away goes as before (animated); cards coming in (a sync brings many) just appear
            if added.isEmpty { collection.animator().performBatchUpdates(batch) }
            else { collection.performBatchUpdates(batch); if let place { goBack(to: place) } }
        }
        let oldByKey = Dictionary(old.map { (entryKey($0), $0) }, uniquingKeysWith: { a, _ in a })
        for ip in collection.indexPathsForVisibleItems() where ip.item < entries.count && oldByKey[entryKey(entries[ip.item])] != entries[ip.item] {
            (collection.item(at: ip) as? FeedCard)?.refresh(entries[ip.item])
        }
        return true
    }

    // MARK: Data

    /// What the search's capsules ask for (the only filters there are).
    private var currentFilter: FeedFilter { query.filter(over: FeedFilter()) }

    /// A filter (only this author, this tag, this folder, the recent posts…) is a search: its
    /// capsules go into the toolbar's field ("名字 用户", "标签名 标签", "文件夹 名字").
    var onSearchKeys: ((_ keys: [String], _ replacing: Bool) -> Void)?
    func search(_ f: FeedFilter, replacing: Bool = false) { onSearchKeys?(TokenQuery.keys(for: f), replacing) }

    private let reloadWork = LatestWork()
    private let sizesWatcher = MediaSizesWatcher()
    #if DEBUG
    /// The debug tour: turns the card with the most pages to its end and back; reports its height
    /// on each frame (it must move smoothly to each page's height) and where the card under it is.
    func debugCardPages(_ report: @escaping (String) -> Void) {
        guard let ip = collection.indexPathsForVisibleItems().filter({ (collection.item(at: $0) as? FeedCard)?.items.count ?? 0 > 1 }).min(), let card = collection.item(at: ip) as? FeedCard else { return report("no card with pages") }
        var log = "pages \(card.items.map { "\($0.width)x\($0.height)" }) width \(Int(card.view.bounds.width)):"
        var sampled: [Int] = []
        let sampler = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in sampled.append(Int(card.view.bounds.height)) }
        RunLoop.main.add(sampler, forMode: .common)
        func stop(_ i: Int) {
            guard i < card.items.count else {
                sampler.invalidate()
                card.show(page: 0)
                return report(log)
            }
            sampled.removeAll()
            card.show(page: i)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                let w = card.view.bounds.width
                let want = card.captionHeight + cardMediaHeight(card.items, width: w, position: CGFloat(i))
                var steps: [Int] = []
                for v in sampled where steps.last != v { steps.append(v) }
                log += " p\(i) got \(Int(card.view.bounds.height)) want \(Int(want)) mediaGapFree \(abs(card.mediaView.bounds.height - ceil(w * card.items[i].cardMediaRatio)) < 1.5) frames \(steps.count);"
                stop(i + 1)
            }
        }
        stop(1)
    }
    #endif

    private var cardPages = CardPages()
    private var resizing: [(card: FeedCard, from: CGFloat, to: CGFloat, start: CFTimeInterval)] = []
    private var resizeTimer: Timer?

    /// A card turned its page: it goes to that page's height with a spring, and the cards under it
    /// move along.
    private func pageChanged(_ card: FeedCard) {
        cardPages.set(card.page, for: entryKey(card.items))
        let width = card.view.bounds.width
        guard width > 0 else { return }
        resizing.removeAll { $0.card === card }
        let to = card.captionHeight + cardMediaHeight(card.items, width: width, position: CGFloat(card.page), exact: true)
        resizing.append((card, card.view.bounds.height, to, CACurrentMediaTime()))
        guard resizeTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.resizeStep() } }
        RunLoop.main.add(t, forMode: .common)
        resizeTimer = t
    }

    private func resizeStep() {
        let now = CACurrentMediaTime()
        for r in resizing {
            guard let ip = collection.indexPath(for: r.card) else { continue }
            // critically damped: quick at first, settling without a bounce
            let x = (now - r.start) * 16
            let done = x > 7
            let h = done ? r.to : r.from + (r.to - r.from) * CGFloat(1 - (1 + x) * exp(-x))
            let grown = masonry.resize(item: ip.item, height: h)
            // later passes move with the pass's height: what is on screen stays where it is
            if grown != 0, ip.section > 0, let clip = collection.enclosingScrollView?.contentView {
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + grown * CGFloat(ip.section)))
            }
        }
        resizing.removeAll { (now - $0.start) * 16 > 7 || collection.indexPath(for: $0.card) == nil }
        collection.layoutSubtreeIfNeeded()
        if resizing.isEmpty { resizeTimer?.invalidate(); resizeTimer = nil }
    }

    func reload(keepPosition: Bool = false) {
        generation += 1
        let gen = generation
        let f = currentFilter
        let activeFilter = f
        let fields = query.searchFields
        let req = FeedRequest(terms: terms, scope: query.scope, newestFirst: LibraryPrefs.feedByAdded, fields: fields, filter: activeFilter, wholePosts: true)
        // a search that asks for something and its opposite finds nothing, without asking the core
        let contradictory = query.isContradictory
        reloadWork.submit { [weak self] isCurrent in
            guard let self, isCurrent() else { return }
            let items = contradictory ? [] : await Task.detached(priority: .userInitiated) { (try? Core.feed(req)) ?? [] }.value
            ActivityCenter.shared.firstFeedRead()
            guard gen == self.generation else { return }
            self.shownGeneration = gen
            self.sizesWatcher.watch(items) { [weak self] in self?.reload(keepPosition: true) }
            defer {
                if let r = self.pendingReveal {
                    self.pendingReveal = nil
                    DispatchQueue.main.async { self.scrollTo(r) }
                }
            }
            let nowUnfiltered = self.terms.isEmpty && activeFilter.isEmpty && !contradictory
            if self.lastUnfiltered && !nowUnfiltered { self.savedBrowse = self.scroll.contentView.bounds.origin }
            let restore = !self.lastUnfiltered && nowUnfiltered ? self.savedBrowse : nil
            if restore != nil { self.savedBrowse = nil }
            self.lastUnfiltered = nowUnfiltered
            let oldEntries = self.entries, place = self.place(of: oldEntries)
            self.allItems = LibraryPrefs.feedByAdded ? items : self.order.apply(items)
            self.rebuildEntries()
            self.masonry.invalidateHeights()
            if keepPosition, restore == nil, self.incrementalUpdate(from: oldEntries) {
                self.emptyLabel.isHidden = !items.isEmpty
                DispatchQueue.main.async { self.updateInline() }
                return
            }
            self.collection.reloadData()
            if let r = restore { self.collection.layoutSubtreeIfNeeded(); self.scroll.contentView.scroll(to: r); self.scroll.reflectScrolledClipView(self.scroll.contentView) }
            else if keepPosition { self.goBack(to: place) } else { self.scrollToTop() }
            self.emptyLabel.stringValue = nowUnfiltered ? L("feed.empty.library.mac") : L("feed.empty.noMatch")
            self.emptyLabel.isHidden = !items.isEmpty
            DispatchQueue.main.async { self.updateInline() }
        }
    }

    func reshuffle() {
        order.reshuffle(); savedBrowse = nil; reload()
    }

    var onByAddedChanged: ((Bool) -> Void)?
    /// 按添加时间排序, newest first.
    func setByAdded(_ on: Bool) {
        LibraryPrefs.feedByAdded = on
        onByAddedChanged?(on)
        savedBrowse = nil
        reload()
    }

    /// "在浏览中查看帖子" from a grid: the card of that media's post in the middle of the
    /// browse, turned to that media and briefly marked. A search or filter that hides it is
    /// cleared first (the browse order stays as it was).
    func reveal(_ item: FeedItem) {
        if allItems.contains(where: { $0.mediaId == item.mediaId }) { return scrollTo(item) }
        pendingReveal = item
        if query != TokenQuery() { onClearSearch?() } else { reload() }
    }

    private func scrollTo(_ item: FeedItem) {
        guard let i = entries.firstIndex(where: { $0.contains { $0.mediaId == item.mediaId } }), sectionCount > 0 else {
            toast.show(L("feed.reveal.notFound"))
            return
        }
        let ip = IndexPath(item: i, section: 0)
        collection.layoutSubtreeIfNeeded()
        collection.scrollToItems(at: [ip], scrollPosition: .centeredVertically)
        collection.layoutSubtreeIfNeeded()
        DispatchQueue.main.async {
            guard let card = self.collection.item(at: ip) as? FeedCard else { return }
            if let page = card.items.firstIndex(where: { $0.mediaId == item.mediaId }) { card.show(page: page) }
            card.flash()
            self.updateInline()
        }
    }

    private func rebuildEntries() {
        entries = LibraryPrefs.feedByAdded ? FeedOrder.postsInPlace(allItems) : order.posts(allItems)
    }

    /// The media of everything the current search shows (all of it, not only what is on screen),
    /// and whether that is already the answer to the latest search.
    var resultMediaIds: [String] { allItems.map(\.mediaId) }
    var resultsAreCurrent: Bool { shownGeneration == generation }
    private var shownGeneration = -1

    private var pendingReload: DispatchWorkItem?
    @objc private func libraryChanged() {
        pendingReload?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.reload(keepPosition: true) }
        pendingReload = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    // MARK: Chips

    /// The toolbar's search changed.
    func applyQuery(_ q: TokenQuery) {
        guard q != query else { return }
        query = q
        reload()
    }

    /// A tag to search for, from a card: it becomes a capsule in the toolbar's search field.
    func addTerm(_ raw: String) { onSearchTag?(raw) }

    // MARK: Collection

    func numberOfSections(in cv: NSCollectionView) -> Int { sectionCount }

    func collectionView(_ cv: NSCollectionView, numberOfItemsInSection section: Int) -> Int { entries.count }

    func collectionView(_ cv: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind, at ip: IndexPath) -> NSView {
        let v = cv.makeSupplementaryView(ofKind: kind, withIdentifier: MacFeedEnd.id, for: ip) as! MacFeedEnd
        v.configure(count: entries.count)
        return v
    }

    func collectionView(_ cv: NSCollectionView, itemForRepresentedObjectAt ip: IndexPath) -> NSCollectionViewItem {
        #if DEBUG
        let t0 = CACurrentMediaTime(); defer { debugConfigureTime += CACurrentMediaTime() - t0; debugConfigures += 1 }
        #endif
        let card = cv.makeItem(withIdentifier: FeedCard.id, for: ip) as! FeedCard
        card.menuForTag = { [weak self] t, item in self?.tagMenu(t, item: item) }
        card.menuForFavorite = { [weak self] item in self?.favoriteMenu(item: item) }
        card.highlight = query.marks
        let e = entries[ip.item % entries.count]
        card.startPage = cardPages.page(of: entryKey(e), count: e.count)
        card.refresh(e)
        card.onOpen = { [weak self, weak card] it in self?.open(it, from: card) }
        card.onTag = { [weak self] l in
            guard let self else { return }
            var f = FeedFilter(); f.labels = [l]
            self.search(f)
        }
        card.onFavorite = { [weak self] in guard let self, !self.query.favorite else { return }; self.toggleFavoriteOnly() }
        card.onRecent = { [weak self] in guard let self, !self.query.recent else { return }; self.toggleRecentOnly() }
        card.onAddTag = { [weak self] card, anchor, rect in self?.showTagPicker(card, anchor: anchor, rect: rect) }
        card.onPage = { [weak self, weak card] in
            guard let self, let card else { return }
            if let item = card.current { card.showInlineStill(self.inline.frame(for: item.fileURL)) }
            self.pageChanged(card)
            self.updateInline()
        }
        return card
    }

    /// A card came on screen: re-check which video plays (a short result list never scrolls).
    private var pendingInline: DispatchWorkItem?
    func collectionView(_ cv: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt ip: IndexPath) {
        if let card = item as? FeedCard, let media = card.current, media.kind == .video {
            card.showInlineStill(inline.frame(for: media.fileURL))
        }
        scheduleInlineUpdate()
    }

    private func scheduleInlineUpdate() {
        guard pendingInline == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            self?.pendingInline = nil
            self?.updateInline()
        }
        pendingInline = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: w)
    }

    func collectionView(_ cv: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt ip: IndexPath) {
        if let card = item as? FeedCard { inline.stop { $0 === card } }
    }

    @objc private func scrolled() {
        prefetchAhead()
        scheduleInlineUpdate()
        trackReading()
    }

    /// Reading on (scrolling down) or back up, for the search field's width (as Windows' bar: long
    /// at the top, narrower while reading down, long again going back up). A little travel the
    /// same way first, so small jitters of the wheel or trackpad don't flicker it.
    var onReading: ((Bool) -> Void)?
    #if DEBUG
    /// TL_SCROLL_TOUR: reads down a little, then back to the top (the search field's width follows).
    func debugScrollTour() {
        for (t, y) in [(4.0, 300.0), (4.3, 600.0), (4.6, 900.0), (8.0, 600.0), (8.3, 300.0), (8.6, 0.0)] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                guard let self else { return }
                self.scroll.contentView.scroll(to: NSPoint(x: 0, y: y - self.scroll.contentInsets.top))
                self.scroll.reflectScrolledClipView(self.scroll.contentView)
            }
        }
    }
    #endif
    private var lastReadY: CGFloat = 0, readTravel: CGFloat = 0
    private func trackReading() {
        let y = scroll.contentView.bounds.origin.y + scroll.contentInsets.top
        let d = y - lastReadY
        lastReadY = y
        if y < 40 { readTravel = 0; onReading?(false); return }
        readTravel = (d >= 0) == (readTravel >= 0) ? readTravel + d : d
        if readTravel > 24 { onReading?(true) } else if readTravel < -40 { onReading?(false) }
    }

    private var lastPrefetchY: CGFloat = .nan
    private func prefetchAhead() {
        let visible = scroll.contentView.documentVisibleRect
        let y = visible.minY
        if abs(y - lastPrefetchY) < visible.height / 4 { return }   // at most every quarter screen
        let down = lastPrefetchY.isNaN || y >= lastPrefetchY
        lastPrefetchY = y
        let ahead = down ? NSRect(x: visible.minX, y: visible.maxY, width: visible.width, height: visible.height)
                         : NSRect(x: visible.minX, y: visible.minY - visible.height, width: visible.width, height: visible.height)
        guard !entries.isEmpty, let attrs = collection.collectionViewLayout?.layoutAttributesForElements(in: ahead) else { return }
        // nearest first: the loader decodes the newest request first
        let ips = attrs.filter { $0.representedElementCategory == .item }.compactMap(\.indexPath)
            .sorted { down ? $0 > $1 : $0 < $1 }
        MacMediaLoader.shared.prefetch(ips.compactMap { entries[$0.item % entries.count].first }, maxPixel: FeedCard.decodePixels)
        for ip in ips {
            let items = entries[ip.item % entries.count]
            guard !items.isEmpty else { continue }
            let page = cardPages.page(of: entryKey(items), count: items.count)
            inline.prefetchFrame(for: items[page])
        }
    }

    /// Muted autoplay for every video card at least half in view.
    private func updateInline() {
        guard viewer == nil else { return }
        // not while a collection covers 浏览
        if covered { detachInline(); return }
        let visible = scroll.contentView.documentVisibleRect
        var wanted: [InlineVideos<FeedCard>.Card] = []
        for case let card as FeedCard in collection.visibleItems() {
            guard let item = card.current, item.kind == .video else { continue }
            let media = card.mediaView.convert(card.mediaView.bounds, to: collection)
            let f = media.intersection(visible)
            guard !f.isEmpty else { continue }
            let ratio = (f.width * f.height) / max(media.width * media.height, 1)
            wanted.append((card, item, ratio >= 0.5))
        }
        inline.show(wanted)
        // a player given back for a card no longer in view goes
        inline.dropReturned()
    }

    private func detachInline() {
        inline.stopAll()
    }

    private func attachInline(_ card: FeedCard, _ player: AVPlayer) {
        #if DEBUG
        debugInlineSwaps += 1
        #endif
        if let item = card.current { card.showInlineStill(inline.frame(for: item.fileURL)) }
        card.setInlinePlayer(player)
    }

    /// Opens a media of another list (a grid) inside the main window: ← → goes through that list.
    func openMedia(_ item: FeedItem, in list: [FeedItem], source: ((FeedItem) -> NSRect?)? = nil,
                   gridTransition: ((FeedItem, Bool) -> MacGridTileTransitionInfo?)? = nil,
                   setHiddenMediaId: ((String?) -> Void)? = nil) {
        open(item, in: list, player: nil, fromCards: false, source: source, transition: gridTransition, setHidden: setHiddenMediaId)
    }

    /// Opens a media of a card here: it zooms from the card, and back into the card of the media it
    /// is closed on.
    private func open(_ item: FeedItem, from card: FeedCard? = nil) {
        guard viewer == nil else { return }
        // every media in the order of the cards, so ← → goes on past the post into the next
        let listed = entries.flatMap { $0 }
        let post = listed.contains { $0.mediaId == item.mediaId } ? listed : allItems.filter { $0.postId == item.postId }.sorted { $0.ordinal < $1.ordinal }
        // the viewer takes the card's own player (one player for both: nothing starts again)
        let lent = item.kind == .video ? card.flatMap { inline.lend(for: $0, item: item) } : nil
        open(item, in: post.isEmpty ? [item] : post, player: lent, fromCards: true,
             source: { [weak self] in self?.cardTransition($0, scrolling: true)?.frameInWindow },
             transition: { [weak self] in self?.cardTransition($0, scrolling: $1) },
             setHidden: { [weak self] id in self?.setHiddenMedia(id) })
    }

    private func open(_ item: FeedItem, in list: [FeedItem], player: AVPlayer?, fromCards: Bool, source: ((FeedItem) -> NSRect?)?,
                      transition: ((FeedItem, Bool) -> MacGridTileTransitionInfo?)?, setHidden: ((String?) -> Void)?) {
        guard viewer == nil else { return }
        detachInline()
        // photos and videos alike: the viewer shows a video as a page (one from a card plays on
        // from where it was)
        let v = MacPhotoView(items: list, index: list.firstIndex { $0.mediaId == item.mediaId } ?? 0,
                             player: player, giveBack: { [weak self] in self?.inline.giveBack($0) },
                             videoPosition: fromCards ? { [weak self] in self?.inline.position(for: $0.mediaId) ?? .zero } : nil,
                             saveVideoPosition: fromCards ? { [weak self] in self?.inline.savePosition($1, for: $0.mediaId) } : nil)
        v.onClose = { [weak self] in self?.closeViewer() }
        v.tagMenu = { [weak self] t, item, tags in self?.tagMenu(t, item: item, beside: tags) }
        // two fingers pull it shut, back to where the media belongs
        if let transition {
            v.onPulledShut = { [weak self] in self?.closeViewer(pulled: true) }
            v.home = { transition($0, true) }
            v.hideAtHome = { setHidden?($0) }
        }
        showViewer(v, source: source, gridTransition: transition, setHiddenMediaId: transition == nil ? nil : setHidden)
    }

    // MARK: The card a media zooms from and back into

    /// Where a media is on its card. `scrolling` (on the way back): its card is turned to it and
    /// brought on screen first, since the viewer may have gone on to any other media. Nil when no
    /// card here has it (a search that no longer finds it).
    private func cardTransition(_ item: FeedItem, scrolling: Bool) -> MacGridTileTransitionInfo? {
        func info(_ card: FeedCard) -> MacGridTileTransitionInfo? {
            guard card.current?.mediaId == item.mediaId, let frame = card.viewerSourceFrame else { return nil }
            return MacGridTileTransitionInfo(mediaId: item.mediaId, frameInWindow: frame, cornerRadius: MacCardView.radius,
                                             image: card.mediaImage.image, corners: card.viewerSourceCorners(for: frame))
        }
        let cards = collection.visibleItems().compactMap { $0 as? FeedCard }
        guard scrolling else { return cards.lazy.compactMap(info).first }
        guard let i = entries.firstIndex(where: { $0.contains { $0.mediaId == item.mediaId } }),
              let page = entries[i].firstIndex(where: { $0.mediaId == item.mediaId }) else { return nil }
        let key = entryKey(entries[i]), clip = scroll.contentView.bounds, top = clip.minY + scroll.contentInsets.top
        func place(_ pass: Int) -> NSRect { masonry.layoutAttributesForItem(at: IndexPath(item: i, section: pass))?.frame ?? .zero }
        let passes = (0..<collection.numberOfSections).map(place)
        guard let first = passes.first,
              let pass = FeedReturn.nearest(passes.map(\.minY), height: masonry.mediaHeight?(i, first.width) ?? first.height, visibleTop: top, visibleBottom: clip.maxY) else { return nil }
        let ip = IndexPath(item: i, section: pass)
        // the card as tall as that page wants it, at once (turning a page by hand is animated)
        if cardPages.page(of: key, count: entries[i].count) != page {
            cardPages.set(page, for: key)
            if let w = masonry.layoutAttributesForItem(at: ip)?.frame.width, let h = masonry.height?(i, w) { _ = masonry.resize(item: i, height: h) }
            (collection.item(at: ip) as? FeedCard)?.show(page: page)
        }
        collection.layoutSubtreeIfNeeded()
        guard let frame = masonry.layoutAttributesForItem(at: ip)?.frame else { return nil }
        let media = masonry.mediaHeight?(i, frame.width) ?? frame.height
        if let y = FeedReturn.scroll(top: frame.minY, height: media, visibleTop: top, visibleBottom: clip.maxY) {
            scroll(to: y - scroll.contentInsets.top)
            collection.layoutSubtreeIfNeeded()
        }
        guard let card = collection.item(at: ip) as? FeedCard else { return nil }
        if card.current?.mediaId != item.mediaId { card.show(page: page) }
        card.view.layoutSubtreeIfNeeded()
        return info(card)
    }

    /// The card's own picture is away while the media is in the air (nil: all are there).
    private func setHiddenMedia(_ id: String?) {
        for case let card as FeedCard in collection.visibleItems() { card.mediaAway = id != nil && card.current?.mediaId == id }
    }

    private func showViewer(_ v: MacPhotoView, source: ((FeedItem) -> NSRect?)?,
                            gridTransition: ((FeedItem, Bool) -> MacGridTileTransitionInfo?)?,
                            setHiddenMediaId: ((String?) -> Void)?) {
        viewer?.removeFromSuperview()
        gridTransitionOverlay?.removeFromSuperview()
        gridTransitionOverlay = nil
        gridSetHiddenMediaId?(nil)
        viewer = v
        viewerSource = source
        gridTransitionInfo = gridTransition
        gridSetHiddenMediaId = setHiddenMediaId
        isClosingViewer = false
        v.translatesAutoresizingMaskIntoConstraints = false
        // the sidebar stays and lies over it (a photo that is near goes on under it)
        let host = viewerHost?() ?? view
        host.addSubview(v)
        NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: host.topAnchor), v.bottomAnchor.constraint(equalTo: host.bottomAnchor),
                                     v.leadingAnchor.constraint(equalTo: host.leadingAnchor), v.trailingAnchor.constraint(equalTo: host.trailingAnchor)])
        // Hide detail-pane toolbar chrome and floating overlays while the viewer covers the content area.
        setImmersive(true)
        toast.isHidden = true
        view.window?.makeFirstResponder(v)
        host.layoutSubtreeIfNeeded()
        if gridTransition != nil {
            animateGridViewer(v, opening: true)
        } else {
            animateViewer(v, source: nil, opening: true)
        }
    }

    /// `pulled`: by two fingers, from where they left the picture.
    private func closeViewer(pulled: Bool = false) {
        guard let v = viewer, !isClosingViewer else { return }
        isClosingViewer = true
        LeftoverMomentum.swallow()
        if !pulled { v.finishMotion() }
        setImmersive(false)
        v.superview?.layoutSubtreeIfNeeded()
        let finishClose: () -> Void = { [weak self, weak v] in
            guard let self, let v, self.viewer === v else { return }
            v.teardown()
            v.removeFromSuperview()
            self.gridSetHiddenMediaId?(nil)
            self.viewer = nil
            self.viewerSource = nil
            self.gridTransitionInfo = nil
            self.gridSetHiddenMediaId = nil
            self.isClosingViewer = false
            let grid = self.responderAfterViewer?()
            if grid != nil { self.onViewerReturned?(v.current) }
            else { self.view.window?.makeFirstResponder(grid ?? self.collection) }
            self.updateInline()
        }
        if pulled {
            v.depart { [weak v] in
                v?.hideAtHome?(nil)
                finishClose()
            }
        } else if gridTransitionInfo != nil {
            animateGridViewer(v, opening: false, completion: finishClose)
        } else {
            animateViewer(v, source: viewerSource?(v.current), opening: false, completion: finishClose)
        }
    }

    /// Closes the viewer immediately without a zoom-out animation (e.g. when switching sidebar items).
    func dismissViewerImmediately() {
        guard let v = viewer else { return }
        isClosingViewer = false
        gridTransitionOverlay?.removeFromSuperview()
        gridTransitionOverlay = nil
        gridSetHiddenMediaId?(nil)
        v.hideAtHome?(nil)
        v.teardown()
        v.layer?.removeAllAnimations()
        v.layer?.mask = nil
        v.removeFromSuperview()
        viewer = nil
        viewerSource = nil
        gridTransitionInfo = nil
        gridSetHiddenMediaId = nil
        setImmersive(false)
        view.window?.makeFirstResponder(responderAfterViewer?() ?? collection)
        updateInline()
    }

    private static func aspectFillFrame(of content: CGSize, inside bounds: CGSize) -> CGRect {
        guard content.width > 0, content.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGRect(origin: .zero, size: bounds)
        }
        let scale = max(bounds.width / content.width, bounds.height / content.height)
        let w = content.width * scale
        let h = content.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    /// Apple Photos-style macOS Metal grid transition: hides the active tile in the Metal grid,
    /// morphs a crisp uncropped image inside a continuous-corner clipping layer between the square
    /// tile rect and the full aspect-fit media rect, and restores the Metal tile synchronously.
    private func animateGridViewer(_ viewer: MacPhotoView, opening: Bool, completion: @escaping () -> Void = {}) {
        guard let host = viewer.superview,
              let info = gridTransitionInfo?(viewer.current, !opening),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            gridSetHiddenMediaId?(nil)
            if opening { viewer.alphaValue = 0 }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.16
                viewer.animator().alphaValue = opening ? 1 : 0
            }, completionHandler: completion)
            return
        }

        if opening, let img = info.image {
            viewer.showTransitionPoster(img)
        }
        let media = viewer.mediaFrame
        let destFrame = host.convert(media, from: viewer)
        let tileFrame = host.convert(info.frameInWindow, from: nil)
        guard !destFrame.isEmpty, !tileFrame.isEmpty else {
            gridSetHiddenMediaId?(nil)
            if opening { viewer.alphaValue = 0 }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.16
                viewer.animator().alphaValue = opening ? 1 : 0
            }, completionHandler: completion)
            return
        }

        let morphImage = viewer.currentPhotoImage ?? info.image ?? viewer.page?.shownImage
        guard let cgImage = morphImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            // Live video without a cached poster falls back to the classic layer-mask zoom.
            animateViewer(viewer, source: info.frameInWindow, opening: opening, completion: completion)
            return
        }

        gridTransitionOverlay?.removeFromSuperview()
        gridSetHiddenMediaId?(info.mediaId)

        let overlay = NSView(frame: host.bounds)
        overlay.wantsLayer = true
        overlay.autoresizingMask = [.width, .height]
        host.addSubview(overlay, positioned: .above, relativeTo: viewer)
        gridTransitionOverlay = overlay
        #if DEBUG
        if !opening { overlay.layer?.speed = Float(1 / MacPhotoView.slow) }
        #endif

        let rootLayer = overlay.layer!
        let backdrop = CALayer()
        backdrop.frame = overlay.bounds
        // as behind the viewer: the window's colour under the sidebar, black where the media is
        host.effectiveAppearance.performAsCurrentDrawingAppearance { backdrop.backgroundColor = NSColor.windowBackgroundColor.cgColor }
        let dark = CALayer()
        dark.frame = host.convert(viewer.darkRect, from: viewer)
        dark.backgroundColor = NSColor.black.cgColor
        backdrop.addSublayer(dark)
        backdrop.opacity = opening ? 0 : 1
        rootLayer.addSublayer(backdrop)

        let fromOuter = opening ? tileFrame : destFrame
        let toOuter = opening ? destFrame : tileFrame
        let contentSize = CGSize(width: cgImage.width, height: cgImage.height)
        let tileInner = Self.aspectFillFrame(of: contentSize, inside: tileFrame.size)
        let fullInner = CGRect(origin: .zero, size: destFrame.size)
        let fromInner = opening ? tileInner : fullInner
        let toInner = opening ? fullInner : tileInner

        let morph = CALayer()
        morph.masksToBounds = true
        morph.backgroundColor = NSColor.windowBackgroundColor.cgColor
        morph.cornerCurve = .continuous
        morph.cornerRadius = opening ? info.cornerRadius : 0
        morph.maskedCorners = info.corners
        morph.frame = fromOuter

        let inner = CALayer()
        inner.contents = cgImage
        inner.contentsGravity = .resize
        inner.frame = fromInner
        morph.addSublayer(inner)
        rootLayer.addSublayer(morph)
        // a playing video goes on playing in the morph (the same player); the still stays under
        // it only until its first frame is drawn
        let live = viewer.transitionVideoLayer(opening: opening)
        if let live {
            live.frame = CGRect(origin: .zero, size: fromInner.size)
            inner.addSublayer(live)
        }

        viewer.alphaValue = 0

        let motion = opening ? SettleSpring.opening : .closing
        func spring(_ keyPath: String, from: Any, to: Any) -> CASpringAnimation {
            let a = CASpringAnimation(keyPath: keyPath)
            a.mass = 1
            a.stiffness = motion.stiffness
            a.damping = motion.damping
            a.initialVelocity = 0
            a.duration = motion.duration
            a.fromValue = from
            a.toValue = to
            a.fillMode = .both
            return a
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self, weak overlay, weak viewer] in
            if opening {
                // the media is where the morph ended; the controls and caption fade in rather
                // than appearing all at once
                viewer?.prepareChromeFadeIn()
                viewer?.alphaValue = 1
                viewer?.fadeInChrome()
                overlay?.removeFromSuperview()
                if self?.gridTransitionOverlay === overlay { self?.gridTransitionOverlay = nil }
                self?.gridSetHiddenMediaId?(nil)
                completion()
            } else {
                // Draw the tile back into the Metal grid synchronously before dropping the morph
                // overlay on the next tick so no frame ever shows neither.
                self?.gridSetHiddenMediaId?(nil)
                DispatchQueue.main.async {
                    overlay?.removeFromSuperview()
                    if self?.gridTransitionOverlay === overlay { self?.gridTransitionOverlay = nil }
                }
                completion()
            }
        }

        let fromOuterBounds = CGRect(origin: .zero, size: fromOuter.size)
        let toOuterBounds = CGRect(origin: .zero, size: toOuter.size)
        let fromOuterPos = CGPoint(x: fromOuter.midX, y: fromOuter.midY)
        let toOuterPos = CGPoint(x: toOuter.midX, y: toOuter.midY)
        let fromInnerBounds = CGRect(origin: .zero, size: fromInner.size)
        let toInnerBounds = CGRect(origin: .zero, size: toInner.size)
        let fromInnerPos = CGPoint(x: fromInner.midX, y: fromInner.midY)
        let toInnerPos = CGPoint(x: toInner.midX, y: toInner.midY)

        morph.bounds = toOuterBounds
        morph.position = toOuterPos
        morph.cornerRadius = opening ? 0 : info.cornerRadius
        inner.bounds = toInnerBounds
        inner.position = toInnerPos
        backdrop.opacity = opening ? 1 : 0

        morph.add(spring("bounds", from: fromOuterBounds, to: toOuterBounds), forKey: "bounds")
        morph.add(spring("position", from: fromOuterPos, to: toOuterPos), forKey: "position")
        morph.add(spring("cornerRadius", from: opening ? info.cornerRadius : 0, to: opening ? 0 : info.cornerRadius), forKey: "cornerRadius")
        inner.add(spring("bounds", from: fromInnerBounds, to: toInnerBounds), forKey: "bounds")
        inner.add(spring("position", from: fromInnerPos, to: toInnerPos), forKey: "position")
        if let live {
            let fromLivePos = CGPoint(x: fromInner.width / 2, y: fromInner.height / 2)
            let toLivePos = CGPoint(x: toInner.width / 2, y: toInner.height / 2)
            live.bounds = toInnerBounds
            live.position = toLivePos
            live.add(spring("bounds", from: fromInnerBounds, to: toInnerBounds), forKey: "bounds")
            live.add(spring("position", from: fromLivePos, to: toLivePos), forKey: "position")
        }
        backdrop.add(spring("opacity", from: opening ? 0 : 1, to: opening ? 1 : 0), forKey: "opacity")

        CATransaction.commit()
    }

    private func animateViewer(_ viewer: MacPhotoView, source: NSRect?, opening: Bool, completion: @escaping () -> Void = {}) {
        let media = viewer.mediaFrame
        guard let source, !source.isEmpty, !media.isEmpty, let layer = viewer.layer,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            if opening { viewer.alphaValue = 0 }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.16
                viewer.animator().alphaValue = opening ? 1 : 0
            }, completionHandler: completion)
            return
        }
        let target = viewer.convert(source, from: nil)
        let scale = max(target.width / media.width, target.height / media.height)
        let bounds = viewer.bounds
        let crop = CGRect(x: media.midX - target.width / (2 * scale), y: media.midY - target.height / (2 * scale),
                          width: target.width / scale, height: target.height / scale)
        let anchor = CGPoint(x: bounds.minX + bounds.width * layer.anchorPoint.x,
                             y: bounds.minY + bounds.height * layer.anchorPoint.y)
        let zoom = CATransform3DScale(CATransform3DMakeTranslation(
            target.midX - anchor.x - (media.midX - anchor.x) * scale,
            target.midY - anchor.y - (media.midY - anchor.y) * scale, 0), scale, scale, 1)
        let transform = CABasicAnimation(keyPath: "transform")
        transform.fromValue = opening ? zoom : (layer.presentation()?.transform ?? CATransform3DIdentity)
        transform.toValue = opening ? CATransform3DIdentity : zoom
        let fullPath = CGPath(rect: bounds, transform: nil)
        let cropPath = CGPath(rect: crop, transform: nil)
        let clip = CABasicAnimation(keyPath: "path")
        clip.fromValue = opening ? cropPath : (layer.mask?.presentation() as? CAShapeLayer)?.path ?? fullPath
        clip.toValue = opening ? fullPath : cropPath
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = opening ? [0, 1, 1] : [1, 1, 0]
        fade.keyTimes = opening ? [0, 0.45, 1] : [0, 0.55, 1]
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = opening ? fullPath : cropPath
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock {
            if layer.mask === mask { layer.mask = nil }
            completion()
        }
        layer.mask = mask
        if !opening { layer.opacity = 0 }
        for animation in [transform, clip, fade] {
            animation.duration = 0.32
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        }
        layer.add(transform, forKey: "viewerZoom")
        layer.add(fade, forKey: "viewerFade")
        mask.add(clip, forKey: "viewerClip")
        CATransaction.commit()
    }

    var isShowingViewer: Bool { viewer != nil }

    /// The media viewer opened (true) or closed (false); the window updates its detail-pane
    /// toolbar chrome and suppresses floating overlays while keeping the sidebar visible.
    var onViewer: ((Bool) -> Void)?

    private func setImmersive(_ on: Bool) {
        onViewer?(on)
    }

    #if DEBUG
    var debugSections: Int { collection.numberOfSections }

    /// TL_FEED_INSERT_TEST=<report> with TL_FEED_FIRST and TL_FEED_THEN (folders of pictures): the
    /// newest come in while the page is at the top, and again while it is scrolled down, as a sync
    /// brings them. Says where the page is after each, and whether its real top can be reached.
    func debugInsertTest(first: String, then: String) async -> String {
        var log: [String] = []
        func wait() async { try? await Task.sleep(for: .seconds(2.5)) }
        func bring(_ dir: String, _ names: ArraySlice<String>) async {
            let part = FileManager.default.temporaryDirectory.appendingPathComponent("feed-insert-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
            for n in names { try? FileManager.default.copyItem(atPath: dir + "/" + n, toPath: part.appendingPathComponent(n).path) }
            _ = try? await Task.detached { try Core.importLooseDir(part, consume: false) }.value
            try? FileManager.default.removeItem(at: part)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            await wait()
        }
        func say(_ what: String) {
            let c = scroll.contentView, firstCard = collection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame ?? .zero
            let shown = collection.indexPathsForVisibleItems().map(\.item).min() ?? -1
            log.append("\(what): cards \(entries.count) sections \(collection.numberOfSections) y \(c.bounds.origin.y) inset \(scroll.contentInsets.top)/\(c.contentInsets.top) doc \(c.documentRect) frame \(collection.frame) content \(collection.collectionViewLayout?.collectionViewContentSize ?? .zero) first \(firstCard) firstShown \(shown) knob \(scroll.verticalScroller?.doubleValue ?? -1) scroller \(scroll.verticalScroller?.frame ?? .zero) knobRect \(scroll.verticalScroller.map { $0.rect(for: .knob) } ?? .zero) page \(scroll.bounds.height)")
        }
        /// As far up as the page lets itself be scrolled.
        func up() {
            let c = scroll.contentView
            c.scroll(to: c.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: -100_000), size: c.bounds.size)).origin)
            scroll.reflectScrolledClipView(c)
        }
        setByAdded(true)
        let a = (try? FileManager.default.contentsOfDirectory(atPath: first).sorted()) ?? [], b = (try? FileManager.default.contentsOfDirectory(atPath: then).sorted()) ?? []
        await bring(first, a[...])
        say("start"); up(); say("start, up")
        await bring(then, b.prefix(10))
        say("inserted at the top"); up(); say("then up")
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 900)); scroll.reflectScrolledClipView(scroll.contentView)
        await wait()
        let key = collection.indexPathsForVisibleItems().min().map { entryKey(entries[$0.item]) }
        func place() -> String { key.flatMap { k in entries.firstIndex { entryKey($0) == k } }.flatMap { collection.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))?.frame.minY }.map { "\($0 - scroll.contentView.bounds.minY)" } ?? "?" }
        say("scrolled down, card at \(place())")
        await bring(then, b.dropFirst(10).prefix(10))
        say("inserted below, card at \(place())"); up(); say("then up")
        // read to the end and round again (the feed loops), then back up
        for _ in 0..<3 { scroll.contentView.scroll(to: NSPoint(x: 0, y: collection.frame.height - scroll.contentView.bounds.height)); scroll.reflectScrolledClipView(scroll.contentView); await wait() }
        up(); await wait(); say("looped, up")
        await bring(then, b.dropFirst(20).prefix(3))
        say("inserted while looped"); up(); say("then up")
        // brought in while another page shows
        let parent = view.superview, frame = view.frame
        view.removeFromSuperview()
        await bring(then, b.dropFirst(23))
        if let parent { parent.addSubview(view); view.frame = frame }
        await wait(); say("inserted while away"); up(); say("then up")
        return log.joined(separator: "\n")
    }

    /// Sends synthetic trackpad gestures (with phases) to the first multi-page card.

    func debugSwipeTest() -> String {
        guard let card = collection.visibleItems().compactMap({ $0 as? FeedCard }).first(where: { $0.items.count > 1 }) else { return "no multi-page card visible" }
        func gesture(dx: Int32, dy: Int32, momentum: Bool = false) {
            for (i, phase) in [1, 2, 2, 2, 4].enumerated() {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: i == 4 ? 0 : dy, wheel2: i == 4 ? 0 : dx, wheel3: 0) else { continue }
                cg.setIntegerValueField(CGEventField(rawValue: 88)!, value: 1)            // continuous (trackpad)
                cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: momentum ? 0 : Int64(phase))   // scroll phase
                cg.setIntegerValueField(CGEventField(rawValue: 123)!, value: momentum ? Int64(phase) : 0)  // momentum phase
                if let e = NSEvent(cgEvent: cg) { card.mediaView.scrollWheel(with: e) }
            }
        }
        var log: [String] = []
        let y0 = scroll.contentView.bounds.origin.y
        log.append("start page=\(card.page) of \(card.items.count)")
        gesture(dx: -30, dy: 0); log.append("after swipe one way page=\(card.page)")
        gesture(dx: 30, dy: 0); log.append("after swipe back page=\(card.page)")
        gesture(dx: -30, dy: 0, momentum: true); log.append("after momentum-only page=\(card.page)")
        let p = card.page
        gesture(dx: 0, dy: -30); gesture(dx: 0, dy: 30); log.append("after vertical gesture page=\(card.page) unchanged=\(card.page == p) feedScrolled=\(scroll.contentView.bounds.origin.y != y0)")
        // control: the same synthetic vertical gesture straight to the scroll view
        let y1 = scroll.contentView.bounds.origin.y
        for (i, phase) in [1, 2, 2, 2, 4].enumerated() {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: i == 4 ? 0 : -30, wheel2: 0, wheel3: 0) else { continue }
            cg.setIntegerValueField(CGEventField(rawValue: 88)!, value: 1); cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: Int64(phase))
            if let e = NSEvent(cgEvent: cg) { scroll.scrollWheel(with: e) }
        }
        log.append("control: scroll view itself scrolled=\(scroll.contentView.bounds.origin.y != y1)")
        // realistic gestures: (dx, dy) per event, phases began, changed…, ended
        func path(_ steps: [(Int32, Int32)], began: Bool = true) {
            for (i, st) in steps.enumerated() {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: st.1, wheel2: st.0, wheel3: 0) else { continue }
                cg.setIntegerValueField(CGEventField(rawValue: 88)!, value: 1)
                let phase: Int64 = i == steps.count - 1 ? 4 : (i == 0 && began ? 1 : 2)
                cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: phase)
                if let e = NSEvent(cgEvent: cg) { card.mediaView.scrollWheel(with: e) }
            }
        }
        var p0 = card.page
        SwipeMediaView.forwarded = 0
        path([(3, -2), (4, -12), (2, -15), (3, -18), (0, 0)])          // vertical with sideways jitter at the start
        log.append("diagonal-ish vertical: page unchanged=\(card.page == p0) eventsToFeed=\(SwipeMediaView.forwarded)/5")
        p0 = card.page; SwipeMediaView.forwarded = 0
        path([(-1, 0), (-8, -2), (-14, -3), (-20, -2), (-10, 0), (0, 0)])   // sideways with a little vertical drift
        log.append("sideways with drift: paged=\(card.page != p0) eventsToFeed=\(SwipeMediaView.forwarded)/6")
        p0 = card.page; SwipeMediaView.forwarded = 0
        path([(-30, -4), (-30, -4), (0, 0)], began: false)               // a gesture that began elsewhere
        log.append("began elsewhere: page unchanged=\(card.page == p0) eventsToFeed=\(SwipeMediaView.forwarded)/3")
        p0 = card.page; SwipeMediaView.forwarded = 0
        path([(-6, -6), (-6, -6), (0, 0)])                                  // 45°: scrolling wins
        log.append("diagonal 45°: page unchanged=\(card.page == p0) eventsToFeed=\(SwipeMediaView.forwarded)/3")
        p0 = card.page; SwipeMediaView.forwarded = 0
        path([(1, 0), (0, 0)])                                              // a tap-sized twitch: nothing lost
        log.append("tiny: page unchanged=\(card.page == p0) eventsToFeed=\(SwipeMediaView.forwarded)/2")
        return log.joined(separator: "\n")
    }

    func debugOpenFirstPhoto() { if let it = allItems.first(where: { $0.kind == .photo }) ?? allItems.first { open(it) } }
    /// Opens the first photo of a post with several media; returns the viewer.
    /// Opens the tag adder as the long-press menu's "为整个帖子添加标签…" does; returns its window.
    func debugShowTagPicker() -> NSWindow? {
        guard let card = collection.visibleItems().compactMap({ $0 as? FeedCard }).first(where: { $0.items.count > 1 }) ?? collection.visibleItems().compactMap({ $0 as? FeedCard }).first else { return nil }
        showTagPicker(card, anchor: card.view, rect: card.view.bounds, wholePost: true)
        return tagPopover?.contentViewController?.view.window
    }

    func debugOpenGroupPhoto() -> MacPhotoView? {
        let posts = Dictionary(grouping: allItems, by: \.postId).filter { $0.value.count > 1 }
        guard let it = posts.values.first?.sorted(by: { $0.ordinal < $1.ordinal }).first(where: { $0.kind == .photo }) else { return nil }
        open(it)
        return viewer
    }
    func debugCloseViewer() { closeViewer() }
    func debugOpen(_ item: FeedItem) {
        let card = collection.visibleItems().compactMap { $0 as? FeedCard }.first { $0.current?.mediaId == item.mediaId }
        open(item, from: card)
    }
    var debugItems: [FeedItem] { entries.flatMap { $0 } }
    /// Scrolls so that `share` of a media's height is on screen, at the top of the page or its bottom.
    func debugPut(_ item: FeedItem, share: CGFloat, atTop: Bool) {
        guard let i = entries.firstIndex(where: { $0.contains { $0.mediaId == item.mediaId } }), let f = masonry.layoutAttributesForItem(at: IndexPath(item: i, section: 0))?.frame else { return }
        let h = masonry.mediaHeight?(i, f.width) ?? f.height
        scroll(to: atTop ? f.minY + h * (1 - share) - scroll.contentInsets.top : f.minY + h * share - scroll.contentView.bounds.height)
        collection.layoutSubtreeIfNeeded()
    }
    var debugScroll: NSScrollView { scroll }
    var debugY: CGFloat { scroll.contentView.bounds.minY }
    /// What is in the air on the way back from Esc.
    var debugMorph: CGRect? { gridTransitionOverlay?.layer?.sublayers?.last?.presentation()?.frame }
    /// Where a media is on screen now, on its card.
    func debugPlace(of item: FeedItem) -> NSRect? { cardTransition(item, scrolling: false)?.frameInWindow }
    var debugTagPopoverWindow: NSWindow? { tagPopover?.contentViewController?.view.window }
    var debugTagPopoverShown: String { tagPopover.map { "\($0.isShown)" } ?? "no popover" }
    /// Scrolls the feed to a fraction of its height (0 = top, 1 = bottom).
    func debugScroll(toFraction f: CGFloat) {
        guard let clip = collection.enclosingScrollView?.contentView else { return }
        let maxY = max(0, collection.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: maxY * f))
        collection.enclosingScrollView?.reflectScrolledClipView(clip)
    }
    /// Gives the first visible card many tags, then sends a sideways and a vertical trackpad
    /// gesture to its tag row: the row must scroll sideways, and the vertical one must scroll the feed.
    /// Step 1 (sideways) and step 2 (vertical, after reading step 1's result): scroll views
    /// apply gestures asynchronously, so each result is read a moment later.
    func debugTagScrollTest(step: Int) -> String {
        guard let card = collection.visibleItems().compactMap({ $0 as? FeedCard }).min(by: { $0.view.frame.minY < $1.view.frame.minY }), let it = card.current else { return "no card" }
        let row = card.tagScroll
        func gesture(dx: Int32, dy: Int32) {
            for (i, phase) in [1, 2, 2, 2, 4].enumerated() {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: i == 4 ? 0 : dy, wheel2: i == 4 ? 0 : dx, wheel3: 0) else { continue }
                cg.setIntegerValueField(CGEventField(rawValue: 88)!, value: 1)
                cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: Int64(phase))
                if let e = NSEvent(cgEvent: cg) { row.scrollWheel(with: e) }
            }
        }
        switch step {
        case 1:
            for i in 1...14 { try? Core.addTag("测试标签\(i)", to: it.mediaId) }
            let ids = Set(card.items.map(\.mediaId))
            card.refresh(((try? Core.feed(FeedRequest())) ?? []).filter { ids.contains($0.mediaId) }.sorted { $0.ordinal < $1.ordinal })
            card.view.layoutSubtreeIfNeeded()
            gesture(dx: -60, dy: 0)   // fingers to the left: reveals the tags on the right
            return "tags=\(row.strip.count) content=\(Int(row.strip.frame.width)) row=\(Int(row.contentView.bounds.width))"
        case 2:
            debugMark = (scroll.contentView.bounds.origin.y, row.contentView.bounds.origin.x)
            gesture(dx: 0, dy: -60)
            return "after sideways gesture x=\(Int(row.contentView.bounds.origin.x))"
        default:
            return "after vertical gesture rowX unchanged=\(row.contentView.bounds.origin.x == debugMark.1) feedScrolled=\(scroll.contentView.bounds.origin.y != debugMark.0)"
        }
    }
    private var debugMark: (CGFloat, CGFloat) = (0, 0)
    var debugInlineSwaps = 0
    var debugConfigureTime = 0.0
    var debugConfigures = 0
    /// Visible cards that show a post but no picture.
    func debugBlankCards() -> Int {
        let visible = scroll.contentView.documentVisibleRect
        return collection.visibleItems().compactMap { $0 as? FeedCard }
            .filter { $0.view.frame.intersects(visible) && !$0.items.isEmpty && !$0.debugHasImage }.count
    }
    /// Turns every visible card with several pages one page on (from the last back to the first).
    func debugTurnPages() -> Int {
        let cards = collection.visibleItems().compactMap { $0 as? FeedCard }.filter { $0.items.count > 1 }
        for c in cards { c.show(page: (c.page + 1) % c.items.count) }
        return cards.count
    }
    #endif

    // MARK: Folders

    /// Where the media viewer goes: over the pages and under the sidebar.
    var viewerHost: (() -> NSView)?
    /// The viewer closed on this media, back into the grid it was opened from.
    var onViewerReturned: ((FeedItem) -> Void)?
    /// What gets the keyboard when the viewer closes (the grid it was opened from).
    var responderAfterViewer: (() -> NSResponder?)?
    /// A collection covers 浏览 (the sidebar chose something else): no inline video.
    private(set) var covered = false
    func setCovered(_ on: Bool) {
        covered = on
        // hidden, not only covered: its tooltips and tracking areas must not act under the page
        view.isHidden = on
        if on { detachInline() } else { updateInline() }
    }

    /// Shows a collection's media in 浏览 (its 在浏览中查看): what it shows, searched for.
    func showFromFolders(_ f: FeedFilter, title: String) { search(f, replacing: true) }

    /// Searches one folder (nil: the folder capsule goes, the rest of the search stays).
    var currentKeys: () -> [String] = { [] }

    func showMessage(_ text: String) { toast.show(text) }

    var tagPopover: NSPopover?
}
