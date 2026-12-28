import UIKit

/// The app's single persistent root navigation controller.
///
/// Narrow and roomy windows, on whatever device (`UITraitCollection.isRoomy`), share the exact same four top-level tabs and the exact same four `UINavigationController`
/// instances (`browse`, `search`, `folders`, `settings`) for the entire lifetime of the app:
///  * Narrow: native bottom `UITabBar`.
///  * Roomy (regular × regular): native tab bar hidden, bottom-right `VerticalNavigationRail`.
///
/// Because neither the root controller nor any tab's navigation stack is ever swapped or recreated
/// when the window resizes, the current tab, every pushed subpage, scroll position, form input,
/// active progress UI, and any presented viewer/sheet survive live window drags intact.
final class AdaptiveRootViewController: UITabBarController, UITabBarControllerDelegate {
    let home = HomeViewController()
    let searchFeed = FeedViewController(role: .search)
    private let folders = FoldersViewController()
    private let settings = SettingsViewController()

    private let browseNav: UINavigationController
    private let searchNav: UINavigationController
    private let foldersNav: UINavigationController
    private let settingsNav: UINavigationController

    private var uiTabs: [RootTab: UITab] = [:]
    private let rail = VerticalNavigationRail()
    /// From the window's right edge to the rail's.
    private lazy var railPlace = rail.trailingAnchor.constraint(equalTo: view.trailingAnchor)
    private var railWidth: CGFloat { VerticalNavigationRail.footprint - 15 }
    /// The window keeps a strip at its right free of content that is wide enough for the rail: it goes
    /// there, over nothing.
    private var railHasStrip: Bool { view.safeAreaInsets.right >= railWidth + 8 }
    private var childWantsTabBarHidden = false
    private var lastVerticalRail: Bool?

    private var drops: DropImport?
    private var lastBrowseTap: Date?
    private var tabPulses: [ObjectIdentifier: MascotPulse] = [:]
    private var tabIcons: [ObjectIdentifier: UIImage] = [:]
    private var observers: [NSObjectProtocol] = []

    init() {
        browseNav = UINavigationController(rootViewController: home)
        searchNav = UINavigationController(rootViewController: searchFeed)
        searchNav.setNavigationBarHidden(true, animated: false)
        foldersNav = UINavigationController(rootViewController: folders)
        foldersNav.navigationBar.prefersLargeTitles = true
        settingsNav = UINavigationController(rootViewController: settings)
        settingsNav.navigationBar.prefersLargeTitles = true
        super.init(nibName: nil, bundle: nil)

        mode = .tabBar
        delegate = self

        folders.onShowInBrowse = { [weak self] f in self?.showInBrowse(f) }
        folders.onRevealPost = { [weak self] it in self?.reveal(it) }
        settings.onLibraryChanged = { [weak self] in self?.home.reload(keepPosition: true) }

        for page in home.pages {
            page.onShowBrowse = { [weak self] in self?.select(.browse) }
            page.onOpenDownloads = { [weak self] links in self?.openDownloads(links: links) }
            page.searchHandoff = { [weak self] run in
                guard let self else { return }
                self.selectTab(.search, activateSearch: false)
                self.searchFeed.loadViewIfNeeded()
                run(self.searchFeed)
            }
        }

        let browseTab = makeTab(.browse, id: LibraryPlace.browse.id, nav: browseNav)
        let searchTab = makeTab(.search, id: "place.search", nav: searchNav)
        let foldersTab = makeTab(.folders, id: LibraryPlace.allFolders.id, nav: foldersNav)
        let settingsTab = makeTab(.settings, id: LibraryPlace.settings.id, nav: settingsNav)
        uiTabs = [
            .browse: browseTab,
            .search: searchTab,
            .folders: foldersTab,
            .settings: settingsTab,
        ]
        tabs = [browseTab, searchTab, foldersTab, settingsTab]

        observers.append(NotificationCenter.default.addObserver(forName: Mascot.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreTabIcons() }
        })
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func makeTab(_ tab: RootTab, id: String, nav: UINavigationController) -> UITab {
        let t = UITab(title: "", image: UIImage(systemName: tab.symbol), identifier: id) { _ in nav }
        t.accessibilityLabel = tab.accessibilityLabel
        t.allowsHiding = false
        t.preferredPlacement = .fixed
        return t
    }

    /// A roomy window has the vertical navigation rail at the bottom right; a narrow one the native
    /// bottom tab bar. Asked of the window, never of the device.
    private var wantsVerticalRail: Bool { traitCollection.isRoomy }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        drops = DropImport(host: self)

        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.onSelect = { [weak self] tab in self?.userSelectedRail(tab) }
        view.addSubview(rail)
        NSLayoutConstraint.activate([
            railPlace,
            rail.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
        ])

        applyChromeVisibility(animated: false)
        syncRailSelection()

