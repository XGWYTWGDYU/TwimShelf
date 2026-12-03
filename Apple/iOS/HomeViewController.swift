import UIKit

/// 浏览, laid out as X's home: two tabs at the top, 随机排序 and 按时间排序, each a page of cards
/// of its own (`FeedViewController`). Swiping sideways goes from one to the other, and the tab
/// underline follows the finger. The quick download button is the navigation bar's. 浏览 has no
/// search of its own: the search tab has (a tag tapped on a card goes there).
///
/// One object for both layouts (`AdaptiveRootViewController`): it moves into the layout shown
/// with its pages, their scroll positions and the chosen tab. The order last chosen is kept
/// (`LibraryPrefs.feedByAdded`), and the search tab's results follow it.
final class HomeViewController: UIViewController, UIScrollViewDelegate {
    let random = FeedViewController(role: .browse, newestFirst: false)
    let byTime = FeedViewController(role: .browse, newestFirst: true)
    var pages: [FeedViewController] { [random, byTime] }

    private let pager = UIScrollView()
    let tabs = HomeTabs()
    /// The page on screen (0 random, 1 by time).
    private(set) var current = LibraryPrefs.feedByAdded ? 1 : 0
    /// The download buttons of the navigation bars this page has been in (one per layout).
    private var downloadItems: [ObjectIdentifier: UIBarButtonItem] = [:]
    private weak var shownDownloadItem: UIBarButtonItem?
    private var lastWidth: CGFloat = 0
    private var tabsHidden = false
    private var scrollAccum: CGFloat = 0

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .feedBackground
        pager.isPagingEnabled = true
        pager.showsHorizontalScrollIndicator = false
        pager.showsVerticalScrollIndicator = false
        pager.alwaysBounceVertical = false
        pager.bounces = false
        pager.contentInsetAdjustmentBehavior = .never
        pager.scrollsToTop = false
        pager.delegate = self
        pager.accessibilityIdentifier = "homePager"
        pager.frame = view.bounds
        pager.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pager)
        for (i, page) in pages.enumerated() {
            addChild(page)
            pager.addSubview(page.view)
            page.didMove(toParent: self)
            page.onQuickDownloadAnchor = { [weak self] in self?.shownDownloadItem }
            page.onVerticalScroll = { [weak self] delta, offsetFromTop in
                guard let self, self.current == i else { return }
                self.handleVerticalScroll(delta: delta, offsetFromTop: offsetFromTop)
            }
        }
        tabs.titles = [L("home.tab.random"), L("home.tab.byTime")]
        tabs.onSelect = { [weak self] i in self?.tabTapped(i) }
        tabs.setProgress(CGFloat(current))
        updateActivePage()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = pager.bounds.size
        guard size.width > 0 else { return }
        for (i, page) in pages.enumerated() {
            let frame = CGRect(x: CGFloat(i) * size.width, y: 0, width: size.width, height: size.height)
            if page.view.frame != frame { page.view.frame = frame }
        }
        pager.contentSize = CGSize(width: size.width * CGFloat(pages.count), height: size.height)
        // a new width (a turn, the sidebar, another layout): still on the same page
        if abs(size.width - lastWidth) > 0.5 {
            lastWidth = size.width
            pager.contentOffset = CGPoint(x: CGFloat(current) * size.width, y: 0)
            tabs.setProgress(CGFloat(current))
        }
    }

    /// The tabs and the download button in the navigation bar of the layout shown (`HomeHost`).
    func install(in item: UINavigationItem) {
        item.titleView = tabs
        let key = ObjectIdentifier(item)
        let button = downloadItems[key] ?? {
            let b = UIBarButtonItem(image: UIImage(systemName: "arrow.down"), primaryAction: UIAction { [weak self] _ in self?.showQuickDownload() })
            b.accessibilityLabel = L("common.downloadPosts")
            b.accessibilityIdentifier = "quickDownload"
            downloadItems[key] = b
            return b
        }()
        item.rightBarButtonItems = [button]
        shownDownloadItem = button
        item.largeTitleDisplayMode = .never
        tabs.invalidateIntrinsicContentSize()
    }

    private func handleVerticalScroll(delta: CGFloat, offsetFromTop: CGFloat) {
        if offsetFromTop <= 12 {
            scrollAccum = 0
            setTabsHidden(false)
            return
        }
        if (delta > 0 && scrollAccum < 0) || (delta < 0 && scrollAccum > 0) {
            scrollAccum = 0
        }
        scrollAccum += delta
        if scrollAccum > 24 && !tabsHidden {
            setTabsHidden(true)
        } else if scrollAccum < -16 && tabsHidden {
            setTabsHidden(false)
        }
    }

    private func setTabsHidden(_ hidden: Bool) {
        guard tabsHidden != hidden else { return }
        tabsHidden = hidden
        tabs.isUserInteractionEnabled = !hidden
        UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
            self.tabs.alpha = hidden ? 0 : 1
            self.tabs.transform = hidden ? CGAffineTransform(translationX: 0, y: -12) : .identity
        }
    }

    private func showQuickDownload() {
        random.showQuickDownload(from: shownDownloadItem)
    }

    /// The page shown, with or without the slide.
    func select(_ i: Int, animated: Bool) {
        guard pages.indices.contains(i) else { return }
        let w = pager.bounds.width
        if w > 0 { pager.setContentOffset(CGPoint(x: CGFloat(i) * w, y: 0), animated: animated) }
        if !animated || w == 0 { settle(on: i) }
    }

    private func tabTapped(_ i: Int) {
        if i == current {
            // the tab already shown, tapped again: back to the top of its cards
            pages[i].scrollToTop()
            return
        }
        UISelectionFeedbackGenerator().selectionChanged()
        select(i, animated: true)
    }

    private func settle(on i: Int) {
        let changed = i != current
        current = i
        tabs.setProgress(CGFloat(i))
        if changed {
            LibraryPrefs.feedByAdded = i == 1
            UIAccessibility.post(notification: .layoutChanged, argument: nil)
        }
        setTabsHidden(false)
        updateActivePage()
    }

    /// Only the page on screen plays its videos and is what the navigation bar's edge follows.
    private func updateActivePage() {
        for (i, page) in pages.enumerated() { page.isPageActive = i == current }
        let scroll = pages[current].cardsView
        (parent ?? self).setContentScrollView(scroll, for: .top)
        setContentScrollView(scroll, for: .top)
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent != nil, isViewLoaded { updateActivePage() }
    }

    // MARK: Swiping

    func scrollViewDidScroll(_ sv: UIScrollView) {
        let w = sv.bounds.width
        guard w > 0 else { return }
        tabs.setProgress(sv.contentOffset.x / w)
    }

    func scrollViewWillBeginDragging(_ sv: UIScrollView) {
        // both pages may show while swiping: neither should be stuck halfway through a scroll
        pages.forEach { $0.isPageActive = false }
    }

    func scrollViewDidEndDecelerating(_ sv: UIScrollView) { settleFromOffset() }
    func scrollViewDidEndScrollingAnimation(_ sv: UIScrollView) { settleFromOffset() }
    func scrollViewDidEndDragging(_ sv: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settleFromOffset() }
    }

    private func settleFromOffset() {
        let w = pager.bounds.width
        guard w > 0 else { return }
        settle(on: max(0, min(pages.count - 1, Int((pager.contentOffset.x / w).rounded()))))
    }

    // MARK: From elsewhere

    /// 浏览 tapped twice on the tab bar: the random page deals again; the time page goes to its top.
    func reshuffle() {
        if current == 0 { random.reshuffle() } else { byTime.scrollToTop() }
    }

    /// "在浏览中查看帖子": the card on the page shown.
    func reveal(_ item: FeedItem) {
        pages[current].reveal(item)
    }

    func reload(keepPosition: Bool = false) {
        pages.forEach { $0.reload(keepPosition: keepPosition) }
    }

    override var prefersStatusBarHidden: Bool { pages[current].prefersStatusBarHidden }
}

