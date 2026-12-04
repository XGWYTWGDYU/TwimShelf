import UIKit

/// Common interface for the root navigation containers managed by `AdaptiveRootViewController`.
@MainActor
protocol RootNavigationHost: UIViewController {
    var isShowingSearch: Bool { get }
    func select(_ p: LibraryPlace)
    func openDownloads(links: String)
    func attachSearch(to home: HomeViewController)
    func showSearchTab()
    func showSearch(keys: [String])
}

/// The app's root. Which layout shows is decided by the window, never by the device model: an
/// iPhone, a foldable iPhone folded or open, an iPad in Split View, Slide Over or a Stage Manager
/// window are all just windows of some size, and the size can change at any moment.
///  * Compact (narrow, or short): the system's tab bar with 浏览, 文件夹, 设置 and the search tab.
///  * Regular in both directions (a full iPad, a wide window, an open foldable): the Mac's
///    layout — the places of the library in a sidebar, which the user can fold into the floating
///    tab bar at the top and back (iPadOS's sidebar-adaptable tab bar), the content beside it;
///    the search tab at the top of the sidebar.
/// 浏览 and the search tab's page are one object each that moves between the two, so the search,
/// the chosen order and the scroll positions survive every change.
final class AdaptiveRootViewController: UIViewController {
    let home = HomeViewController()
    let searchFeed = FeedViewController(role: .search)
    private var child: UIViewController?
    private var layoutKey: (wide: Bool, vertical: Bool)?
    /// Layouts are kept once made: switching back shows the same one (its place, its stacks).
    private var tablet: TabletRootController?
    private var vertical: VerticalRailRootController?
    private var bar: TabletRootController?
    private var current: RootNavigationHost? {
        guard let key = layoutKey else { return nil }
        if key.vertical { return vertical }
        return key.wide ? tablet : bar
    }
    private var drops: DropImport?
    private var observers: [NSObjectProtocol] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        drops = DropImport(host: self)
        #if DEBUG
        // the page as it looks for what is dropped, in a test without anything to drag from
        if let dir = ProcessInfo.processInfo.environment["TL_TEST_DROP"] {
            let urls = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.drops?.offer(urls.compactMap { url in
                    let p = NSItemProvider(contentsOf: url)
                    p?.suggestedName = url.lastPathComponent
                    return p
                })
            }
        }
        #endif
        update()
        // swapped once the new traits have reached every controller (a tab bar controller added while
        // they are still on their way would see the old width and fold its sidebar the wrong way)
        registerForTraitChanges([UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]) { (self: Self, _) in
            DispatchQueue.main.async { self.update() }
        }
        observers.append(NotificationCenter.default.addObserver(forName: LibraryPrefs.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        })
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// The wide layout needs room both ways: an iPhone turned sideways is wide but short.
    private var wantsWide: Bool { traitCollection.horizontalSizeClass == .regular && traitCollection.verticalSizeClass == .regular }

    /// Bottom-right vertical navigation rail applies only to wide iPad windows (leaving iPhone,
    /// iPhone Duo, and narrow iPad windows on the native bottom tab bar).
    private var wantsVerticalRail: Bool {
        wantsWide && UIDevice.current.userInterfaceIdiom == .pad && LibraryPrefs.iPadVerticalNav
    }

    private func update() {
        let w = wantsWide
        let v = wantsVerticalRail
        if let prev = layoutKey, prev.wide == w, prev.vertical == v { return }
        let switchedStyleInPlace = layoutKey?.wide == w && layoutKey?.vertical != v
        let previous = current
        layoutKey = (w, v)
        // whatever was presented over the old layout belongs to it
        let presented = presentedViewController
        let next: RootNavigationHost
        if v {
            let vc = vertical ?? VerticalRailRootController(home: home, searchFeed: searchFeed)
            vertical = vc
            next = vc
        } else if w {
            let vc = tablet ?? TabletRootController(home: home, searchFeed: searchFeed, barOnly: false)
            tablet = vc
            next = vc
        } else {
            let vc = bar ?? TabletRootController(home: home, searchFeed: searchFeed, barOnly: true)
            bar = vc
            next = vc
        }
        for page in home.pages {
            page.onShowBrowse = { [weak next] in next?.select(.browse) }
            page.onOpenDownloads = { [weak next] links in next?.openDownloads(links: links) }
        }
        // the search tab stays the search tab in the other layout
        let wasSearching = previous?.isShowingSearch == true
        next.attachSearch(to: home)
        if wasSearching {
            next.showSearchTab()
        } else if switchedStyleInPlace {
            next.select(.settings)
        }
        child?.willMove(toParent: nil)
        child?.view.removeFromSuperview()
        child?.removeFromParent()
        addChild(next)
        next.view.frame = view.bounds
        next.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(next.view)
        next.didMove(toParent: self)
        child = next
        if presented != nil { setNeedsStatusBarAppearanceUpdate() }
    }

    override var childForStatusBarHidden: UIViewController? { child }
    override var childForHomeIndicatorAutoHidden: UIViewController? { child }

    #if DEBUG
    /// TL_SIZE_TOUR: the sidebar shown, then the window made narrow and wide again (as Split View
    /// or a foldable would), so both layouts and the switch between them can be pictured.
    /// TL_WINDOW_TOUR: the window at each size in turn, 8 s each (`W×H` to TL_WINDOW_TOUR, a file:
    /// the size in force, to picture from outside). Where the system does not let a window be
    /// sized, the window is simply made that small, with the size class that width would have.
    func debugWindowTour(_ scene: UIWindowScene, sizes: [CGSize], log: String) {
        func step(_ i: Int) {
            guard i < sizes.count else { return }
            let size = sizes[i]
            scene.sizeRestrictions?.minimumSize = size
            scene.sizeRestrictions?.maximumSize = size
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let real = abs(scene.coordinateSpace.bounds.width - size.width) < 2
                if !real, let w = self.view.window {
                    w.frame = CGRect(origin: .zero, size: size)
                    self.traitOverrides.horizontalSizeClass = size.width < 680 ? .compact : .regular
                }
                let line = "\(i) \(Int(size.width))x\(Int(size.height)) real=\(real) wide=\(self.layoutKey?.wide == true) view=\(Int(self.view.bounds.width))x\(Int(self.view.bounds.height))\n"
                try? line.write(toFile: log, atomically: true, encoding: .utf8)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { step(i + 1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { step(0) }
    }

    func debugSizeTour(_ scene: UIWindowScene) {
        // a search on the search tab first: it should stay there, narrow and wide
        if ProcessInfo.processInfo.environment["TL_SIZE_TOUR"] == "search" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.tablet?.showSearch(keys: [TokenQuery.termKey("seed")]) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.tablet?.sidebar.isHidden = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { self.traitOverrides.horizontalSizeClass = .compact }
        DispatchQueue.main.asyncAfter(deadline: .now() + 18) { self.traitOverrides.horizontalSizeClass = .regular }
    }
    #endif

    /// Goes to 浏览 (a grid's "在浏览中查看"), in either layout.
    func showBrowse() { current?.select(.browse) }
}

/// Holds the search tab's page in a layout; adopting it takes it out of the previous one.
final class FeedHost: UIViewController {
    let feed: FeedViewController
    init(feed: FeedViewController) { self.feed = feed; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        adopt()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        adopt()
        navigationController?.setNavigationBarHidden(true, animated: false)
    }

    func adopt() {
        guard feed.parent !== self else { return }
        if feed.parent != nil {
            feed.willMove(toParent: nil)
            feed.view.removeFromSuperview()
            feed.removeFromParent()
        }
        addChild(feed)
        feed.view.frame = view.bounds
        feed.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(feed.view)
        feed.didMove(toParent: self)
    }

    override var prefersStatusBarHidden: Bool { feed.prefersStatusBarHidden }
}

/// Both layouts. The wide one: every place of the library (`LibraryPlace`, as in the Mac's
/// sidebar) as a tab. iPadOS shows them in a sidebar the user can turn into the floating tab bar
/// at the top (浏览, 整理, 文件夹 and 设置 are there; the media kinds and the special collections
/// stay in the sidebar). The folders are listed one by one and follow the library. The narrow
/// one (`railOnly`): 浏览, 文件夹 and 设置 in the tab bar. Both have the search tab.
final class TabletRootController: UITabBarController, UITabBarControllerDelegate, UITabBarController.Sidebar.Delegate, RootNavigationHost {
    private let home: HomeViewController
    /// The search tab's page (shared by both layouts).
    let searchFeed: FeedViewController
    private var searchTab: UITab?
    private let folderGroup: UITabGroup
    private let otherGroup: UITabGroup
    private weak var settingsController: SettingsViewController?
    private var folderNames: [String] = []
    private var observers: [NSObjectProtocol] = []

    /// The tabs show as a bar or a rail, never with a sidebar: a narrow window, or a phone (a
    /// foldable opened up).
    private let railOnly: Bool
    private var lastBrowseTap: Date?
    private var tabPulses: [ObjectIdentifier: MascotPulse] = [:]
    private var tabIcons: [ObjectIdentifier: UIImage] = [:]
    private var sidebarOverlays: [ObjectIdentifier: SidebarMascotOverlay] = [:]

    private final class SidebarMascotOverlay {
        weak var iconView: UIImageView?
        weak var mascotView: UIImageView?
        var hideWork: DispatchWorkItem?
        func cancel() {
            hideWork?.cancel()
            hideWork = nil
            mascotView?.layer.removeAllAnimations()
            mascotView?.removeFromSuperview()
            iconView?.layer.removeAllAnimations()
            iconView?.alpha = 1
        }
    }

    init(home: HomeViewController, searchFeed: FeedViewController, barOnly: Bool) {
        self.home = home
        self.searchFeed = searchFeed
        railOnly = barOnly || UIDevice.current.userInterfaceIdiom == .phone
        folderGroup = Self.group(L("place.folders"), "folder", "group.folders", children: [])
        otherGroup = Self.group(L("sidebar.other"), "ellipsis.circle", "group.other", children: [])
        super.init(nibName: nil, bundle: nil)
        mode = .tabSidebar
        delegate = self
        sidebar.delegate = self
        sidebar.preferredLayout = .tile
        let browse = tab(.browse) { [home] in UINavigationController(rootViewController: HomeHost(home: home)) }
        browse.preferredPlacement = .fixed
        let media = Self.group(L("sidebar.mediaTypes"), "photo.on.rectangle", "group.media", children: [grid(.photos), grid(.videos)])
        media.preferredPlacement = .sidebarOnly
        folderGroup.children = [overviewTab()]
        folderGroup.defaultChildIdentifier = LibraryPlace.allFolders.id
        otherGroup.children = otherPlaces()
        otherGroup.defaultChildIdentifier = LibraryPlace.loose.id
        otherGroup.preferredPlacement = .sidebarOnly
        let settings = tab(.settings) { [weak self] in
            let m = SettingsViewController()
            m.onLibraryChanged = { [weak self] in self?.home.reload(keepPosition: true) }
            self?.settingsController = m
            return NavContainer(root: m)
        }
        if railOnly {
            // Compact / iPhone bar: icon-only (no text labels), order: browse, search, folders, settings.
            browse.title = ""
            browse.accessibilityLabel = LibraryPlace.browse.title
            settings.title = ""
            settings.accessibilityLabel = LibraryPlace.settings.title
            let compactSearch = UITab(title: "", image: UIImage(systemName: "magnifyingglass"), identifier: "place.search") { [searchFeed] _ in
                NavContainer(root: FeedHost(feed: searchFeed))
            }
            compactSearch.accessibilityLabel = L("common.search")
            searchTab = compactSearch
            let folders = UITab(title: "", image: UIImage(systemName: "folder"), identifier: LibraryPlace.allFolders.id) { [weak self] _ in
                let v = FoldersViewController()
                v.onShowInBrowse = { [weak self] f in self?.showInBrowse(f) }
                v.onRevealPost = { [weak self] it in self?.reveal(it) }
                let c = NavContainer(root: v)
                c.nav.navigationBar.prefersLargeTitles = true
                return c
            }
            folders.accessibilityLabel = L("place.folders")
            tabs = [browse, compactSearch, folders, settings]
        } else {
            // iPad sidebar-adaptable tab bar: untouched.
            let search = UISearchTab { [searchFeed] _ in NavContainer(root: FeedHost(feed: searchFeed)) }
            if #available(iOS 26.0, *) { search.automaticallyActivatesSearch = false }
            searchTab = search
            tabs = [browse, media, folderGroup, otherGroup, settings, search]
        }
        Self.lock(tabs)
        reloadFolders()
        observers.append(NotificationCenter.default.addObserver(forName: Mascot.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreTabIcons() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: LibraryPrefs.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateOtherPlaces() }
        })
        observers += [Notification.Name.libraryChanged, ActivityCenter.statsChanged].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.reloadFolders() } }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private var changingSidebar = false
    private var changingSize = false
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutInsets()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        changingSize = true
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self else { return }
            self.layoutInsets(targetSize: size)
            self.view.layoutIfNeeded()
        }) { [weak self] _ in
            guard let self else { return }
            self.changingSize = false
            // If rotation ended in portrait while a landscape sidebar animation was in flight,
            // clear the sidebar transition guard so portrait chrome lays out immediately.
            if self.view.bounds.width <= self.view.bounds.height && self.changingSidebar {
                self.changingSidebar = false
                self.home.pages.forEach { $0.setSidebarTransitioning(false) }
            }
            UIView.performWithoutAnimation {
                self.layoutInsets()
                self.view.layoutIfNeeded()
            }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        layoutInsets()
        #if DEBUG
        if let state = ProcessInfo.processInfo.environment["TL_SEARCH_LAYOUT_STATE"] {
            let orientation: UIInterfaceOrientationMask = state.hasPrefix("portrait") ? .portrait : .landscapeLeft
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: orientation))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.sidebar.isHidden = !state.hasSuffix("sidebar")
                if state.hasSuffix("focus") { self.showSearchTab(); self.searchFeed.debugFocusSearch() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    print("LAYOUT_READY", state, self.view.bounds.size, self.sidebar.isHidden)
                }
            }
        }
        #endif
    }

    /// In landscape the sidebar floats over the pages (iPadOS 26): 浏览 and the search tab's page
    /// keep their cards out from under it. (In portrait it is a passing overlay: nothing moves.)
    private func layoutInsets(targetSize: CGSize? = nil) {
        guard !changingSidebar, (targetSize != nil || !changingSize), view.window != nil else { return }
        let size = targetSize ?? view.bounds.size
        let isLandscape = size.width > size.height && !railOnly
        for page in [searchFeed] + home.pages where page.isViewLoaded && page.view.window != nil {
            let inset = isLandscape ? coveredLeftInset(of: page) : 0
            if abs(page.additionalSafeAreaInsets.left - inset) > 0.5 { page.additionalSafeAreaInsets.left = inset }
        }
    }

    /// How much of a page the sidebar covers beyond its own safe area (iPadOS 26 lays the
    /// pages out under the floating sidebar).
    private func coveredLeftInset(of page: UIViewController) -> CGFloat {
        let inheritedLeft = max(0, page.view.safeAreaInsets.left - page.additionalSafeAreaInsets.left)
        let coveredLeft = sidebarFrame.map { view.convert($0, to: page.view).maxX } ?? 0
        return max(0, coveredLeft - inheritedLeft)
    }

    private var sidebarFrame: CGRect? {
        guard !sidebar.isHidden else { return nil }
        let page = selectedViewController?.viewIfLoaded
        func panel(in node: UIView) -> CGRect? {
            guard !node.isHidden, node.alpha > 0.01 else { return nil }
            if let page, page === node || page.isDescendant(of: node) { return nil }
            let rect = node.convert(node.bounds, to: view)
            if node is UIVisualEffectView, rect.minX < 1, rect.width >= 200,
               rect.width < view.bounds.width * 0.6, rect.height > view.bounds.height * 0.7 { return rect }
            for child in node.subviews {
                if let frame = panel(in: child) { return frame }
            }
            return nil
        }
        for child in view.subviews {
            if let frame = panel(in: child) { return frame }
        }
        return nil
    }

    func tabBarController(_ tabBarController: UITabBarController,
                          sidebarVisibilityWillChange sidebar: UITabBarController.Sidebar,
                          animator: any UITabBarController.Sidebar.Animating) {
        if sidebar.isHidden {
            sidebarOverlays.values.forEach { $0.cancel() }
            sidebarOverlays.removeAll()
        }
        // In portrait on iPad the sidebar is a temporary overlay; buttons and card layout stay unchanged.
        guard !railOnly, view.bounds.width > view.bounds.height else { return }
        changingSidebar = true
        let pages = home.pages.filter(\.isViewLoaded) + (searchFeed.isViewLoaded ? [searchFeed] : [])
        home.pages.forEach { $0.setSidebarTransitioning(true) }
        if sidebar.isHidden {
            // Prepare the full-width layout and shift contentOffset + visible cells in lockstep
            // BEFORE the animation starts so scrolled-down feeds never drift vertically or dequeue
            // intermediate cards across thousands of points during the sidebar collapse.
            pages.forEach { $0.prepareSidebarTransition(leftInset: 0) }
            animator.addAnimations { pages.forEach { $0.animateSidebarTransition() } }
        }
        animator.addCompletion { [weak self] in
            guard let self else { return }
            self.changingSidebar = false
            UIView.performWithoutAnimation {
                self.layoutInsets()
                self.view.layoutIfNeeded()
                self.home.pages.forEach { $0.setSidebarTransitioning(false) }
                for page in pages where page.view.window != nil { page.relayoutPreservingAnchor() }
            }
        }
    }

    /// Nothing in the sidebar or the tab bar can be hidden, added or moved: every tab keeps a
    /// fixed place (the tab bar ones fixed, the rest sidebar only), which leaves the sidebar no
    /// 编辑 button. Children would otherwise be optional tabs the user could add to the bar.
    private static func lock(_ tabs: [UITab]) {
        for t in tabs {
            t.allowsHiding = false
            if t is UISearchTab { continue }    // pinned at the end, where the system puts it
            if t.preferredPlacement != .sidebarOnly { t.preferredPlacement = .fixed }
            if let g = t as? UITabGroup {
                g.allowsReordering = false
                for c in g.children { c.allowsHiding = false; c.preferredPlacement = .sidebarOnly }
            }
        }
    }

    private func restoreTabIcons() {
        func visit(_ t: UITab) {
            if let icon = tabIcons[ObjectIdentifier(t)] { t.image = icon }
            if let g = t as? UITabGroup { g.children.forEach(visit) }
        }
        tabs.forEach(visit)
        tabPulses.values.forEach { $0.cancel() }
        tabPulses.removeAll()
        tabIcons.removeAll()
        sidebarOverlays.values.forEach { $0.cancel() }
        sidebarOverlays.removeAll()
    }

    private func icon(_ p: LibraryPlace) -> UIImage? {
        return UIImage(systemName: p == .allFolders && railOnly ? "folder" : p.symbol)
    }

    /// Finds the icon `UIImageView` of `tab`'s visible cell in the iPad sidebar so we can animate
    /// Clawd directly on screen without mutating `tab.image` (which causes `UITabBarController.Sidebar`
    /// to drop bitmap frames and mis-size rasterized SF Symbols).
    private func sidebarIconView(for tab: UITab) -> UIImageView? {
        guard !railOnly, !sidebar.isHidden else { return nil }
        let page = selectedViewController?.viewIfLoaded
        func collectCollectionViews(in node: UIView, into out: inout [UICollectionView]) {
            guard !node.isHidden, node.alpha > 0.01 else { return }
            if let page, page === node || page.isDescendant(of: node) { return }
            if let cv = node as? UICollectionView {
                out.append(cv)
                return
            }
            for child in node.subviews { collectCollectionViews(in: child, into: &out) }
        }
        func labels(in v: UIView) -> [UILabel] {
            var out: [UILabel] = []
            if let l = v as? UILabel { out.append(l) }
            for s in v.subviews { out += labels(in: s) }
            return out
        }
        func imageViews(in v: UIView) -> [UIImageView] {
            var out: [UIImageView] = []
            if let iv = v as? UIImageView, !iv.isHidden, iv.image != nil { out.append(iv) }
            for s in v.subviews { out += imageViews(in: s) }
            return out
        }
        var lists: [UICollectionView] = []
        for child in view.subviews { collectCollectionViews(in: child, into: &lists) }
        var candidates: [UICollectionViewCell] = []
        for cv in lists {
            for cell in cv.visibleCells where !cell.isHidden && cell.alpha > 0.01 {
                if labels(in: cell.contentView).contains(where: { $0.text == tab.title }) {
                    candidates.append(cell)
                }
            }
        }
        guard !candidates.isEmpty else { return nil }
        let cell = (tab === selectedTab ? candidates.first(where: \.isSelected) : nil) ?? candidates.first!
        let ivs = imageViews(in: cell.contentView).filter { $0.bounds.width >= 10 && $0.bounds.height >= 10 }
        // Pick the leading icon image view (smallest minX in cell coordinates), not a trailing chevron.
        return ivs.min { a, b in
            a.convert(a.bounds, to: cell).minX < b.convert(b.bounds, to: cell).minX
        }
    }

    private func pulse(_ tab: UITab) {
        guard Mascot.isOn else { return }
        let places: [LibraryPlace] = [.browse, .photos, .videos, .allFolders, .settings]
        let name = tab.identifier.hasPrefix("folder:") || tab === folderGroup
            ? "folder" : places.first { $0.id == tab.identifier }.flatMap { Mascot.name(for: $0) }
        guard let name else { return }
        let key = ObjectIdentifier(tab)
        // Cancel any previous overlay before searching so we always find the cell's own icon view.
        sidebarOverlays.removeValue(forKey: key)?.cancel()

        // iPad sidebar: animate a real UIImageView overlay right over the cell's icon.
        if let iconView = sidebarIconView(for: tab), let host = iconView.superview {
            tabPulses[key]?.cancel()
            tabPulses[key] = nil
            if let normal = tabIcons.removeValue(forKey: key) { tab.image = normal }

            let side = max(24, max(iconView.bounds.width, iconView.bounds.height))
            let mascotView = UIImageView(image: Mascot.icon(name, side: side))
            mascotView.contentMode = .scaleAspectFit
            mascotView.isUserInteractionEnabled = false
            let center = iconView.center
            mascotView.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            mascotView.center = center
            mascotView.alpha = 0
            mascotView.transform = CGAffineTransform(scaleX: 0.35, y: 0.35)
            host.addSubview(mascotView)

            let overlay = SidebarMascotOverlay()
            overlay.iconView = iconView
            overlay.mascotView = mascotView
            sidebarOverlays[key] = overlay

            UIView.animate(withDuration: 0.08, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
                iconView.alpha = 0
            }
            UIView.animate(withDuration: 0.30, delay: 0, usingSpringWithDamping: 0.62, initialSpringVelocity: 0.8,
                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                mascotView.alpha = 1
                mascotView.transform = .identity
            }

            let hide = DispatchWorkItem { [weak self, weak overlay] in
                guard let overlay, let mascotView = overlay.mascotView else {
                    overlay?.iconView?.alpha = 1
                    self?.sidebarOverlays[key] = nil
                    return
                }
                UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseIn, .allowUserInteraction, .beginFromCurrentState]) {
                    mascotView.alpha = 0
                    mascotView.transform = CGAffineTransform(scaleX: 0.35, y: 0.35)
                } completion: { _ in
                    mascotView.removeFromSuperview()
                }
                UIView.animate(withDuration: 0.18, delay: 0.06, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
                    overlay.iconView?.alpha = 1
                } completion: { _ in
                    if self?.sidebarOverlays[key] === overlay { self?.sidebarOverlays[key] = nil }
                }
            }
            overlay.hideWork = hide
            DispatchQueue.main.asyncAfter(deadline: .now() + Mascot.pulseDuration, execute: hide)
            return
        }

        // Tab bar / floating bar fallback: frame-based pulse on tab.image.
        guard let normal = tabIcons[key] ?? tab.image else { return }
        tabPulses[key]?.cancel()
        tabIcons[key] = normal
        tabPulses[key] = MascotPulse(name, side: 28, normal: normal, show: { [weak tab] in tab?.image = $0 }, finished: { [weak self] in
            self?.tabIcons[key] = nil
            self?.tabPulses[key] = nil
        })
    }

    /// 浏览 tapped twice in a row reshuffles it.
    func tabBarController(_ tabBarController: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
        DispatchQueue.main.async { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.pulse(tab)
        }
        if selectedTab !== tab { UISelectionFeedbackGenerator().selectionChanged() }
        guard tab.identifier == LibraryPlace.browse.id else { lastBrowseTap = nil; return true }
        let now = Date()
        if selectedTab === tab, let last = lastBrowseTap, now.timeIntervalSince(last) < 0.4 {
            lastBrowseTap = nil
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            home.reshuffle()
        } else {
            lastBrowseTap = now
        }
        return true
    }

    func select(_ p: LibraryPlace) {
        if let t = tab(forIdentifier: p.id) { selectedTab = t }
    }

    func openDownloads(links: String) {
        select(.settings)
        DispatchQueue.main.async { [weak self] in
            guard let s = self?.settingsController else { return }
            s.loadViewIfNeeded()
            s.openDownloads(links: links)
        }
    }

    var isShowingSearch: Bool { searchTab != nil && selectedTab === searchTab }

    /// 浏览 has no search of its own: its pages send their searches (a tag tapped, "在浏览中查看")
    /// to the search tab of this layout.
    func attachSearch(to home: HomeViewController) {
        for feed in home.pages {
            feed.searchHandoff = { [weak self] run in
                guard let self else { return }
                self.showSearchTab()
                self.searchFeed.loadViewIfNeeded()
                run(self.searchFeed)
            }
        }
    }

    /// The search tab with these capsules.
    func showSearch(keys: [String]) {
        showSearchTab()
        searchFeed.setSearch(keys: keys)
    }

    func showSearchTab() {
        guard let searchTab, selectedTab !== searchTab else { return }
        selectedTab = searchTab
    }

    func tabBarController(_ tabBarController: UITabBarController, didSelectTab tab: UITab, previousTab: UITab?) {
        if tab === searchTab { searchFeed.activateSearch() }
    }

    /// A group of places (a sidebar section): the chosen place's page is shown in the group's
    /// navigation stack, on top of the group's own page, a list of its places. The sidebar is the
    /// way between places: they have no 返回 to that list (`grid`, `overviewTab`), only what opens
    /// inside one does. (Handing UIKit the stack itself as that page made it push the stack into
    /// itself when the width changed.)
    private static func group(_ title: String, _ symbol: String, _ id: String, children: [UITab]) -> UITabGroup {
        let nav = UINavigationController()
        nav.navigationBar.prefersLargeTitles = true
        let g = UITabGroup(title: title, image: UIImage(systemName: symbol), identifier: id, children: children) { tab in GroupPlacesViewController(group: tab as? UITabGroup) }
        g.managingNavigationController = nav
        g.defaultChildIdentifier = children.first?.identifier
        return g
    }

    private func tab(_ p: LibraryPlace, _ make: @escaping () -> UIViewController) -> UITab {
        UITab(title: p.title, image: icon(p), identifier: p.id) { _ in make() }
    }

    /// A grid of a place: its "在浏览中查看" and "在浏览中查看帖子" go to 浏览.
    private func grid(_ p: LibraryPlace) -> UITab {
        tab(p) { [weak self] in
            let g = MediaGridViewController(title: p.title, filter: p.filter ?? FeedFilter(), folder: p.folderName, bin: p == .trash)
            g.onShowInBrowse = { [weak self] f in self?.showInBrowse(f) }
            if p != .trash { g.onRevealPost = { [weak self] it in self?.reveal(it) } }
            g.isTopLevel = true
            return g
        }
    }

    /// 损坏或丢失 is there while the maintenance rows of 关于 are out.
    private func otherPlaces() -> [UITab] {
        [grid(.loose), grid(.album), grid(.favorites), grid(.unreviewed), grid(.reviewed)] + (LibraryPrefs.aboutExtras ? [grid(.bad)] : []) + [grid(.trash)]
    }

    private func updateOtherPlaces() {
        guard !railOnly, (otherGroup.children.contains { $0.identifier == LibraryPlace.bad.id }) != LibraryPrefs.aboutExtras else { return }
        let existing = Dictionary(uniqueKeysWithValues: otherGroup.children.map { ($0.identifier, $0) })
        let wanted: [LibraryPlace] = [.loose, .album, .favorites, .unreviewed, .reviewed] + (LibraryPrefs.aboutExtras ? [.bad] : []) + [.trash]
        otherGroup.children = wanted.map { existing[$0.id] ?? grid($0) }
        Self.lock([otherGroup])
    }

    private func overviewTab() -> UITab {
        tab(.allFolders) { [weak self] in
            let v = FoldersViewController()
            // the sidebar lists the media kinds and the other collections itself
            v.foldersOnly = true
            v.navigationItem.hidesBackButton = true
            v.onShowInBrowse = { [weak self] f in self?.showInBrowse(f) }
            v.onRevealPost = { [weak self] it in self?.reveal(it) }
            return v
        }
    }

    /// "在浏览中查看" of a grid: a search on the search tab (浏览 has none of its own).
    private func showInBrowse(_ f: FeedFilter) {
        showSearchTab()
        searchFeed.showInBrowse(f)
    }

    private func reveal(_ item: FeedItem) {
        select(.browse)
        home.reveal(item)
    }

    /// The folders in the sidebar follow the library (new, renamed, deleted ones).
    private func reloadFolders() {
        guard !railOnly else { return }   // the rail has no folder list (the folders page has)
        Task { [weak self] in
            let names = await Task.detached { Core.folders().map(\.name) }.value
            guard let self, names != self.folderNames else { return }
            self.folderNames = names
            let selected = self.selectedTab?.identifier
            let existing = Dictionary(uniqueKeysWithValues: self.folderGroup.children.map { ($0.identifier, $0) })
            self.folderGroup.children = [existing[LibraryPlace.allFolders.id] ?? self.overviewTab()]
                + names.map { name in existing[LibraryPlace.folder(name).id] ?? self.grid(.folder(name)) }
            Self.lock([self.folderGroup])
            // a deleted folder that was open: back to all folders
            if let s = selected, s.hasPrefix("folder:"), self.tab(forIdentifier: s) == nil { self.select(.allFolders) }
        }
    }
}