        registerForTraitChanges([UITraitHorizontalSizeClass.self, UITraitVerticalSizeClass.self]) { (self: Self, _) in
            self.applyChromeVisibility(animated: false)
        }

        #if DEBUG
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
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyChromeVisibility(animated: false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let vertical = wantsVerticalRail
        if lastVerticalRail != vertical || isTabBarHidden != (vertical || childWantsTabBarHidden) {
            applyChromeVisibility(animated: false)
        }
        keepRailOnTop()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        applyChromeVisibility(animated: false)
    }

    override func setTabBarHidden(_ hidden: Bool, animated: Bool) {
        childWantsTabBarHidden = hidden
        applyChromeVisibility(animated: animated)
    }

    private func applyChromeVisibility(animated: Bool) {
        let vertical = wantsVerticalRail
        lastVerticalRail = vertical
        let hideNativeBar = vertical || childWantsTabBarHidden
        if isTabBarHidden != hideNativeBar {
            super.setTabBarHidden(hideNativeBar, animated: animated && !vertical)
        }
        let showRail = vertical && !childWantsTabBarHidden
        // 设置 and its pages keep clear of the rail on the right, and as much room on the left
        // (the rows' own margin stays: the rail's place less that margin, plus a small gap)
        let margin = view.safeAreaInsets.right
        let place = railHasStrip ? -(margin - railWidth) / 2 : -margin - 15
        if railPlace.constant != place { railPlace.constant = place }
        let side = vertical && !railHasStrip ? VerticalNavigationRail.footprint + 8 - 20 : 0
        let insets = UIEdgeInsets(top: 0, left: side, bottom: 0, right: side)
        if settingsNav.additionalSafeAreaInsets != insets { settingsNav.additionalSafeAreaInsets = insets }
        // the 文件夹 page itself is set out the same way; the pages it opens are not
        if folders.additionalSafeAreaInsets != insets { folders.additionalSafeAreaInsets = insets }
        if animated && vertical {
            if showRail { rail.isHidden = false }
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
                self.rail.alpha = showRail ? 1 : 0
            } completion: { _ in
                if !showRail { self.rail.isHidden = true }
            }
        } else {
            rail.layer.removeAllAnimations()
            rail.alpha = showRail ? 1 : 0
            rail.isHidden = !showRail
        }
        keepRailOnTop()
    }

    private func keepRailOnTop() {
        guard rail.superview === view else { return }
        if let pet = view.subviews.first(where: { $0 is MascotPetView }) {
            view.insertSubview(rail, belowSubview: pet)
        } else if view.subviews.last !== rail {
            view.bringSubviewToFront(rail)
        }
    }

    // MARK: Tab Selection

    private func rootTab(for tab: UITab?) -> RootTab {
        guard let tab else { return .browse }
        for (k, v) in uiTabs where v === tab { return k }
        return .browse
    }

    private func syncRailSelection() {
        rail.selected = rootTab(for: selectedTab)
    }

    private func userSelectedRail(_ tab: RootTab) {
        let current = rootTab(for: selectedTab)
        if current != tab { UISelectionFeedbackGenerator().selectionChanged() }
        selectTab(tab, activateSearch: tab == .search)
    }

    private func selectTab(_ tab: RootTab, activateSearch: Bool) {
        rail.selected = tab
        if let target = uiTabs[tab], selectedTab !== target {
            selectedTab = target
        }
        if activateSearch { searchFeed.activateSearch() }
    }

    /// Goes to 浏览 (a grid's "在浏览中查看" or card action).
    func showBrowse() { select(.browse) }

    func select(_ p: LibraryPlace) {
        switch p {
        case .browse: selectTab(.browse, activateSearch: false)
        case .settings: selectTab(.settings, activateSearch: false)
        case .allFolders, .folder, .photos, .videos, .loose, .album, .favorites, .unreviewed, .reviewed, .bad, .trash:
            selectTab(.folders, activateSearch: false)
        }
    }

    func openDownloads(links: String) {
        selectTab(.settings, activateSearch: false)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.settings.loadViewIfNeeded()
            self.settings.openDownloads(links: links)
        }
    }

    func showSearch(keys: [String]) {
        selectTab(.search, activateSearch: false)
        searchFeed.setSearch(keys: keys)
    }

    private func showInBrowse(_ f: FeedFilter) {
        selectTab(.search, activateSearch: false)
        searchFeed.showInBrowse(f)
    }

    private func reveal(_ item: FeedItem) {
        selectTab(.browse, activateSearch: false)
        home.reveal(item)
    }

    // MARK: UITabBarControllerDelegate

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

    func tabBarController(_ tabBarController: UITabBarController, didSelectTab tab: UITab, previousTab: UITab?) {
        let chosen = rootTab(for: tab)
        rail.selected = chosen
        if chosen == .search { searchFeed.activateSearch() }
    }

    // MARK: Mascot Tab Pulse

    private func restoreTabIcons() {
        for t in tabs {
            if let icon = tabIcons[ObjectIdentifier(t)] { t.image = icon }
        }
        tabPulses.values.forEach { $0.cancel() }
        tabPulses.removeAll()
        tabIcons.removeAll()
    }

    private func pulse(_ tab: UITab) {
        guard Mascot.isOn else { return }
        let places: [LibraryPlace] = [.browse, .allFolders, .settings]
        // (search is no library place: its Clawd is the one the search field shows)
        guard let name = tab.identifier == "place.search" ? "search" : places.first(where: { $0.id == tab.identifier }).flatMap({ Mascot.name(for: $0) }) else { return }
        let key = ObjectIdentifier(tab)
        guard let normal = tabIcons[key] ?? tab.image else { return }
        tabPulses[key]?.cancel()
        tabIcons[key] = normal
        tabPulses[key] = MascotPulse(name, side: 28, normal: normal, show: { [weak tab] in tab?.image = $0 }, finished: { [weak self] in
            self?.tabIcons[key] = nil
            self?.tabPulses[key] = nil
        })
    }

    override var childForStatusBarHidden: UIViewController? { selectedViewController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { selectedViewController }

    #if DEBUG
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
                let line = "\(i) \(Int(size.width))x\(Int(size.height)) real=\(real) vertical=\(self.wantsVerticalRail) view=\(Int(self.view.bounds.width))x\(Int(self.view.bounds.height))\n"
                try? line.write(toFile: log, atomically: true, encoding: .utf8)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { step(i + 1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { step(0) }
    }

    func debugSizeTour(_ scene: UIWindowScene) {
        if ProcessInfo.processInfo.environment["TL_SIZE_TOUR"] == "search" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.showSearch(keys: [TokenQuery.termKey("seed")]) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self.traitOverrides.horizontalSizeClass = .compact }
        DispatchQueue.main.asyncAfter(deadline: .now() + 16) { self.traitOverrides.horizontalSizeClass = .regular }
    }
    #endif
}