/// The two tabs over 浏览 (as X's 为你推荐 and 正在关注): the names, the one shown in the label
/// colour and bold, the others dimmed, and a line under the one shown that slides with the page.
final class HomeTabs: UIView {
    var titles: [String] = [] { didSet { rebuild() } }
    var onSelect: ((Int) -> Void)?
    private var buttons: [UIButton] = []
    private let stack = UIStackView()
    private let indicator = UIView()
    private var progress: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        indicator.backgroundColor = .tintColor
        indicator.layer.cornerRadius = 1.5
        indicator.isUserInteractionEnabled = false
        addSubview(indicator)
        accessibilityIdentifier = "homeTabs"
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.styleTitles()
            self.invalidateIntrinsicContentSize()
            self.setNeedsLayout()
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func rebuild() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = titles.enumerated().map { i, title in
            let b = UIButton(type: .system)
            var c = UIButton.Configuration.plain()
            c.title = title
            c.titleLineBreakMode = .byTruncatingTail
            c.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6)
            b.configuration = c
            b.accessibilityIdentifier = ["homeTabRandom", "homeTabByTime"][min(i, 1)]
            b.accessibilityTraits.insert(.header)
            b.addAction(UIAction { [weak self] _ in self?.onSelect?(i) }, for: .touchUpInside)
            stack.addArrangedSubview(b)
            return b
        }
        styledSelection = -1
        applyProgress()
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: CGSize {
        let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
        let widest = titles.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return CGSize(width: (ceil(widest) + 36) * CGFloat(max(1, titles.count)), height: 44)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let s = intrinsicContentSize
        return CGSize(width: min(s.width, size.width > 0 ? size.width : s.width), height: s.height)
    }

    /// Where the page is: 0 the first, 1 the second, in between while swiping.
    func setProgress(_ p: CGFloat) {
        progress = max(0, min(CGFloat(max(0, titles.count - 1)), p))
        applyProgress()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutIndicator()
    }

    private var styledSelection = -1

    /// The names: the one shown bold (set again only when that changes), the others fading in
    /// and out with the swipe.
    private func applyProgress() {
        guard !buttons.isEmpty else { return }
        let selected = Int(progress.rounded())
        if selected != styledSelection {
            styledSelection = selected
            styleTitles()
        }
        for (i, b) in buttons.enumerated() {
            b.alpha = 0.45 + 0.55 * max(0, 1 - abs(progress - CGFloat(i)))
        }
        layoutIndicator()
    }

    private func styleTitles() {
        let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
        for (i, b) in buttons.enumerated() {
            var c = b.configuration
            c?.attributedTitle = AttributedString(titles[i], attributes: AttributeContainer([
                .font: i == styledSelection ? font : UIFont.systemFont(ofSize: font.pointSize, weight: .medium),
                .foregroundColor: UIColor.label,
            ]))
            b.configuration = c
            if i == styledSelection { b.accessibilityTraits.insert(.selected) } else { b.accessibilityTraits.remove(.selected) }
        }
    }

    /// The line: under the name, as wide as it, moving (and resizing) from one to the next.
    private func layoutIndicator() {
        guard !buttons.isEmpty, bounds.width > 0 else { return }
        let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
        func frame(_ i: Int) -> CGRect {
            let b = buttons[i]
            let w = min(b.bounds.width - 8, ceil((titles[i] as NSString).size(withAttributes: [.font: font]).width) + 8)
            let f = b.convert(b.bounds, to: self)
            return CGRect(x: f.midX - w / 2, y: bounds.height - 3, width: max(0, w), height: 3)
        }
        let a = Int(progress.rounded(.down)), b = min(buttons.count - 1, a + 1), t = progress - CGFloat(a)
        let fa = frame(a), fb = frame(b)
        indicator.frame = CGRect(x: fa.minX + (fb.minX - fa.minX) * t, y: fa.minY,
                                 width: fa.width + (fb.width - fa.width) * t, height: fa.height)
    }
}

/// Holds 浏览 in a layout (its navigation stack's root) and puts its tabs and download button in
/// that stack's navigation bar; adopting it takes it out of the previous layout.
final class HomeHost: UIViewController {
    let home: HomeViewController
    init(home: HomeViewController) { self.home = home; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .feedBackground
        adopt()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        adopt()
        navigationController?.setNavigationBarHidden(false, animated: false)
    }

    func adopt() {
        home.install(in: navigationItem)
        guard home.parent !== self else { return }
        if home.parent != nil {
            home.willMove(toParent: nil)
            home.view.removeFromSuperview()
            home.removeFromParent()
        }
        addChild(home)
        home.view.frame = view.bounds
        home.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(home.view)
        home.didMove(toParent: self)
    }

    override var prefersStatusBarHidden: Bool { home.prefersStatusBarHidden }
}