/// The page of a sidebar group: its places, as the sidebar lists them; choosing one selects
/// it as a tab (the sidebar follows, and the place opens in the group's stack).
final class GroupPlacesViewController: UITableViewController {
    private weak var group: UITabGroup?
    init(group: UITabGroup?) {
        self.group = group
        super.init(style: .insetGrouped)
        title = group?.title
    }
    required init?(coder: NSCoder) { fatalError() }

    private var places: [UITab] { group?.children ?? [] }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .always
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "place")
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        tableView.reloadData()      // the folders change with the library
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { places.count }

    override func tableView(_ tableView: UITableView, cellForRowAt ip: IndexPath) -> UITableViewCell {
        let c = tableView.dequeueReusableCell(withIdentifier: "place", for: ip)
        let t = places[ip.row]
        var cfg = c.defaultContentConfiguration()
        cfg.text = t.title
        cfg.image = t.image
        c.contentConfiguration = cfg
        c.accessoryType = .disclosureIndicator
        c.accessibilityIdentifier = "place-" + t.identifier
        return c
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt ip: IndexPath) {
        tableView.deselectRow(at: ip, animated: true)
        tabBarController?.selectedTab = places[ip.row]
    }
}

/// A tab's own navigation stack, held as a child: the tab bar controller nests a tab's root in
/// its own navigation stack when its sidebar collapses, and a navigation controller may not be
/// pushed onto another one.
final class NavContainer: UIViewController {
    let nav: UINavigationController
    init(root: UIViewController) {
        nav = UINavigationController(rootViewController: root)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(nav)
        nav.view.frame = view.bounds
        nav.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(nav.view)
        nav.didMove(toParent: self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // the stack around this one (if any) shows no bar of its own
        navigationController?.setNavigationBarHidden(true, animated: false)
    }
}

// MARK: - iPad Wide-Screen Bottom-Right Vertical Navigation Rail

private enum VerticalRailTab: Int, CaseIterable, Hashable {
    case browse, search, folders, settings