// MARK: - The roomy window's vertical navigation rail, at the bottom right

private enum RootTab: Int, CaseIterable, Hashable {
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

/// Pure UIKit vertical segmented navigation rail: hosts a 90°-rotated `UISegmentedControl`
/// directly inside a Liquid Glass capsule (`UIGlassEffect`), using template images and
/// `.selected` foreground tint so the active icon tints live with the sliding glass lens and
/// trackpad tap-to-click reaches `UISegmentedControl` without SwiftUI gesture arbitration.
private final class VerticalNavigationRail: UIView {
    private static let itemWidth: CGFloat = 50
    /// How much of the right edge the rail takes: its width and its distance from the edge.
    static let footprint: CGFloat = itemWidth + 15
    private static let itemHeight: CGFloat = 56
    private static let pointSize: CGFloat = 18

    var onSelect: ((RootTab) -> Void)?
    var selected: RootTab = .browse {
        didSet {
            let idx = RootTab.allCases.firstIndex(of: selected) ?? 0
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
        control = UISegmentedControl(items: RootTab.allCases.map { _ in "" })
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
        // the glass lens that follows a finger along the rail: what it covers turns the tint
        // colour, as in the system tab bar
        control.setTitleTextAttributes([.foregroundColor: UIColor.tintColor], for: .highlighted)
        control.setTitleTextAttributes([.foregroundColor: UIColor.tintColor], for: [.selected, .highlighted])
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
        CGSize(width: Self.itemWidth, height: CGFloat(RootTab.allCases.count) * Self.itemHeight)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let pickerHeight = CGFloat(RootTab.allCases.count) * Self.itemHeight
        control.bounds = CGRect(x: 0, y: 0, width: pickerHeight, height: Self.itemWidth)
        control.center = CGPoint(x: bounds.midX, y: bounds.midY)
        removeSegmentBackground()
    }

    override func tintColorDidChange() {
        super.tintColorDidChange()
        control.setTitleTextAttributes([.foregroundColor: tintColor ?? UIColor.systemBlue], for: .selected)
        control.setTitleTextAttributes([.foregroundColor: tintColor ?? UIColor.systemBlue], for: .highlighted)
        control.setTitleTextAttributes([.foregroundColor: tintColor ?? UIColor.systemBlue], for: [.selected, .highlighted])
    }

    private func rebuildSegmentImages() {
        let scale = max(traitCollection.displayScale, 1)
        let config = UIImage.SymbolConfiguration(pointSize: Self.pointSize, weight: .regular)
        for (idx, item) in RootTab.allCases.enumerated() {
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
        let all = RootTab.allCases
        guard all.indices.contains(control.selectedSegmentIndex) else { return }
        let next = all[control.selectedSegmentIndex]
        selected = next
        onSelect?(next)
    }
}