    var symbol: String {
        switch self {
        case .browse: LibraryPlace.browse.symbol
        case .search: "magnifyingglass"
        case .folders: "folder"
        case .settings: LibraryPlace.settings.symbol
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .browse: LibraryPlace.browse.title
        case .search: L("common.search")
        case .folders: L("place.folders")
        case .settings: LibraryPlace.settings.title
        }
    }
}

/// Wide-screen iPad root using a bottom-right vertical segmented navigation rail with the same
/// four top-level tabs as iPhone (浏览, 搜索, 文件夹, 设置).
final class VerticalRailRootController: UIViewController, RootNavigationHost {
    private let home: HomeViewController
    let searchFeed: FeedViewController
    private var pages: [VerticalRailTab: UIViewController] = [:]
    private var activeTab: VerticalRailTab?
    private var pendingTab: VerticalRailTab = .browse
    private weak var settingsController: SettingsViewController?
    private let contentContainer = UIView()
    private let rail = VerticalNavigationRail()

    init(home: HomeViewController, searchFeed: FeedViewController) {
        self.home = home
        self.searchFeed = searchFeed
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        contentContainer.frame = view.bounds
        contentContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(contentContainer)

        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.onSelect = { [weak self] tab in self?.userSelected(tab) }
        view.addSubview(rail)
        NSLayoutConstraint.activate([
            rail.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -15),
            rail.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
        ])

        showTab(pendingTab, activateSearch: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Clear any left safe-area inset that the classic iPad sidebar may have applied.
        for page in [searchFeed] + home.pages where page.isViewLoaded {
            if page.additionalSafeAreaInsets.left != 0 { page.additionalSafeAreaInsets.left = 0 }
        }
    }

    private func page(for tab: VerticalRailTab) -> UIViewController {
        if let existing = pages[tab] { return existing }
        let vc: UIViewController
        switch tab {
        case .browse:
            vc = UINavigationController(rootViewController: HomeHost(home: home))
        case .search:
            vc = NavContainer(root: FeedHost(feed: searchFeed))
        case .folders:
            let v = FoldersViewController()
            v.onShowInBrowse = { [weak self] f in self?.showInBrowse(f) }
            v.onRevealPost = { [weak self] it in self?.reveal(it) }
            let c = NavContainer(root: v)
            c.nav.navigationBar.prefersLargeTitles = true
            vc = c
        case .settings:
            let m = SettingsViewController()
            m.onLibraryChanged = { [weak self] in self?.home.reload(keepPosition: true) }
            settingsController = m
            vc = NavContainer(root: m)
        }
        pages[tab] = vc
        return vc
    }

    private func userSelected(_ tab: VerticalRailTab) {
        if activeTab != tab { UISelectionFeedbackGenerator().selectionChanged() }
        showTab(tab, activateSearch: tab == .search)
    }

    private func showTab(_ tab: VerticalRailTab, activateSearch: Bool) {
        pendingTab = tab
        rail.selected = tab
        guard isViewLoaded else { return }
        if activeTab != tab {
            if let oldTab = activeTab, let oldVC = pages[oldTab] {
                oldVC.willMove(toParent: nil)
                oldVC.view.removeFromSuperview()
                oldVC.removeFromParent()
            }
            let nextVC = page(for: tab)
            addChild(nextVC)
            nextVC.view.frame = contentContainer.bounds
            nextVC.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            contentContainer.addSubview(nextVC.view)
            nextVC.didMove(toParent: self)
            activeTab = tab
            view.bringSubviewToFront(rail)
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
        if activateSearch { searchFeed.activateSearch() }
    }

    private var activeController: UIViewController? { activeTab.flatMap { pages[$0] } }
    override var childForStatusBarHidden: UIViewController? { activeController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { activeController }

    // MARK: RootNavigationHost

    var isShowingSearch: Bool { (activeTab ?? pendingTab) == .search }

    func select(_ p: LibraryPlace) {
        switch p {
        case .browse: showTab(.browse, activateSearch: false)
        case .settings: showTab(.settings, activateSearch: false)
        case .allFolders, .folder, .photos, .videos, .loose, .album, .favorites, .unreviewed, .reviewed, .bad, .trash:
            showTab(.folders, activateSearch: false)
        }
    }

    func openDownloads(links: String) {
        showTab(.settings, activateSearch: false)
        DispatchQueue.main.async { [weak self] in
            guard let s = self?.settingsController else { return }
            s.loadViewIfNeeded()
            s.openDownloads(links: links)
        }
    }

    func attachSearch(to home: HomeViewController) {
        for feed in home.pages {
            feed.searchHandoff = { [weak self] run in
                guard let self else { return }
                self.showSearchTab()
                self.searchFeed.loadViewIfNeeded()
                run(self.searchFeed)
            }
        }
    }

    func showSearchTab() {
        showTab(.search, activateSearch: false)
    }

    func showSearch(keys: [String]) {
        showSearchTab()
        searchFeed.setSearch(keys: keys)
    }

    private func showInBrowse(_ f: FeedFilter) {
        showSearchTab()
        searchFeed.showInBrowse(f)
    }

    private func reveal(_ item: FeedItem) {
        select(.browse)
        home.reveal(item)
    }
}

/// Pure UIKit vertical segmented navigation rail: hosts a 90°-rotated `UISegmentedControl`
/// directly inside a Liquid Glass capsule (`UIGlassEffect`), using template images and
/// `.selected` foreground tint so the active icon tints live with the sliding glass lens and
/// trackpad tap-to-click reaches `UISegmentedControl` without SwiftUI gesture arbitration.
private final class VerticalNavigationRail: UIView {
    private static let itemWidth: CGFloat = 50
    private static let itemHeight: CGFloat = 56
    private static let pointSize: CGFloat = 18

    var onSelect: ((VerticalRailTab) -> Void)?
    var selected: VerticalRailTab = .browse {
        didSet {
            let idx = VerticalRailTab.allCases.firstIndex(of: selected) ?? 0
            if control.selectedSegmentIndex != idx { control.selectedSegmentIndex = idx }
        }
    }

    private let glassView: UIVisualEffectView
    private let control: UISegmentedControl

    override init(frame: CGRect) {
        if #available(iOS 26.0, *) {
            let effect = UIGlassEffect(style: .regular)
            effect.isInteractive = false
            glassView = UIVisualEffectView(effect: effect)
        } else {
            glassView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
        }
        control = UISegmentedControl(items: VerticalRailTab.allCases.map { _ in "" })
        super.init(frame: frame)

        glassView.layer.cornerRadius = Self.itemWidth / 2
        glassView.layer.cornerCurve = .continuous
        glassView.clipsToBounds = true
        glassView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glassView)
        NSLayoutConstraint.activate([
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        control.accessibilityIdentifier = "verticalNavRail"
        control.selectedSegmentIndex = 0
        control.setTitleTextAttributes([.foregroundColor: UIColor.label], for: .normal)
        control.setTitleTextAttributes([.foregroundColor: UIColor.tintColor], for: .selected)
        control.addTarget(self, action: #selector(valueChanged), for: .valueChanged)
        control.transform = CGAffineTransform(rotationAngle: .pi / 2)
        glassView.contentView.addSubview(control)

        rebuildSegmentImages()
        updateTint()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (self: Self, _) in
            self.rebuildSegmentImages()
            self.updateTint()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        CGSize(width: Self.itemWidth, height: CGFloat(VerticalRailTab.allCases.count) * Self.itemHeight)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let pickerHeight = CGFloat(VerticalRailTab.allCases.count) * Self.itemHeight
        control.bounds = CGRect(x: 0, y: 0, width: pickerHeight, height: Self.itemWidth)
        control.center = CGPoint(x: bounds.midX, y: bounds.midY)
        removeSegmentBackground()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        control.setTitleTextAttributes([.foregroundColor: tintColor ?? UIColor.systemBlue], for: .selected)
    }

    private func rebuildSegmentImages() {
        let scale = max(traitCollection.displayScale, 1)
        let config = UIImage.SymbolConfiguration(pointSize: Self.pointSize, weight: .regular)
        for (idx, item) in VerticalRailTab.allCases.enumerated() {
            guard let cgImage = UIImage(systemName: item.symbol)?.withConfiguration(config).cgImage else { continue }
            let image = UIImage(cgImage: cgImage, scale: scale, orientation: .left).withRenderingMode(.alwaysTemplate)
            image.accessibilityLabel = item.accessibilityLabel
            control.setImage(image, forSegmentAt: idx)
        }
    }

    private func updateTint() {
        let dark = traitCollection.userInterfaceStyle == .dark
        control.selectedSegmentTintColor = (dark ? UIColor.black : UIColor.systemGray).withAlphaComponent(0.35)
    }

    private func removeSegmentBackground() {
        for subview in control.subviews {
            if subview is UIImageView && subview != control.subviews.last {
                subview.alpha = 0
            }
        }
    }

    @objc private func valueChanged() {
        let all = VerticalRailTab.allCases
        guard all.indices.contains(control.selectedSegmentIndex) else { return }
        let next = all[control.selectedSegmentIndex]
        selected = next
        onSelect?(next)
    }
}
