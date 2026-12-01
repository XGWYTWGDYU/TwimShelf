import UIKit
import SwiftUI
import AVFoundation

/// Main screen: random feed, shown once to its end, with tag search chips on top and view toggles at the bottom.
final class FeedViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDataSourcePrefetching, UICollectionViewDelegate, UITextFieldDelegate, FeedCellDelegate, UIPopoverPresentationControllerDelegate {
    /// Settings asks the feed to show one folder (object: the name, or nil for everything).
    static let showFolderNote = Notification.Name("ShowFolder")
    /// object = a tag label: show only media with that tag.
    static let showLabelNote = Notification.Name("ShowLabel")

    /// 浏览 (the shuffled library, with the search folded into it where there is no search tab),
    /// or the page of the search tab (a wide iPad): the same cards, but only what is searched for,
    /// the field always open at the top, and the suggestions as the page while nothing is.
    enum Role { case browse, search }
    let role: Role

    init(role: Role = .browse) {
        self.role = role
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// 浏览 in a layout with a search tab: no search of its own (no magnifier); what would search
    /// here (a tag tapped, "在浏览中查看") goes to that tab through `searchHandoff`.
    var searchElsewhere = false {
        didSet {
            guard searchElsewhere != oldValue, isViewLoaded else { return }
            browseSearchButton.isHidden = searchElsewhere
            syncSearchFold(animated: false, layoutChanged: true)
        }
    }
    /// Runs a search on the search tab's page (selecting that tab first).
    var searchHandoff: ((@escaping (FeedViewController) -> Void) -> Void)?
    /// Opens Settings → Download Posts on the real Settings tab (no legacy modal sheet).
    var onOpenDownloads: ((String) -> Void)?
    /// Tap queued while the previous media viewer is finishing its dismiss settle.
    private var pendingViewerOpen: (() -> Void)?

    // State
    var allItems: [FeedItem] = []
    private var entries: [[FeedItem]] = []
    /// The search of the field's capsules (words, conditions, minus-words).
    var query = TokenQuery() { didSet { collectionView?.visibleCells.forEach { ($0 as? FeedCell)?.highlight = query.marks } } }
    var terms: [String] { query.terms }
    /// Settings → 搜索 → 语义模糊搜索.
    private var fuzzy: Bool { LibraryPrefs.fuzzySearch }
    private var grouped: Bool { LibraryPrefs.feedGrouped }
    /// Random order from the system RNG; ranks survive reloads until the next reshuffle.
    private var order = FeedOrder()
    /// "Only this author" / "only this tag" filters set from the long-press menus.
    private var pendingInline: DispatchWorkItem?

    // Views
    private var collectionView: UICollectionView!
    let searchChrome = UIView()
    private let browseChrome = UIView()
    private let browseRow = UIStackView()
    private let browseActions = UIStackView()
    /// The wide layout's tab bar controller view, when 浏览's buttons are on the tab bar's row.
    private weak var actionsHost: UIView?
    private var actionsHostConstraints: [NSLayoutConstraint] = []
    /// The row of the tab bar as measured (`ActionMetrics`), and what follows it.
    private var actionMetrics = ActionMetrics.fallback
    private var pillHeight: NSLayoutConstraint!
    private var pillInsets: [NSLayoutConstraint] = []
    private var pillButtonSizes: [NSLayoutConstraint] = []
    private weak var pillGlass: UIView?
    private let browsePill = UIView()
    private let browseDownloadButton = UIButton(type: .system)
    private let browseSortButton = UIButton(type: .system)
    private let browseSearchButton = UIButton(type: .system)
    private var sidebarTransitionTopInset: CGFloat?
    private var updatingInsets = false
    private var searchFolded = false
    var folding = false
    /// While the field grows out of the magnifier or shrinks back into it: its frame (nil: its
    /// row), and its × and export button kept out of the way.
    var morphFrame: CGRect?
    var morphing = false
    /// The next result replaces the cards with a cross-fade (a search closed from its results).
    var crossfadeNextResult = false
    var unfolded = false
    private var chromeHiddenForTransition = false
    private let header = FollowedView()
    /// The filter chips (仅 #标签, 文件夹…) float on their own under the search bar, not inside it.
    let searchField = UISearchTextField()
    /// The round × beside the search bar (not inside it): ends the search.
    let exitButton = UIButton(type: .system)
    /// Exports what the search shows; beside the ×, shown while a search or filter is in effect.
    let exportButton = UIButton(type: .system)
    var exitShown = false, exportShown = false
    var headerBesideExport: NSLayoutConstraint!
    var exportBesideExit: NSLayoutConstraint!
    var exportAtEdge: NSLayoutConstraint!
    var headerTrailing: NSLayoutConstraint!
    var headerBesideExit: NSLayoutConstraint!
    private let searchRow = UIStackView()
    /// The list under the field while searching (suggestions, or filters and scopes).
    let suggestions = SearchSuggestionsView()
    var searching = false
    /// The list of suggestions is over the cards (`showSuggestions`). On the search tab's page
    /// it is also what the page shows while nothing is searched for.
    var suggestionsShown = false
    /// The field's own magnifier, kept while the mascot's takes its place.
    var plainSearchIcon: UIView?
    /// Tags for the suggestions, read once per search.
    var tagCache: [TagCount] = []
    var folderCache: [(name: String, count: Int)] = []
    /// The L("place.folders") tab: its own navigation stack (folder → media), under the home's bar.
    private let emptyLabel = UILabel()
    let activityPanel = ActivityPanel()
    let toast = ToastView()

    // Inline autoplay: every video at least half in view plays, muted, with a player of its own.
    private lazy var inline = InlineVideos<MediaPageView>(
        attach: { [weak self] page, player in self?.attachInline(page, player) },
        detach: { [weak self] id, page in self?.detachedInline(id, page) },
        frameReady: { [weak self] url, image in
            for cell in self?.collectionView.visibleCells ?? [] {
                guard let page = (cell as? FeedCell)?.currentPageView, page.item?.fileURL == url else { continue }
                page.showInlineStill(image)
            }
        })
    /// An inline video's layer shows only once its first frame is ready (the still frame under
    /// it shows until then; an empty video layer is black).
    private var readyObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private var showingMediaViewer = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .feedBackground
        if role == .browse { observeBrowseRequests() }
        NotificationCenter.default.addObserver(self, selector: #selector(libraryChanged(_:)), name: .libraryChanged, object: nil)
        // in the background the video layer is dropped; back in front, playback is picked up again
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.detachInline() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateInlinePlayback() }
        }
        NotificationCenter.default.addObserver(forName: LibraryPrefs.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateSearchIcon()
                self?.updateSortButtons()
                self?.updateShuffleControl()
                self?.reload()
                if self?.suggestionsShown == true { self?.rebuildSuggestions() }
            }
        }
        buildCollection()
        // a new text size: every card's text is measured again
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in self.masonry.invalidateHeights() }
        buildHeader()
        buildBrowseChrome()
        syncSearchFold(animated: false, layoutChanged: true)
        activityPanel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(activityPanel)
        NSLayoutConstraint.activate([
            activityPanel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            activityPanel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            activityPanel.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            { let c = activityPanel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 14); c.priority = .defaultHigh; return c }(),
            activityPanel.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 14),
        ])
        NotificationCenter.default.addObserver(forName: ActivityCenter.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.suggestionsShown == true { self?.updateSuggestionFooter() } }
        }
        activityPanel.isHidden = role == .search
        if role == .search {
            // the page of the search tab opens on the suggestions
            loadSuggestionSources()
            showSuggestions(true, animated: false)
        }
        if role == .browse, CrashWatch.shared.lastRunAbnormal {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.toast.show(L("feed.lastRunAbnormal"), action: L("feed.exportDiagnostics")) { [weak self] in
                    guard let self else { return }
                    SettingsViewController.exportDiagnostics(from: self)
                }
            }
        }
        toast.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toast)
        NSLayoutConstraint.activate([
            toast.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            toast.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            toast.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -32),
        ])
        reload()
    }

    /// What only 浏览 answers (the search tab's page is a second feed and would answer twice):
    /// quick downloads, "show this tag / folder", sync warnings and shared imports.
    private func observeBrowseRequests() {
        NotificationCenter.default.addObserver(forName: QuickDownloadRequest.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.view.window != nil { self?.answerQuickDownloadRequest() } }
        }
        NotificationCenter.default.addObserver(forName: Self.showLabelNote, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let l = n.object as? String else { return }
                self.onShowBrowse?()
                var f = FeedFilter(); f.labels = [l]
                self.search(f, replacing: true)
            }
        }
        NotificationCenter.default.addObserver(forName: Self.showFolderNote, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { self?.onShowBrowse?(); self?.showFolder(n.object as? String) }
        }
        NotificationCenter.default.addObserver(forName: SyncService.warning, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let text = n.userInfo?["text"] as? String else { return }
                if n.userInfo?["settings"] as? Bool == true {
                    self.toast.show(text, action: L("feed.goToSettings")) { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                } else { self.toast.show(text) }
            }
        }
        NotificationCenter.default.addObserver(forName: ShareInbox.failed, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { if let t = n.object as? String { self?.toast.show(t) } }
        }
        NotificationCenter.default.addObserver(forName: ShareInbox.imported, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, let reports = n.object as? [ImportReport] else { return }
                self.toast.show(ShareInbox.summary(reports), action: L("common.importRecords")) { [weak self] in
                    guard let self else { return }
                    // in the sidebar layout 浏览 has no navigation stack of its own
                    if let nav = self.navigationController { nav.pushViewController(ImportHistoryViewController(), animated: true) }
                    else { self.present(UINavigationController(rootViewController: ImportHistoryViewController()), animated: true) } }
            }
        }
    }

    /// The safe area that also keeps clear of a window's corners (iPadOS 26+): the window
    /// controls at the top-leading corner and the rounded, resizable bottom corners of a windowed
    /// scene. The floating bars are laid out in it so nothing sits under them.
    private lazy var cornerGuide: UILayoutGuide = {
        if #available(iOS 26.0, *) { return view.layoutGuide(for: .safeArea(cornerAdaptation: .horizontal)) }
        return view.safeAreaLayoutGuide
    }()

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        navigationController?.setNavigationBarHidden(true, animated: animated)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateInlinePlayback()
        if role == .browse { answerQuickDownloadRequest() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Presenting a full-screen media viewer over Browse must not take down the buttons on the
        // tab bar's row; only leaving Browse does.
        if !showingMediaViewer && presentedViewController == nil {
            if role == .search { searchField.resignFirstResponder() }
            hostActions(in: nil)
        }
        detachInline()   // (not just paused: a paused video layer can go black)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard isViewLoaded, let cv = collectionView else { return }
        let topY = cv.contentOffset.y + cv.adjustedContentInset.top
        // Keep the topmost visible card anchored at the same relative vertical position so rotating
        // smoothly glides the existing cards into their new columns instead of jumping and recycling.
        let anchor: (ip: IndexPath, ratio: CGFloat)? = cv.visibleCells
            .compactMap { cell -> (IndexPath, CGRect)? in
                guard let ip = cv.indexPath(for: cell), cell.frame.maxY > topY else { return nil }
                return (ip, cell.frame)
            }
            .min { $0.1.minY < $1.1.minY }
            .map { ip, frame in
                (ip, max(0, min(1, (topY - frame.minY) / max(1, frame.height))))
            }
        coordinator.animate(alongsideTransition: { [weak self] _ in
            guard let self, let cv = self.collectionView else { return }
            self.masonry.invalidateLayout()
            cv.layoutIfNeeded()
            if let anchor, let attr = self.masonry.layoutAttributesForItem(at: anchor.ip) {
                let targetY = attr.frame.minY + anchor.ratio * attr.frame.height - cv.adjustedContentInset.top
                let minY = -cv.adjustedContentInset.top
                let maxY = max(minY, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
                cv.contentOffset.y = max(minY, min(maxY, targetY))
                cv.layoutIfNeeded()
            }
        }) { [weak self] _ in
            self?.scheduleInlineUpdate()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateCompactCards()
        layoutSearchChrome()
        let safe = view.safeAreaInsets
        let defaultContentBottom = safe.top + 54
        let bottom: CGFloat
        // 浏览 with its buttons on the tab bar's row: the cards start under that row
        let actionsRowBottom = actionsHost.flatMap { host -> CGFloat? in
            guard host.window != nil else { return nil }
            return host.convert(CGPoint(x: 0, y: host.safeAreaInsets.top + actionMetrics.top + actionMetrics.height), to: view).y
        }
        if let actionsRowBottom {
            bottom = actionsRowBottom
        } else if !searchFolded && !searching && !isUnfiltered {
            bottom = max(defaultContentBottom, searchRow.convert(searchRow.bounds, to: view).maxY)
        } else {
            bottom = defaultContentBottom
        }
        let top = sidebarTransitionTopInset ?? (bottom + 20)
        suggestions.topInset = max(view.safeAreaInsets.top, header.convert(header.bounds, to: view).maxY) + 8
        let keyboardTop = view.keyboardLayoutGuide.layoutFrame.minY
        let below = max(view.bounds.maxY - keyboardTop, view.safeAreaInsets.bottom)
        if suggestions.table.contentInset.bottom != below {
            suggestions.table.contentInset.bottom = below
            suggestions.table.verticalScrollIndicatorInsets.bottom = below
        }
        // Apply the safe area and the chrome as one inset. UIKit must not add the navigation
        // bar's safe area again during the switch back to the shared tab bar row.
        let insets = UIEdgeInsets(top: top, left: safe.left, bottom: safe.bottom + 12, right: safe.right)
        let oldInsets = collectionView.contentInset
        let oldOffset = collectionView.contentOffset
        let changed = oldInsets != insets
        if changed {
            updatingInsets = true
            collectionView.contentInset = insets
            collectionView.verticalScrollIndicatorInsets = insets
            if abs(oldInsets.left - insets.left) > 0.5 || abs(oldInsets.right - insets.right) > 0.5 {
                masonry.invalidateLayout()
            }
            if !collectionView.isTracking, !collectionView.isDecelerating {
                let y: CGFloat
                if restingAtTop {
                    y = -insets.top
                } else if abs(insets.top - oldInsets.top) > 0.5 {
                    y = max(-insets.top, oldOffset.y + oldInsets.top - insets.top)
                } else {
                    y = max(oldOffset.y, -insets.top)
                }
                let x = abs(insets.left - oldInsets.left) > 0.5 ? -insets.left : oldOffset.x
                if abs(collectionView.contentOffset.y - y) > 0.5 || abs(collectionView.contentOffset.x - x) > 0.5 {
                    collectionView.contentOffset = CGPoint(x: x, y: y)
                }
            }
            updatingInsets = false
        }
    }

    /// The magnifier: the bar opens above the cards, ready to type.
    /// The magnifier: the field grows out of it to the whole row while the buttons fade, and
    /// the list of suggestions fades in under it, ready to type.
    private func unfoldSearch() {
        guard searchFolded, actionsHost == nil, view.window != nil else {
            unfolded = true
            syncSearchFold(animated: true)
            searchField.becomeFirstResponder()
            return
        }
        let icon = magnifierFrame()
        unfolded = true
        morphing = true
        UIView.performWithoutAnimation {
            morphFrame = icon
            syncSearchFold(animated: false)
            // still on screen: they fade out below
            browseChrome.alpha = 1
            browseActions.isHidden = false
            browseActions.alpha = 1
            searchChrome.alpha = 1
            view.layoutIfNeeded()
        }
        searchField.becomeFirstResponder()
        UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
            self.morphFrame = nil
            self.layoutSearchChrome()
            self.view.layoutIfNeeded()
        } completion: { _ in
            self.morphing = false
            self.updateExitButton()
        }
        // the × comes in while the field is still growing, not after the spring has settled
        // (that is well past its 0.42 s, and the × then took another 0.3 s to appear)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.morphing, !self.searchFolded else { return }
            self.morphing = false
            self.updateExitButton()
        }
        UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut]) {
            self.browseChrome.alpha = 0
            self.browseActions.alpha = 0
        } completion: { _ in
            if !self.searchFolded { self.updateChromeVisibility() }
        }
    }

    /// Where the magnifier is (laid out even while the field covers its row).
    private func magnifierFrame() -> CGRect {
        let hidden = browseActions.isHidden
        browseActions.isHidden = false
        browseChrome.setNeedsLayout()
        browseChrome.layoutIfNeeded()
        let f = browseSearchButton.convert(browseSearchButton.bounds, to: view)
        browseActions.isHidden = hidden
        return f
    }

    /// The search stays visible while editing or while it still has a query.
    func syncSearchFold(animated: Bool, layoutChanged: Bool = false) {
        guard !folding else { return }
        let idle = !searching && !searchField.isFirstResponder && searchField.tokens.isEmpty && (searchField.text ?? "").isEmpty && currentFilter.isEmpty
        // the search tab's page never folds its field; 浏览 without a search of its own always does
        let folded = role == .browse && (searchElsewhere || (!unfolded && idle))
        let changed = folded != searchFolded
        // Closing: the × and export button go first, the field shrinks back into the magnifier
        // and only then fades, while the buttons come back. What the field holds is settled once
        // it is out of sight.
        let closing = folded && changed && animated && actionsHost == nil && view.window != nil
        if closing {
            folding = true
            searchChrome.isUserInteractionEnabled = false
        }
        searchFolded = folded
        guard changed || layoutChanged else { return }
        if folded { updateSortButtons() }
        let change = {
            self.updateChromeVisibility()
            self.layoutSearchChrome()
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        }
        if closing {
            let icon = magnifierFrame()
            morphing = true
            // the field takes the row alone (its buttons fade over it), so it can shrink freely
            [headerTrailing, headerBesideExit, headerBesideExport, exportBesideExit, exportAtEdge].forEach { $0?.isActive = false }
            headerTrailing.isActive = true
            exportAtEdge.isActive = true
            exitShown = false
            exportShown = false
            UIView.performWithoutAnimation {
                browseChrome.alpha = 0
                browseActions.isHidden = false
                browseActions.alpha = 0
                searchChrome.alpha = 1
                view.layoutIfNeeded()
            }
            UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut]) {
                self.exitButton.alpha = 0
                self.exportButton.alpha = 0
            }
            UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                self.morphFrame = icon
                self.layoutSearchChrome()
                self.view.setNeedsLayout()
                self.view.layoutIfNeeded()
            } completion: { _ in
                self.folding = false
                self.morphing = false
                self.morphFrame = nil
                UIView.performWithoutAnimation {
                    self.exitButton.isHidden = true
                    self.exportButton.isHidden = true
                    self.syncSearchFold(animated: false, layoutChanged: true)
                    self.updateExitButton()
                }
            }
            UIView.animate(withDuration: 0.14, delay: 0.2, options: [.curveEaseIn]) { self.searchChrome.alpha = 0 }
            UIView.animate(withDuration: 0.2, delay: 0.16, options: [.curveEaseOut]) {
                self.browseChrome.alpha = 1
                self.browseActions.alpha = 1
            }
        } else if animated, changed {
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: change)
        } else { UIView.performWithoutAnimation(change) }
    }

    private func updateChromeVisibility() {
        let showSearch = !chromeHiddenForTransition && !searchFolded && !folding
        let showBrowse = !chromeHiddenForTransition && searchFolded
        searchChrome.alpha = showSearch ? 1 : 0
        searchChrome.isUserInteractionEnabled = showSearch
        searchChrome.accessibilityElementsHidden = !showSearch
        browseActions.isHidden = !searchFolded
        browseActions.alpha = (!chromeHiddenForTransition && searchFolded) ? 1 : 0
        browseChrome.alpha = showBrowse ? 1 : 0
        browseChrome.isUserInteractionEnabled = showBrowse
        browseChrome.accessibilityElementsHidden = !showBrowse
    }

    func hideActionsDuringTransition(_ hidden: Bool) {
        chromeHiddenForTransition = hidden
        UIView.animate(withDuration: hidden ? 0.12 : 0.2,
                       delay: hidden ? 0 : 0.03,
                       options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut]) {
            self.updateChromeVisibility()
        }
    }

    func setSidebarTransitioning(_ transitioning: Bool) {
        guard isViewLoaded else { return }
        // UIKit can reserve space for the incoming tab bar before the sidebar header is gone.
        // Keep the grid's top inset until the new header and safe area are laid out.
        sidebarTransitionTopInset = transitioning ? collectionView.contentInset.top : nil
        updateChromeVisibility()
        view.setNeedsLayout()
    }

    private func captureScrollAnchor() -> (ip: IndexPath, screenOffset: CGFloat)? {
        guard isViewLoaded, let cv = collectionView, !restingAtTop else { return nil }
        let topY = cv.contentOffset.y + cv.adjustedContentInset.top
        return cv.visibleCells
            .compactMap { cell -> (IndexPath, CGRect)? in
                guard let ip = cv.indexPath(for: cell), cell.frame.maxY > topY else { return nil }
                return (ip, cell.frame)
            }
            .min { $0.1.minY < $1.1.minY }
            .map { ip, frame in (ip, frame.minY - cv.contentOffset.y) }
    }

    /// Prepares the collection view for a sidebar collapse BEFORE `animator.addAnimations`:
    /// computes the target layout at the new left inset, moves `contentOffset` to the anchor card's
    /// new Y without animation, and shifts currently visible cells by the exact same `(dx, dy)` so
    /// visually nothing moves yet. The subsequent `animateSidebarTransition()` inside UIKit's
    /// animation block then glides visible cards directly into their new columns with zero vertical
    /// drift and zero intermediate cell dequeuing.
    func prepareSidebarTransition(leftInset: CGFloat) {
        guard isViewLoaded, let cv = collectionView else { return }
        let anchor = captureScrollAnchor()
        let oldOffset = cv.contentOffset
        UIView.performWithoutAnimation {
            let inheritedLeft = max(0, view.safeAreaInsets.left - additionalSafeAreaInsets.left)
            if abs(additionalSafeAreaInsets.left - leftInset) > 0.5 {
                additionalSafeAreaInsets.left = leftInset
            }
            let targetInsetLeft = inheritedLeft + leftInset
            updatingInsets = true
            var insets = cv.contentInset
            insets.left = targetInsetLeft
            cv.contentInset = insets
            cv.verticalScrollIndicatorInsets = insets
            let targetY = masonry.prepareAnchored(
                anchor: anchor,
                restingAtTop: restingAtTop
            )
            let newOffset = CGPoint(x: -cv.adjustedContentInset.left, y: targetY)
            let dx = newOffset.x - oldOffset.x
            let dy = newOffset.y - oldOffset.y
            if abs(dx) > 0.5 || abs(dy) > 0.5 {
                cv.setContentOffset(newOffset, animated: false)
                for cell in cv.visibleCells {
                    cell.frame = cell.frame.offsetBy(dx: dx, dy: dy)
                }
            }
            updatingInsets = false
        }
    }

    /// Runs inside `animator.addAnimations` after `prepareSidebarTransition`: lays out the already-
    /// anchored collection view so cards glide smoothly into the new columns.
    func animateSidebarTransition() {
        guard isViewLoaded, let cv = collectionView else { return }
        view.layoutIfNeeded()
        cv.layoutIfNeeded()
    }

    /// Re-lays out the view and cards without animation while keeping the topmost visible card
    /// anchored at its exact screen Y (used on sidebar completion and background height refinement).
    func relayoutPreservingAnchor() {
        guard isViewLoaded, let cv = collectionView else { return }
        let anchor = captureScrollAnchor()
        UIView.performWithoutAnimation {
            updatingInsets = true
            view.layoutIfNeeded()
            let targetY = masonry.prepareAnchored(
                anchor: anchor,
                restingAtTop: restingAtTop
            )
            let newOffset = CGPoint(x: -cv.adjustedContentInset.left, y: targetY)
            if abs(cv.contentOffset.x - newOffset.x) > 0.5 || abs(cv.contentOffset.y - newOffset.y) > 0.5 {
                cv.setContentOffset(newOffset, animated: false)
            }
            cv.layoutIfNeeded()
            updatingInsets = false
        }
    }

    private func updateSortButtons() {
        let on = LibraryPrefs.feedByAdded
        var config: UIButton.Configuration = on ? .filled() : .plain()
        config.image = UIImage(systemName: "clock")
        config.preferredSymbolConfigurationForImage = .init(pointSize: 17, weight: .medium)
        config.cornerStyle = .capsule
        if on {
            config.baseBackgroundColor = .tintColor
            config.baseForegroundColor = .white
        } else {
            config.baseForegroundColor = .label
        }
        browseSortButton.configuration = config
        browseSortButton.isSelected = on
    }

    #if DEBUG
    func debugFocusSearch() { if searchFolded { unfoldSearch() } else { searchField.becomeFirstResponder() } }

    func debugOpenMedia(video: Bool) -> Bool {
        guard presentedViewController == nil, !showingMediaViewer else { return false }
        for cell in collectionView.visibleCells.compactMap({ $0 as? FeedCell }) {
            if let item = cell.currentItem, (item.kind == .video) == video {
                feedCell(cell, didTapPage: 0)
                return true
            }
        }
        // Fallback: open first entry matching kind via cell 0 if available
        if let cell = collectionView.visibleCells.first as? FeedCell {
            feedCell(cell, didTapPage: 0)
            return true
        }
        return false
    }

    struct DebugChromeSnapshot {
        let isLandscape: Bool
        let modalOpen: Bool
        let browseActionsInWindow: CGRect
        let browseActionsHidden: Bool
        let browseActionsAlpha: CGFloat
        let browseChromeAlpha: CGFloat
        /// Where the buttons should be: the host's right margin, and their top below the safe area.
        let actionsRightInWindow: CGFloat
        let actionsTop: CGFloat
        let safeAreaInWindow: CGRect
        let windowSize: CGSize
        let contentInsetTop: CGFloat
        let visibleCellCount: Int
    }

    func debugChromeSnapshot() -> DebugChromeSnapshot {
        let win = view.window
        let actionsRect = browseActions.superview?.convert(browseActions.frame, to: win) ?? .zero
        let margin = actionsHost.map { $0.convert($0.layoutMarginsGuide.layoutFrame, to: win).maxX } ?? actionsRect.maxX
        let safeRect = win?.safeAreaLayoutGuide.layoutFrame ?? .zero
        let winSize = win?.bounds.size ?? view.bounds.size
        return DebugChromeSnapshot(
            isLandscape: winSize.width > winSize.height,
            modalOpen: showingMediaViewer || presentedViewController != nil,
            browseActionsInWindow: actionsRect,
            browseActionsHidden: browseActions.isHidden,
            browseActionsAlpha: browseActions.alpha,
            browseChromeAlpha: browseChrome.alpha,
            actionsRightInWindow: margin,
            actionsTop: actionMetrics.top,
            safeAreaInWindow: safeRect,
            windowSize: winSize,
            contentInsetTop: collectionView?.contentInset.top ?? 0,
            visibleCellCount: collectionView?.visibleCells.count ?? 0
        )
    }
    #endif

    private func layoutSearchChrome() {
        let safe = cornerGuide.layoutFrame
        browseChrome.frame = CGRect(x: safe.minX + 10, y: view.safeAreaInsets.top + 6,
                                    width: max(0, safe.width - 20), height: 56)
        // (while the field shrinks away it has a transform: its frame is left alone)
        searchChrome.frame = morphFrame ?? browseChrome.frame
        suggestions.frame = view.bounds
    }

    // MARK: Layout

    /// Card heights by entry (measuring post text is the costly part of laying out the grid).
    private let cardHeights = CardHeightCache()
    private let sizesWatcher = MediaSizesWatcher()
    private var cardPages = CardPages()
    private let masonry = FeedMasonryLayout()
    private var heightRefineTask: Task<Void, Never>?
    private var heightRefineGen = 0

    private func captionSizeKey(_ traits: UITraitCollection) -> String {
        traits.preferredContentSizeCategory.rawValue + (traits[CompactCardsTrait.self] ? "#compact" : "")
    }

    private func captionCacheKey(_ e: [FeedItem]) -> String {
        entryKey(e) + "#\(e.first?.cardContentKey ?? 0)"
    }

    /// Computes exact caption heights for uncached text-bearing entries off the main thread so
    /// sidebar toggles and column-count changes never stall the UI in large libraries.
    private func scheduleBackgroundHeightRefinement(width w: CGFloat) {
        guard isViewLoaded, w > 0, !entries.isEmpty else { return }
        let traits = collectionView.traitCollection
        let sizeKey = captionSizeKey(traits)
        cardHeights.prepare(width: w, sizeKey: sizeKey)
        let est = CardLayout.Estimator.of(traits)

        struct PendingItem: Sendable {
            let key: String
            let hasAuthor: Bool
            let text: String?
            let hasLink: Bool
        }
        var pending: [PendingItem] = []
        pending.reserveCapacity(min(entries.count, 1024))
        for e in entries {
            let cacheKey = captionCacheKey(e)
            if cardHeights.cached(cacheKey) != nil { continue }
            let first = e.first
            let hasAuthor = first.map { $0.isLoose || $0.authorName != nil || $0.screenName != nil } ?? false
            let hasLink = first?.url != nil
            let text = first?.text
            if text == nil || text!.isEmpty {
                // No post text: estimated height is already 100% exact.
                let h = est.estimatedCaptionHeight(item: first, width: w)
                _ = cardHeights.height(cacheKey) { h }
            } else {
                pending.append(PendingItem(key: cacheKey, hasAuthor: hasAuthor, text: text, hasLink: hasLink))
            }
        }
        guard !pending.isEmpty else { return }

        heightRefineTask?.cancel()
        heightRefineGen += 1
        let gen = heightRefineGen
        let snapshotCount = entries.count
        heightRefineTask = Task.detached(priority: .userInitiated) { [weak self] in
            var computed: [(String, CGFloat)] = []
            computed.reserveCapacity(pending.count)
            for item in pending {
                if Task.isCancelled { return }
                let h = est.exactCaptionHeight(hasAuthor: item.hasAuthor, text: item.text, hasLink: item.hasLink, width: w)
                computed.append((item.key, h))
            }
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, self.heightRefineGen == gen else { return }
                self.cardHeights.store(computed, width: w, sizeKey: sizeKey)
                guard self.entries.count == snapshotCount,
                      abs(self.masonry.currentColumnWidth - w) < 0.5,
                      self.captionSizeKey(self.collectionView.traitCollection) == sizeKey,
                      !self.collectionView.isTracking,
                      !self.collectionView.isDecelerating
                else { return }
                self.masonry.invalidateHeights()
                self.relayoutPreservingAnchor()
            }
        }
    }

    private func buildCollection() {
        let layout = masonry
        layout.height = { [weak self] i, w in
            guard let self, i < self.entries.count else { return w * 1.25 }
            let e = self.entries[i]
            // the cards' own traits (smaller on a phone in two columns: `updateCompactCards`)
            let traits = self.collectionView.traitCollection
            self.cardHeights.prepare(width: w, sizeKey: self.captionSizeKey(traits))
            let key = self.entryKey(e)
            let caption = self.cardHeights.height(self.captionCacheKey(e)) { CardLayout(item: e.first, width: w, traits: traits).captionHeight }
            return caption + cardMediaHeight(e, width: w, position: CGFloat(self.cardPages.page(of: key, count: e.count)))
        }
        // Hoists trait/estimator/cache bucket lookup once per prepare() pass instead of per card.
        layout.makeFastSizer = { [weak self] w in
            guard let self else { return { _ in (w * 1.25, true) } }
            let traits = self.collectionView.traitCollection
            let sizeKey = self.captionSizeKey(traits)
            self.cardHeights.prepare(width: w, sizeKey: sizeKey)
            let est = CardLayout.Estimator.of(traits)
            return { [weak self] i in
                guard let self, i < self.entries.count else { return (w * 1.25, true) }
                let e = self.entries[i]
                let key = self.entryKey(e)
                let cacheKey = self.captionCacheKey(e)
                let media = cardMediaHeight(e, width: w, position: CGFloat(self.cardPages.page(of: key, count: e.count)))
                if let cached = self.cardHeights.cached(cacheKey) {
                    return (cached + media, true)
                }
                let h = est.estimatedCaptionHeight(item: e.first, width: w)
                let hasText = !(e.first?.text ?? "").isEmpty
                if !hasText {
                    _ = self.cardHeights.height(cacheKey) { h }
                    return (h + media, true)
                }
                return (h + media, false)
            }
        }
        layout.onApproximatePlan = { [weak self] w in
            self?.scheduleBackgroundHeightRefinement(width: w)
        }
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.accessibilityIdentifier = "browseCards"
        collectionView.backgroundColor = .clear
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.automaticallyAdjustsScrollIndicatorInsets = false
        if #available(iOS 26.0, *) { collectionView.topEdgeEffect.isHidden = true }
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.keyboardDismissMode = .onDrag
        collectionView.register(FeedCell.self, forCellWithReuseIdentifier: FeedCell.reuseID)
        collectionView.register(FeedEndView.self, forSupplementaryViewOfKind: FeedEndView.kind, withReuseIdentifier: FeedEndView.kind)
        collectionView.prefetchDataSource = self
        updateShuffleControl()
        view.addSubview(collectionView)

        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            // the middle of the screen: the safe area's top moves as the tab bar, the sidebar and
            // the folded search take turns, and the text would jump with it
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, multiplier: 0.8),
        ])
    }

    @discardableResult
    private func glass(_ host: UIView, corner: CGFloat) -> UIView {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) { effect = UIGlassEffect() } else { effect = UIBlurEffect(style: .systemChromeMaterial) }
        let v = UIVisualEffectView(effect: effect)
        v.layer.cornerRadius = corner
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        v.translatesAutoresizingMaskIntoConstraints = false
        host.insertSubview(v, at: 0)
        NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: host.topAnchor), v.bottomAnchor.constraint(equalTo: host.bottomAnchor),
                                     v.leadingAnchor.constraint(equalTo: host.leadingAnchor), v.trailingAnchor.constraint(equalTo: host.trailingAnchor)])
        return v
    }

    private func buildHeader() {
        glass(header, corner: 26)
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(searchChrome)
        searchChrome.addSubview(header)

        searchField.returnKeyType = .search
        searchField.autocapitalizationType = .none
        searchField.autocorrectionType = .no
        searchField.delegate = self
        searchField.accessibilityIdentifier = "search"
        searchField.allowsDeletingTokens = true
        // the search tab's page: the field's own clear button is its only ×, shown whenever
        // there is something to clear
        if role == .search { searchField.clearButtonMode = .always }
        // one box only: the glass bar is the field's frame (the field's own rounded background
        // inside it looked like a second box)
        searchField.borderStyle = .none
        searchField.backgroundColor = .clear
        searchField.addTarget(self, action: #selector(searchTextChanged), for: .editingChanged)

        var xc: UIButton.Configuration
        if #available(iOS 26.0, *) { xc = .glass() } else { xc = .gray() }
        xc.image = UIImage(systemName: "xmark")
        xc.preferredSymbolConfigurationForImage = .init(pointSize: 17, weight: .medium)
        xc.cornerStyle = .capsule
        xc.baseForegroundColor = .label
        exitButton.configuration = xc
        exitButton.accessibilityIdentifier = "searchExit"
        exitButton.accessibilityLabel = L("search.exit")
        exitButton.addAction(UIAction { [weak self] _ in self?.clearSearch() }, for: .touchUpInside)
        exitButton.isHidden = true
        exitButton.alpha = 0
        exitButton.translatesAutoresizingMaskIntoConstraints = false
        searchChrome.addSubview(exitButton)

        var ec: UIButton.Configuration
        if #available(iOS 26.0, *) { ec = .glass() } else { ec = .gray() }
        ec.image = UIImage(systemName: "square.and.arrow.up")
        ec.preferredSymbolConfigurationForImage = .init(pointSize: 17, weight: .medium)
        ec.cornerStyle = .capsule
        ec.baseForegroundColor = .label
        exportButton.configuration = ec
        exportButton.accessibilityIdentifier = "searchExport"
        exportButton.accessibilityLabel = L("search.export")
        exportButton.addAction(UIAction { [weak self] _ in self?.showExport() }, for: .touchUpInside)
        exportButton.isHidden = true
        exportButton.alpha = 0
        exportButton.translatesAutoresizingMaskIntoConstraints = false
        searchChrome.addSubview(exportButton)

        searchRow.addArrangedSubview(searchField)
        searchRow.spacing = 6
        searchRow.alignment = .center

        let stack = UIStackView(arrangedSubviews: [searchRow])
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(stack)

        headerTrailing = header.trailingAnchor.constraint(equalTo: searchChrome.trailingAnchor)
        headerBesideExit = header.trailingAnchor.constraint(equalTo: exitButton.leadingAnchor, constant: -8)
        headerBesideExport = header.trailingAnchor.constraint(equalTo: exportButton.leadingAnchor, constant: -8)
        exportBesideExit = exportButton.trailingAnchor.constraint(equalTo: exitButton.leadingAnchor, constant: -8)
        exportAtEdge = exportButton.trailingAnchor.constraint(equalTo: searchChrome.trailingAnchor)
        exportAtEdge.isActive = true
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: searchChrome.topAnchor),
            header.leadingAnchor.constraint(equalTo: searchChrome.leadingAnchor),
            headerTrailing,
            exitButton.trailingAnchor.constraint(equalTo: searchChrome.trailingAnchor),
            exitButton.centerYAnchor.constraint(equalTo: searchRow.centerYAnchor),
            exitButton.widthAnchor.constraint(equalToConstant: 52), exitButton.heightAnchor.constraint(equalToConstant: 52),
            exportButton.centerYAnchor.constraint(equalTo: searchRow.centerYAnchor),
            exportButton.widthAnchor.constraint(equalToConstant: 52), exportButton.heightAnchor.constraint(equalToConstant: 52),
            stack.topAnchor.constraint(equalTo: header.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -8),
            searchField.heightAnchor.constraint(equalToConstant: 40),
        ])

        // the list under the field while searching: it covers 浏览 (the field floats
        // above it) and ends at the keyboard
        suggestions.isHidden = true
        suggestions.alpha = 0
        view.addSubview(suggestions)
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        // an invisible view on the keyboard's top edge: the keyboard moving lays the view out
        // again, which updates where the list's rows end
        let probe = UIView()
        probe.isUserInteractionEnabled = false
        probe.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(probe)
        NSLayoutConstraint.activate([probe.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
                                     probe.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                                     probe.widthAnchor.constraint(equalToConstant: 1), probe.heightAnchor.constraint(equalToConstant: 1)])
        searchChrome.superview?.bringSubviewToFront(searchChrome)
        searchChrome.bringSubviewToFront(exitButton)
        searchChrome.bringSubviewToFront(exportButton)
        updatePlaceholder()
    }

    /// Where 浏览's two buttons sit on the tab bar's row, measured from the system's floating
    /// tab bar (`TabletRootController.tabBarMetrics`): its top below the safe area, its height,
    /// and the size of one of its items. The capsule matches the bar; each button an item.
    struct ActionMetrics: Equatable {
        var top: CGFloat
        var height: CGFloat
        var item: CGSize
        /// Before the bar has been seen (the sidebar shown from the start): a navigation bar's.
        /// A phone, which has no bar up there to match, gets them at 80 % of that (an iPad's are left
        /// as they are: in the wide layout they are the tab bar's own, `TabletRootController.tabBarMetrics`).
        static var fallback: ActionMetrics {
            let bar = UINavigationBar().sizeThatFits(CGSize(width: 1000, height: 1000)).height
            let k: CGFloat = FeedViewController.phone ? FeedViewController.phoneScale : 1
            return ActionMetrics(top: 0, height: (bar * k).rounded(), item: CGSize(width: (bar * k).rounded(), height: ((bar - 8) * k).rounded()))
        }
    }

    fileprivate static var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    /// 浏览's buttons on a phone: 80 % of the size they have elsewhere.
    fileprivate static let phoneScale: CGFloat = 0.8

    func setActionMetrics(_ m: ActionMetrics) {
        guard isViewLoaded, m != actionMetrics else { return }
        actionMetrics = m
        applyActionMetrics()
        view.setNeedsLayout()
    }

    private func applyActionMetrics() {
        let m = actionMetrics
        let inset = max(0, (m.height - m.item.height) / 2)
        pillHeight.constant = m.height
        for c in pillInsets { c.constant = c.firstAttribute == .top || c.firstAttribute == .leading ? inset : -inset }
        for c in pillButtonSizes { c.constant = c.firstAttribute == .width ? m.item.width : m.item.height }
        pillGlass?.layer.cornerRadius = m.height / 2
        actionsHostConstraints.first { $0.firstAttribute == .top }?.constant = m.top
    }

    private func buildBrowseChrome() {
        view.addSubview(browseChrome)
        pillGlass = glass(browsePill, corner: actionMetrics.height / 2)
        browsePill.translatesAutoresizingMaskIntoConstraints = false
        for (button, symbol, label, identifier) in [
            (browseDownloadButton, "arrow.down", L("common.downloadPosts"), "quickDownload"),
            (browseSortButton, "clock", L("feed.sortByAdded"), "sortByAdded"),
        ] {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(systemName: symbol)
            config.preferredSymbolConfigurationForImage = .init(pointSize: 17 * (Self.phone ? Self.phoneScale : 1), weight: .medium)
            config.cornerStyle = .capsule
            config.baseForegroundColor = .label
            button.configuration = config
            button.accessibilityLabel = label
            button.accessibilityIdentifier = identifier
            pillButtonSizes += [button.widthAnchor.constraint(equalToConstant: actionMetrics.item.width),
                                button.heightAnchor.constraint(equalToConstant: actionMetrics.item.height)]
        }
        NSLayoutConstraint.activate(pillButtonSizes)
        var searchConfig: UIButton.Configuration
        if #available(iOS 26.0, *) { searchConfig = .glass() } else { searchConfig = .gray() }
        searchConfig.image = UIImage(systemName: "magnifyingglass")
        if Self.phone { searchConfig.preferredSymbolConfigurationForImage = .init(pointSize: 17 * Self.phoneScale, weight: .medium) }
        searchConfig.cornerStyle = .capsule
        searchConfig.baseForegroundColor = .label
        browseSearchButton.configuration = searchConfig
        browseSearchButton.accessibilityLabel = L("search.placeholder")
        browseSearchButton.accessibilityIdentifier = "searchButton"
        browseDownloadButton.addAction(UIAction { [weak self] _ in self?.showQuickDownload() }, for: .touchUpInside)
        browseSortButton.tintAdjustmentMode = .normal
        browseSortButton.addAction(UIAction { [weak self] _ in self?.setByAdded(!LibraryPrefs.feedByAdded) }, for: .touchUpInside)
        browseSearchButton.addAction(UIAction { [weak self] _ in self?.unfoldSearch() }, for: .touchUpInside)
        browseSearchButton.isHidden = searchElsewhere
        updateSortButtons()
        let pillRow = UIStackView(arrangedSubviews: [browseDownloadButton, browseSortButton])
        pillRow.spacing = 0     // side by side, as the tab bar's items are
        pillRow.alignment = .center
        pillRow.translatesAutoresizingMaskIntoConstraints = false
        browsePill.addSubview(pillRow)
        pillHeight = browsePill.heightAnchor.constraint(equalToConstant: actionMetrics.height)
        pillInsets = [pillRow.topAnchor.constraint(equalTo: browsePill.topAnchor), pillRow.bottomAnchor.constraint(equalTo: browsePill.bottomAnchor),
                      pillRow.leadingAnchor.constraint(equalTo: browsePill.leadingAnchor), pillRow.trailingAnchor.constraint(equalTo: browsePill.trailingAnchor)]
        NSLayoutConstraint.activate([pillHeight] + pillInsets)
        applyActionMetrics()
        browseActions.spacing = 8
        browseActions.alignment = .center
        browseActions.addArrangedSubview(browsePill)
        browseActions.addArrangedSubview(browseSearchButton)
        // the magnifier: a round button as tall as the capsule beside it
        NSLayoutConstraint.activate([
            browseSearchButton.heightAnchor.constraint(equalTo: browsePill.heightAnchor),
            browseSearchButton.widthAnchor.constraint(equalTo: browseSearchButton.heightAnchor),
        ])
        let row = browseRow
        // no title: the buttons float over the cards on their own, nothing frosted under them
        [UIView(), browseActions].forEach(row.addArrangedSubview)
        row.spacing = 8
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        browseChrome.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: browseChrome.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: browseChrome.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: browseChrome.centerYAnchor),
        ])
    }

    /// 浏览's buttons on the tab bar's row of the wide layout (`host`: the tab bar controller's
    /// view, over every page), or back in 浏览's own row beside its title.
    func hostActions(in host: UIView?) {
        guard host !== actionsHost || (host != nil && (browseActions.superview !== host || actionsHostConstraints.contains { !$0.isActive })) else { return }
        NSLayoutConstraint.deactivate(actionsHostConstraints)
        actionsHostConstraints = []
        browseActions.removeFromSuperview()
        actionsHost = host
        if let host {
            host.addSubview(browseActions)
            browseActions.translatesAutoresizingMaskIntoConstraints = false
            // Pinned to the host's own guides (never the window's): UIKit takes the host out of
            // the window during a full-screen presentation, which would drop such a constraint.
            actionsHostConstraints = [
                browseActions.trailingAnchor.constraint(equalTo: host.layoutMarginsGuide.trailingAnchor),
                browseActions.topAnchor.constraint(equalTo: host.safeAreaLayoutGuide.topAnchor, constant: actionMetrics.top),
            ]
            NSLayoutConstraint.activate(actionsHostConstraints)
        } else {
            browseRow.addArrangedSubview(browseActions)
        }
        syncSearchFold(animated: false, layoutChanged: true)
    }

    /// A phone upright in two columns (设置 › 浏览页卡片数量 › 多): the cards' text two content
    /// sizes smaller and their tags smaller too, so the text does not crowd the media.
    private var compactCardsBase: UIContentSizeCategory?
    private func updateCompactCards() {
        guard let cv = collectionView else { return }
        let compact = UIDevice.current.userInterfaceIdiom == .phone && LibraryPrefs.phoneTwoColumns && view.bounds.width <= view.bounds.height
        let base = traitCollection.preferredContentSizeCategory
        guard compact != cv.traitCollection[CompactCardsTrait.self] || (compact && base != compactCardsBase) else { return }
        compactCardsBase = compact ? base : nil
        if compact {
            let order: [UIContentSizeCategory] = [.extraSmall, .small, .medium, .large, .extraLarge, .extraExtraLarge, .extraExtraExtraLarge,
                                                  .accessibilityMedium, .accessibilityLarge, .accessibilityExtraLarge, .accessibilityExtraExtraLarge, .accessibilityExtraExtraExtraLarge]
            let i = order.firstIndex(of: base) ?? 3
            cv.traitOverrides.preferredContentSizeCategory = order[max(0, i - 2)]
            cv.traitOverrides[CompactCardsTrait.self] = true
        } else {
            cv.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            cv.traitOverrides.remove(CompactCardsTrait.self)
        }
        masonry.invalidateHeights()
        cv.reloadData()
    }

    /// A rail or sidebar came over the side, or the window turned: the cards fit the new room.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        masonry.invalidateLayout()
    }

    /// Another place brings 浏览 to the front (a tag chosen on the tags page…).
    var onShowBrowse: (() -> Void)?

    /// Pulled down at the top: a new random order. Not while sorted by date, where there is
    /// nothing to shuffle.
    private func updateShuffleControl() {
        if LibraryPrefs.feedByAdded || role == .search {
            collectionView.refreshControl = nil
        } else if collectionView.refreshControl == nil {
            let c = UIRefreshControl()
            c.accessibilityLabel = L("feed.reshuffle")
            c.accessibilityIdentifier = "pullToShuffle"
            c.addTarget(self, action: #selector(pulledToShuffle), for: .valueChanged)
            collectionView.refreshControl = c
        }
    }

    @objc private func pulledToShuffle() {
        reshuffle()
        collectionView.refreshControl?.endRefreshing()
    }

    /// A media to show in 浏览 once the next result is on screen (`reveal`).
    private var pendingReveal: FeedItem?

    /// "在浏览中查看帖子" from a grid: back to 浏览 with the card of that media's post on screen,
    /// turned to that media, and briefly marked. When the search or a filter hides it, they are
    /// cleared first (the browse order stays as it was).
    func reveal(_ item: FeedItem) {
        onShowBrowse?()
        if allItems.contains(where: { $0.mediaId == item.mediaId }) { return scrollTo(item) }
        pendingReveal = item
        searchField.tokens = []
        searchField.text = nil
        query = TokenQuery()
        updateSearchIcon()
        updateExitButton()
        reload()
    }

    /// Puts the card of `item` in the middle of the screen, on its page, and marks it.
    private func scrollTo(_ item: FeedItem) {
        guard let i = entries.firstIndex(where: { $0.contains { $0.mediaId == item.mediaId } }), sectionCount > 0 else {
            toast.show(L("feed.reveal.notFound"))
            return
        }
        let ip = IndexPath(item: i, section: 0)
        collectionView.layoutIfNeeded()
        collectionView.scrollToItem(at: ip, at: .centeredVertically, animated: false)
        collectionView.layoutIfNeeded()
        DispatchQueue.main.async {
            guard let cell = self.collectionView.cellForItem(at: ip) as? FeedCell else { return }
            if let page = cell.items.firstIndex(where: { $0.mediaId == item.mediaId }) { cell.show(page: page) }
            cell.flash()
            self.updateInlinePlayback()
        }
    }

    /// "在浏览中查看" from the folders: back to 浏览, searching for what that place shows.
    func showInBrowse(_ f: FeedFilter) {
        onShowBrowse?()
        search(f, replacing: true)
    }

    /// A filter (only this author, this tag, this folder, the recent posts…) is a search: its
    /// capsules go into the field ("名字 用户", "标签名 标签", "文件夹 名字"), after what is
    /// searched already, or in its place. There are no other filters.
    private func search(_ f: FeedFilter, replacing: Bool = false) {
        if handOff({ $0.search(f, replacing: replacing) }) { return }
        let old = replacing ? [] : searchField.tokens.compactMap { $0.representedObject as? String }
        searchField.tokens = TokenQuery.adding(TokenQuery.keys(for: f), to: old).map(makeToken)
        if replacing { searchField.text = nil }
        applyTokens()
    }

    // MARK: Data

    var reloadGeneration = 0
    /// The generation of the result on screen (an export waits for the latest search).
    var shownGeneration = -1

    private let reloadWork = LatestWork()

    func reload(keepPosition: Bool = false) {
        // every change of the search comes here: the bar folds or stays with what is searched
        if isViewLoaded { syncSearchFold(animated: true) }
        reloadGeneration += 1
        let gen = reloadGeneration
        let fields = query.searchFields
        var req = FeedRequest(terms: terms, scope: query.scope, newestFirst: LibraryPrefs.feedByAdded, fuzzy: fuzzy, fields: fields, filter: currentFilter, wholePosts: grouped)
        // a search that asks for something and its opposite finds nothing, without asking the core
        // the search tab's page shows cards only for a search (the suggestions before it)
        let contradictory = query.isContradictory || (role == .search && nothingAsked)
        let needsVectors = !contradictory && fuzzy && (fields.tags || fields.text || !fields.author) && !terms.isEmpty && ModelStore.shared.activeEmbedderId != nil && AIEngine.isSupported
        reloadWork.submit { [weak self] isCurrent in
            guard let self, isCurrent() else { return }
            if needsVectors, let q = await AIEngine.shared.queryVectors(req.terms) {
                req.termVectors = q.vectors
                req.embedModel = q.model
            }
            guard isCurrent() else { return }
            let items = contradictory ? [] : await Task.detached(priority: .userInitiated) { () -> [FeedItem] in
                do { return try Core.feed(req) } catch { AppLog.error("feed", "\(error)"); return [] }
            }.value
            guard gen == self.reloadGeneration else { return }
            self.shownGeneration = gen
            self.apply(items, keepPosition: keepPosition)
            #if DEBUG
            self.debugCheckCards()
            #endif
            self.sizesWatcher.watch(items) { [weak self] in self?.reload(keepPosition: true) }
            self.updateExitButton()
            if let r = self.pendingReveal {
                self.pendingReveal = nil
                DispatchQueue.main.async { self.scrollTo(r) }
            }
        }
    }

    /// What the search field's capsules ask for (the only filters there are).
    var currentFilter: FeedFilter { query.filter(over: FeedFilter()) }

    /// Where you were in the unfiltered feed before searching or filtering: restored when the
    /// search is closed (the order is stable, so the same position shows the same media).
    private var savedBrowse: CGPoint?
    private var lastUnfiltered = true
    var isUnfiltered: Bool { terms.isEmpty && currentFilter.isEmpty && !query.isContradictory }
    /// The search tab's page has no capsule to show results for (a condition alone, even one that
    /// narrows nothing such as "-用户", is a search; a folder still to be picked is not).
    var nothingAsked: Bool { searchKeys.allSatisfy { $0 == TokenQuery.pendingFolder || $0 == TokenQuery.minus + TokenQuery.pendingFolder } }

    private func apply(_ items: [FeedItem], keepPosition: Bool) {
        // a search closed from its results: the cards it showed fade into 浏览's
        if crossfadeNextResult, let snap = collectionView.snapshotView(afterScreenUpdates: false) {
            crossfadeNextResult = false
            snap.frame = collectionView.frame
            snap.isUserInteractionEnabled = false
            view.insertSubview(snap, aboveSubview: collectionView)
            UIView.animate(withDuration: 0.28, delay: 0.04, options: [.curveEaseInOut]) { snap.alpha = 0 } completion: { _ in snap.removeFromSuperview() }
        }
        crossfadeNextResult = false
        let nowUnfiltered = isUnfiltered
        // kept from the top of the cards: the space above them may differ when it comes back
        // (the iPad's search bar folds away once the search is closed)
        if lastUnfiltered && !nowUnfiltered { savedBrowse = CGPoint(x: 0, y: collectionView.contentOffset.y + collectionView.adjustedContentInset.top) }
        let restore = !lastUnfiltered && nowUnfiltered ? savedBrowse : nil
        if restore != nil { savedBrowse = nil }
        lastUnfiltered = nowUnfiltered
        let oldEntries = entries
        allItems = LibraryPrefs.feedByAdded ? items : order.apply(items)
        rebuildEntries()
        masonry.invalidateHeights()
        if keepPosition, restore == nil, incrementalUpdate(from: oldEntries) {
            emptyLabel.isHidden = !allItems.isEmpty
            DispatchQueue.main.async { self.updateInlinePlayback() }
            return
        }
        if let r = restore {
            updatingInsets = true
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            collectionView.setContentOffset(CGPoint(x: -collectionView.adjustedContentInset.left, y: r.y - collectionView.adjustedContentInset.top), animated: false)
            updatingInsets = false
            restingAtTop = r.y <= 1
            emptyLabel.isHidden = !allItems.isEmpty
            DispatchQueue.main.async { self.updateInlinePlayback() }
            return
        }
        let offset = collectionView.contentOffset
        updatingInsets = true
        collectionView.reloadData()
        if keepPosition {
            collectionView.layoutIfNeeded()
            collectionView.setContentOffset(offset, animated: false)
        } else {
            collectionView.setContentOffset(CGPoint(x: -collectionView.adjustedContentInset.left, y: -collectionView.adjustedContentInset.top), animated: false)
            restingAtTop = true
        }
        updatingInsets = false
        if allItems.isEmpty {
            emptyLabel.text = isUnfiltered ? L("feed.empty.library") : L("feed.empty.noMatch")
        }
        emptyLabel.isHidden = !allItems.isEmpty || (role == .search && nothingAsked)
        DispatchQueue.main.async { self.updateInlinePlayback() }
    }

    private func entryKey(_ e: [FeedItem]) -> String { (grouped ? e.first?.postId : e.first?.mediaId) ?? "" }

    /// After a change in the library (a delete, new tags, an AI result, a sync), updates the
    /// grid without reloading it: removed cards fade out, changed cards update in
    /// place, everything else stays as it is (no flash, no lost scroll position). Returns false
    /// when cards were added or reordered; the caller then reloads.
    private func incrementalUpdate(from old: [[FeedItem]]) -> Bool {
        guard !old.isEmpty, !entries.isEmpty, collectionView.numberOfSections == 1,
              collectionView.numberOfItems(inSection: 0) == old.count else { return false }
        let oldKeys = old.map(entryKey), newKeys = entries.map(entryKey)
        let keep = Set(newKeys), had = Set(oldKeys)
        // what stays keeps its order (a new order reloads); what came in (a sync, a download) is
        // inserted, so the cards already there are not loaded again: a reload made them all flash
        guard oldKeys.filter({ keep.contains($0) }) == newKeys.filter({ had.contains($0) }) else { return false }
        let removed = oldKeys.indices.filter { !keep.contains(oldKeys[$0]) }
        let added = newKeys.indices.filter { !had.contains(newKeys[$0]) }
        if !removed.isEmpty || !added.isEmpty {
            // The grid finishes any pending layout before a batch, asking for cells at their old
            // places: they have to get the old entries, or a card moves up showing the next one's.
            let fresh = entries
            entries = old
            collectionView.layoutIfNeeded()
            let batch = {
                self.collectionView.performBatchUpdates {
                    self.entries = fresh
                    self.collectionView.deleteItems(at: removed.map { IndexPath(item: $0, section: 0) })
                    self.collectionView.insertItems(at: added.map { IndexPath(item: $0, section: 0) })
                }
            }
            // a card taken away goes as before; cards coming in (a sync brings many) just appear
            if added.isEmpty { batch() } else { UIView.performWithoutAnimation(batch) }
        }
        // changed cards: refresh the visible ones in place
        let oldByKey = Dictionary(old.map { (entryKey($0), $0) }, uniquingKeysWith: { a, _ in a })
        let changed = collectionView.indexPathsForVisibleItems.filter { ip in
            ip.item < entries.count && oldByKey[entryKey(entries[ip.item])] != entries[ip.item]
        }
        for ip in changed { (collectionView.cellForItem(at: ip) as? FeedCell)?.refresh(entries[ip.item]) }
        return true
    }

    /// Single mode: one entry per media. Grouped: one entry per post, media in original order.
    private func rebuildEntries() {
        guard grouped else { entries = allItems.map { [$0] }; return }
        entries = LibraryPrefs.feedByAdded ? FeedOrder.postsInPlace(allItems) : order.posts(allItems)
    }

    private func entry(at ip: IndexPath) -> [FeedItem] { entries[ip.item % entries.count] }

    #if DEBUG
    /// The stress test of the buttons on top: every card on screen shows its own entry, and no
    /// entry is there twice. What is wrong goes to TL_FEED_CHECK (a file).
    private func debugCheckCards() {
        guard let path = ProcessInfo.processInfo.environment["TL_FEED_CHECK"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            var out: [String] = []
            let keys = self.entries.map(self.entryKey)
            if Set(keys).count != keys.count { out.append("entries repeat: \(keys.count) vs \(Set(keys).count)") }
            var shown: [String] = []
            for case let cell as FeedCell in self.collectionView.visibleCells {
                guard let ip = self.collectionView.indexPath(for: cell) else { out.append("cell without a place"); continue }
                let want = self.entries[ip.item].map(\.mediaId), have = cell.items.map(\.mediaId)
                if want != have { out.append("item \(ip.item) shows \(have.first?.prefix(6) ?? "-") wants \(want.first?.prefix(6) ?? "-")") }
                shown += have
            }
            if Set(shown).count != shown.count { out.append("twice on screen: \(shown.count) vs \(Set(shown).count)") }
            let line = "grouped=\(self.grouped) byAdded=\(LibraryPrefs.feedByAdded) cells=\(shown.count) " + (out.isEmpty ? "ok" : out.joined(separator: "; ")) + "\n"
            if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(Data(line.utf8)); h.closeFile() }
            else { try? line.write(toFile: path, atomically: false, encoding: .utf8) }
        }
    }
    #endif
    private var sectionCount: Int { entries.isEmpty ? 0 : 1 }

    /// The links typed into the quick download card; they stay when it closes without downloading.
    private let quickDownloadDraft = QuickDownloadDraft()

    /// The quick download button: a small popover for links, as on the Mac.
    /// 下载帖子 on the app's icon: whatever is open closes, back to 浏览, and the card.
    private func answerQuickDownloadRequest() {
        guard QuickDownloadRequest.take() else { return }
        let open = { [weak self] in
            guard let self else { return }
            (self.view.window?.rootViewController as? AdaptiveRootViewController)?.showBrowse()
            self.onShowBrowse?()
            self.exitSearch()
            self.showQuickDownload()
        }
        if let presented = view.window?.rootViewController?.presentedViewController { presented.dismiss(animated: false, completion: open) } else { open() }
    }

    private func showQuickDownload() {
        searchField.resignFirstResponder()
        // the width: a popover on a phone stays about 28 pt off each side, and cuts off what is wider
        let draft = quickDownloadDraft
        let host = UIHostingController(rootView: QuickDownloadPopover(draft: draft, width: min(380, view.bounds.width - 60), openSettings: { [weak self] in
            self?.dismiss(animated: true) { self?.openDownloads() }
        }, download: { [weak self] in
            guard let self else { return }
            if let failure = SettingsViewController.startLinks(draft.links) {
                let a = UIAlertController(title: failure.title, message: failure.message, preferredStyle: .alert)
                a.addAction(UIAlertAction(title: L("common.ok"), style: .default))
                self.presentedViewController?.present(a, animated: true)
            } else {
                draft.links = ""
                self.dismiss(animated: true)
            }
        }))
        host.modalPresentationStyle = .popover
        host.sizingOptions = .preferredContentSize
        // The system popover supplies one continuous glass surface, including its arrow.
        host.view.backgroundColor = .clear
        if let pop = host.popoverPresentationController {
            let anchor = searchFolded ? browseDownloadButton : searchChrome
            pop.sourceView = anchor
            pop.sourceRect = searchFolded ? anchor.bounds : CGRect(x: anchor.bounds.maxX - 22, y: 0, width: 22, height: anchor.bounds.height)
            pop.permittedArrowDirections = [.up, .down]
            pop.delegate = self
        }
        present(host, animated: true)
    }

    private func openDownloads() {
        let links = quickDownloadDraft.links
        quickDownloadDraft.links = ""
        if let onOpenDownloads {
            onOpenDownloads(links)
            return
        }
        let vc = SettingsViewController()
        vc.onLibraryChanged = { [weak self] in self?.reload(keepPosition: true) }
        let nav = UINavigationController(rootViewController: vc)
        vc.loadViewIfNeeded()
        vc.openDownloads(links: links)
        nav.modalPresentationStyle = .formSheet
        present(nav, animated: true)
    }

    private var pendingReload: DispatchWorkItem?

    @objc private func libraryChanged(_ n: Notification) {
        if n.object as AnyObject? === self { return }   // our own change, already applied
        pendingReload?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.presentedViewController == nil || self.presentedViewController is UINavigationController else { return }
            self.reload(keepPosition: true)
        }
        pendingReload = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    private func setByAdded(_ on: Bool) {
        LibraryPrefs.feedByAdded = on
        updateSortButtons()
        updateShuffleControl()
        savedBrowse = nil   // a new order: the old position means nothing
        reload()
    }

    /// 浏览 tapped twice on the tab bar, or pulled down at the top.
    func reshuffle() {
        guard !LibraryPrefs.feedByAdded else { return }
        order.reshuffle()
        savedBrowse = nil   // a new order: the old position means nothing
        reload()
    }

    // MARK: Collection

    func numberOfSections(in cv: UICollectionView) -> Int { sectionCount }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        entries.count
    }

    func collectionView(_ cv: UICollectionView, viewForSupplementaryElementOfKind kind: String, at ip: IndexPath) -> UICollectionReusableView {
        let v = cv.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: FeedEndView.kind, for: ip) as! FeedEndView
        v.configure(count: entries.count, grouped: grouped)
        return v
    }

    func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: FeedCell.reuseID, for: ip) as! FeedCell
        cell.delegate = self
        cell.highlight = query.marks
        let e = entry(at: ip)
        cell.startPage = cardPages.page(of: entryKey(e), count: e.count)
        cell.refresh(e)
        return cell
    }

    /// Decode upcoming images before their cards appear (same size the cells request).
    func collectionView(_ cv: UICollectionView, cancelPrefetchingForItemsAt ips: [IndexPath]) {
        let items = ips.filter { $0.section < sectionCount && $0.item < entries.count }.compactMap { entry(at: $0).first }
        MediaLoader.shared.cancelPrefetch(items, maxPixel: MediaPageView.pixelSize)
    }

    func collectionView(_ cv: UICollectionView, prefetchItemsAt ips: [IndexPath]) {
        guard !entries.isEmpty else { return }
        for ip in ips {
            let items = entry(at: ip)
            guard let first = items.first else { continue }
            MediaPageView.prefetch(first)
            let page = cardPages.page(of: entryKey(items), count: items.count)
            inline.prefetchFrame(for: items[page])
        }
    }

    /// A card came on screen: re-check which video plays (a short result list never scrolls,
    /// so scrolling alone would never start it).
    func collectionView(_ cv: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        if let page = (cell as? FeedCell)?.currentPageView, let item = page.item, item.kind == .video {
            page.showInlineStill(inline.frame(for: item.fileURL))
        }
        scheduleInlineUpdate()
    }

    /// Re-checks which video plays at most every 0.08 s, also while scrolling: a video starts
    /// as soon as it is (mostly) in view, not only once the scrolling stops. (A delay restarted
    /// by every scroll event only fired after the scrolling had settled.)
    private func scheduleInlineUpdate() {
        guard pendingInline == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            self?.pendingInline = nil
            self?.updateInlinePlayback()
        }
        pendingInline = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: w)
    }

    func collectionView(_ cv: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt ip: IndexPath) {
        inline.stop { $0.isDescendant(of: cell) }
    }

    /// The cards rest at their top (the user has not scrolled down): kept there when the space
    /// above them changes (the search bar folds or comes back, the tab bar's row changes).
    private var restingAtTop = true

    func scrollViewDidScroll(_ sv: UIScrollView) {
        guard sv === collectionView else { return }
        if !updatingInsets {
            restingAtTop = sv.contentOffset.y <= -sv.adjustedContentInset.top + 1
        }
        scheduleInlineUpdate()
    }

    func scrollViewDidScrollToTop(_ sv: UIScrollView) {
        guard sv === collectionView else { return }
        restingAtTop = true
    }

    func feedCellPageDidChange(_ cell: FeedCell) {
        cardPages.set(cell.page, for: entryKey(cell.items))
        if let page = cell.currentPageView, let item = page.item, item.kind == .video {
            page.showInlineStill(inline.frame(for: item.fileURL))
        }
        updateInlinePlayback()
    }

    func feedCell(_ cell: FeedCell, heightChangedTo height: CGFloat) {
        guard let ip = collectionView.indexPath(for: cell) else { return }
        // later passes move with the pass's height: what is on screen stays where it is
        let grown = masonry.resize(item: ip.item, height: height)
        if grown != 0, ip.section > 0 { collectionView.contentOffset.y += grown * CGFloat(ip.section) }
    }

    func feedCell(_ cell: FeedCell, didTapTag label: String) { addTerm(label) }
    func feedCellDidTapFavorite(_ cell: FeedCell) {
        guard !query.favorite else { return }
        var f = FeedFilter(); f.favoriteOnly = true
        search(f)
    }
    func feedCellDidTapRecent(_ cell: FeedCell) {
        guard !query.recent else { return }
        var f = FeedFilter(); f.recentOnly = true
        search(f)
    }

    /// Long-press menu of a tag chip.
    func feedCell(_ cell: FeedCell, menuForTag t: TagView, of item: FeedItem) -> UIMenu {
        UIMenu(title: t.label, children: tagActions(t, item: item))
    }

    /// Long-press menu of the favorite chip.
    func feedCell(_ cell: FeedCell, menuForFavoriteOf item: FeedItem) -> UIMenu {
        UIMenu(title: L("card.favoritePill"), children: [
            UIAction(title: L("common.unfavorite"), image: UIImage(systemName: "star.slash"), attributes: .destructive) { [weak self] _ in
                self?.setFavorite(false, for: item)
            },
        ])
    }

    func feedCell(_ cell: FeedCell, didTapPage index: Int) {
        if showingMediaViewer || presentedViewController != nil {
            if presentedViewController?.isBeingDismissed == true || showingMediaViewer {
                pendingViewerOpen = { [weak self, weak cell] in
                    guard let self, let cell else { return }
                    self.feedCell(cell, didTapPage: index)
                }
            }
            return
        }
        guard let item = cell.currentItem else { return }
        pendingViewerOpen = nil
        // a video goes on from where it was playing in the card: the full-screen player takes the
        // card's own player (one player for both: nothing starts again), and gives it back
        let lent = item.kind == .video ? cell.currentPageView.flatMap { inline.lend(for: $0, item: item) } : nil
        let giveBack: (AVPlayer) -> Void = { [weak self] p in self?.inline.giveBack(p) }
        // every media of the list, photos and videos alike, so swiping goes on into the next post
        // (found by the media itself: with posts not grouped, a post's media are separate entries)
        let all = entries.flatMap { $0 }
        let start = all.firstIndex { $0.mediaId == item.mediaId }
        let vc = PhotoViewController(items: start == nil ? cell.items : all, index: start ?? index,
                                     player: lent, giveBack: giveBack)
        vc.videoPosition = { [weak self] in self?.inline.position(for: $0.mediaId) ?? .zero }
        vc.saveVideoPosition = { [weak self] in self?.inline.savePosition($1, for: $0.mediaId) }
        weak var hiddenBrowsePageView: UIView?
        let setHiddenBrowseMedia: (String?) -> Void = { [weak self, weak cell] mediaId in
            hiddenBrowsePageView?.alpha = 1
            hiddenBrowsePageView = nil
            guard let self, let mediaId else { return }
            let visible = self.collectionView.visibleCells.compactMap { $0 as? FeedCell }
            let target = visible.first(where: { $0.currentItem?.mediaId == mediaId })?.currentPageView
                ?? (cell?.currentItem?.mediaId == mediaId ? cell?.currentPageView : nil)
            target?.alpha = 0
            hiddenBrowsePageView = target
        }
        vc.onEnteringPiP = { [weak self] in
            setHiddenBrowseMedia(nil)
            guard let self else { return }
            for case let c as FeedCell in self.collectionView.visibleCells {
                c.rebuildCurrentPageView()
            }
        }
        vc.onDismissed = { [weak self, weak vc] in
            setHiddenBrowseMedia(nil)
            guard let self else { return }
            self.showingMediaViewer = false
            if vc?.didMutate == true { self.reload(keepPosition: true) }
            if self.pendingViewerOpen != nil {
                self.flushPendingViewerOpen()
            } else {
                self.updateInlinePlayback()
            }
        }
        vc.setGridTransition(
            source: { [weak self, weak cell] media, space, scrollToVisible in
                guard let self else { return nil }
                let visible = self.collectionView.visibleCells.compactMap { $0 as? FeedCell }
                let live = visible.first(where: { $0.currentItem?.mediaId == media.mediaId })?.currentPageView
                let tapped = cell.flatMap { card -> MediaPageView? in
                    guard card.currentItem?.mediaId == item.mediaId, card.isDescendant(of: self.collectionView),
                          card.frame.intersects(self.collectionView.bounds), card.currentPageView?.window != nil else { return nil }
                    return card.currentPageView
                }
                guard let pageView = live ?? tapped, pageView.window != nil else { return nil }
                let img: UIImage?
                if !scrollToVisible {
                    let maxPx: CGFloat = media.kind == .video ? 1280 : 2048
                    img = MediaLoader.shared.loadSync(media, maxPixel: maxPx) ?? pageView.transitionImage
                } else {
                    img = MediaLoader.shared.anyCached(media, near: 2048) ?? pageView.transitionImage
                }
                let naturalSize = img?.size
                    ?? (media.width > 0 && media.height > 0 ? CGSize(width: media.width, height: media.height) : pageView.bounds.size)
                let fitted = AVMakeRect(aspectRatio: naturalSize, insideRect: pageView.bounds)
                guard !fitted.isEmpty else { return nil }
                // round only the media's corners that are the card's own (rounded) corners
                var corners: CACornerMask = []
                if let card = pageView.superviewOfCardContent {
                    let r = pageView.convert(fitted, to: card)
                    let b = card.bounds
                    let near: (CGFloat, CGFloat) -> Bool = { abs($0 - $1) < 1 }
                    if near(r.minX, b.minX), near(r.minY, b.minY) { corners.insert(.layerMinXMinYCorner) }
                    if near(r.maxX, b.maxX), near(r.minY, b.minY) { corners.insert(.layerMaxXMinYCorner) }
                    if near(r.minX, b.minX), near(r.maxY, b.maxY) { corners.insert(.layerMinXMaxYCorner) }
                    if near(r.maxX, b.maxX), near(r.maxY, b.maxY) { corners.insert(.layerMaxXMaxYCorner) }
                }
                return GridTileTransitionInfo(
                    mediaId: media.mediaId,
                    frame: pageView.convert(fitted, to: space),
                    cornerRadius: 22,
                    image: img,
                    corners: corners
                )
            },
            setHiddenMediaId: setHiddenBrowseMedia
        )
        showingMediaViewer = true
        detachInline()
        present(vc, animated: true)
    }

    /// Runs a queued viewer tap once UIKit finishes clearing `presentedViewController`
    /// (during `transitionCoordinator`'s completion block, `presentedViewController` is still non-nil).
    private func flushPendingViewerOpen(attempts: Int = 20) {
        guard let next = pendingViewerOpen else { return }
        if presentedViewController == nil && !showingMediaViewer {
            pendingViewerOpen = nil
            next()
            return
        }
        guard attempts > 0 else {
            pendingViewerOpen = nil
            updateInlinePlayback()
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingViewerOpen(attempts: attempts - 1)
        }
    }

    /// Plays every video page that is at least half in view, each with its own muted player.
    func updateInlinePlayback() {
        guard !showingMediaViewer, viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        let visible = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        var wanted: [InlineVideos<MediaPageView>.Card] = []
        for cell in collectionView.visibleCells.compactMap({ $0 as? FeedCell }) {
            guard let page = cell.currentPageView, let item = page.item, item.kind == .video else { continue }
            let f = page.convert(page.bounds, to: collectionView).intersection(visible)
            guard !f.isEmpty else { continue }
            let ratio = (f.width * f.height) / max(page.bounds.width * page.bounds.height, 1)
            wanted.append((page, item, ratio >= 0.5))
        }
        inline.show(wanted)
        // a player given back for a card no longer in view goes
        inline.dropReturned()
    }

    private func attachInline(_ target: MediaPageView, _ player: AVPlayer) {
        if let item = target.item { target.showInlineStill(inline.frame(for: item.fileURL)) }
        if let observation = attachInlineVideo(player, to: target.playerLayer) {
            readyObservations[ObjectIdentifier(target)] = observation
        }
        target.playBadge.isHidden = true
        target.accessibilityValue = L("feed.autoplaying")
    }

    /// A video stopped: its card's still frame shows again.
    private func detachedInline(_ id: ObjectIdentifier, _ page: MediaPageView?) {
        readyObservations[id] = nil
        guard let page else { return }
        page.playerLayer.player = nil
        page.showInlineStill(page.item.flatMap { inline.frame(for: $0.fileURL) })
        page.accessibilityValue = nil
    }

    /// Releases video decoders when the feed is covered or goes into the background.
    func detachInline() {
        inline.stopAll()
    }

    // MARK: Tag editing

    /// The long-press preview has the card's own rounded shape (the system's rectangle showed the
    /// background in the four corners).
    private func cardPreview(_ cv: UICollectionView, _ ip: IndexPath) -> UITargetedPreview? {
        guard let cell = cv.cellForItem(at: ip) else { return nil }
        let p = UIPreviewParameters()
        p.visiblePath = UIBezierPath(roundedRect: cell.contentView.bounds, cornerRadius: cell.contentView.layer.cornerRadius)
        p.backgroundColor = .clear
        return UITargetedPreview(view: cell.contentView, parameters: p)
    }
    func collectionView(_ cv: UICollectionView, contextMenuConfiguration config: UIContextMenuConfiguration, highlightPreviewForItemAt ip: IndexPath) -> UITargetedPreview? { cardPreview(cv, ip) }
    func collectionView(_ cv: UICollectionView, contextMenuConfiguration config: UIContextMenuConfiguration, dismissalPreviewForItemAt ip: IndexPath) -> UITargetedPreview? { cardPreview(cv, ip) }

    func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt ips: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard let ip = ips.first, let cell = cv.cellForItem(at: ip) as? FeedCell, let item = cell.currentItem else { return nil }
        // on the post text, a long press selects words (the text view's own gesture)
        if cell.isOnText(cv.convert(point, to: cell)) { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            guard let self else { return nil }
            var top: [UIMenuElement] = []
            if !item.isLoose, let key = item.authorKey {
                top.append(UIAction(title: L("card.menu.onlyAuthor", item.authorDisplay), image: UIImage(systemName: "person.crop.circle")) { _ in self.onlyAuthor(key) })
                if let sn = item.screenName, let u = URL(string: "https://x.com/\(sn)") {
                    top.append(UIAction(title: L("card.menu.openProfile", sn), image: UIImage(systemName: "arrow.up.right.square")) { _ in UIApplication.shared.open(u) })
                }
            }
            var tagging: [UIMenuElement] = [
                UIAction(title: L("card.menu.tagMedia"), image: UIImage(systemName: "tag")) { _ in self.showTagPicker(item, post: cell.items, wholePost: false) },
            ]
            if !item.isLoose {
                tagging.append(UIAction(title: L("card.menu.tagPost"), image: UIImage(systemName: "square.stack")) { _ in self.showTagPicker(item, post: cell.items, wholePost: true) })
            }
            let pending = item.tags.filter { $0.isAI && !$0.isUser }
            if !pending.isEmpty {
                tagging.append(UIAction(title: L("card.menu.approveAll"), image: UIImage(systemName: "checkmark.seal")) { _ in
                    pending.forEach { try? Core.addTag($0.label, to: item.mediaId) }
                    self.reload(keepPosition: true)
                })
            }
            let taggers = ModelStore.shared.taggerIds
            if !taggers.isEmpty {
                let ref = Core.MediaRef(mediaId: item.mediaId, path: item.path, kind: item.kind.rawValue, text: item.text)
                // one entry per model (built-in or external), the default starred
                let perModel: [UIMenuElement] = taggers.map { id in
                    UIMenu(title: ModelStore.shared.displayName(id), image: UIImage(systemName: id == ModelStore.shared.activeTaggerId ? "star.fill" : ExternalModels.isExternal(id) ? "network" : "cpu"), children: [
                        UIAction(title: L("card.menu.retagAdd"), image: UIImage(systemName: "plus.circle")) { _ in AutoTagger.shared.retag([ref], model: id, replaceOld: false) },
                        UIAction(title: L("card.menu.retagReplace"), image: UIImage(systemName: "arrow.triangle.2.circlepath")) { _ in AutoTagger.shared.retag([ref], model: id, replaceOld: true) },
                    ])
                }
                tagging.append(taggers.count == 1
                    ? UIMenu(title: L("card.menu.retag"), image: UIImage(systemName: "sparkles"), children: (perModel.first as? UIMenu)?.children ?? [])
                    : UIMenu(title: L("card.menu.retag"), image: UIImage(systemName: "sparkles"), children: perModel))
            }
            if !item.tags.isEmpty {
                tagging.append(UIAction(title: L("card.menu.sources"), image: UIImage(systemName: "info.circle")) { _ in self.showSources(item) })
            }
            let perTag: [UIMenuElement] = item.tags.map { t in
                UIMenu(title: t.label, image: UIImage(systemName: t.isAI ? (t.isUser ? "checkmark.seal.fill" : "sparkles") : "tag"), children: self.tagActions(t, item: item))
            }
            var folderItems: [UIMenuElement] = [self.folderAddMenu(title: L("common.addToFolder"), image: "folder.badge.plus", media: [item.mediaId])]
            folderItems.append(self.folderAddMenu(title: L("card.menu.postToFolder"), image: "folder.fill.badge.plus", posts: [item.postId]))
            let inFolders = Core.mediaFolders(item.mediaId)
            if !inFolders.isEmpty {
                folderItems.append(UIMenu(title: L("common.removeFromFolder"), image: UIImage(systemName: "folder.badge.minus"), children: inFolders.map { f in
                    UIMenu(title: f, image: UIImage(systemName: "folder"), children: [
                        UIAction(title: L("card.menu.removeMedia")) { _ in _ = try? Core.removeFromFolder(f, media: [item.mediaId]); NotificationCenter.default.post(name: .libraryChanged, object: nil); self.reload(keepPosition: true) },
                        UIAction(title: L("card.menu.removePost")) { _ in _ = try? Core.removeFromFolder(f, posts: [item.postId]); NotificationCenter.default.post(name: .libraryChanged, object: nil); self.reload(keepPosition: true) },
                    ])
                }))
            }
            let redownload = UIAction(title: item.bad == nil ? L("card.menu.redownload") : L("card.menu.redownloadBad"), image: UIImage(systemName: "arrow.clockwise.icloud"),
                                      attributes: [], state: .off) { _ in self.repair(item) }
            var delete: [UIMenuElement] = []
            if !item.tags.isEmpty {
                delete.append(UIMenu(title: L("card.menu.deleteTag"), image: UIImage(systemName: "tag.slash"), children: item.tags.map { t in
                    UIAction(title: t.label, image: UIImage(systemName: "minus.circle"), attributes: .destructive) { _ in self.deleteTag(t, from: item) }
                }))
            }
            delete.append(UIAction(title: L("card.menu.deleteMedia"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self.deleteMedia([item]) })
            delete.append(UIAction(title: L("card.menu.deletePost"), image: UIImage(systemName: "trash.square"), attributes: .destructive) { _ in
                self.deletePost(item) })
            var children: [UIMenuElement] = []
            if !top.isEmpty { children.append(UIMenu(title: "", options: .displayInline, children: top)) }
            let favAction = UIAction(title: item.isFavorite ? L("common.unfavorite") : L("common.favorite"),
                                     image: UIImage(systemName: item.isFavorite ? "star.slash" : "star.fill")) { _ in
                self.setFavorite(!item.isFavorite, for: item)
            }
            children.append(UIMenu(title: "", options: .displayInline, children: [favAction] + tagging))
            if !perTag.isEmpty { children.append(UIMenu(title: "", options: .displayInline, children: perTag)) }
            children.append(UIMenu(title: "", options: .displayInline, children: folderItems))
            if item.canRedownload { children.append(UIMenu(title: "", options: .displayInline, children: [redownload])) }
            children.append(UIMenu(title: "", options: .displayInline, children: delete))
            return UIMenu(children: children)
        })
    }

    /// Actions for one tag of one media (card menu and the tag chip's own long-press menu).
    private func tagActions(_ t: TagView, item: FeedItem) -> [UIMenuElement] {
        var acts: [UIMenuElement] = [
            UIAction(title: L("card.menu.onlyTag"), image: UIImage(systemName: "line.3.horizontal.decrease.circle")) { [weak self] _ in self?.onlyLabel(t.label) },
            UIAction(title: L("card.menu.searchTag"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in self?.addTerm(t.label) },
        ]
        if t.isAI && !t.isUser {
            acts.append(UIAction(title: L("card.menu.approve"), image: UIImage(systemName: "checkmark.seal")) { [weak self] _ in
                try? Core.addTag(t.label, to: item.mediaId); self?.reload(keepPosition: true)
            })
        }
        acts.append(UIAction(title: L("card.menu.renameTag"), image: UIImage(systemName: "pencil")) { [weak self] _ in self?.renameTag(t.label) })
        acts.append(UIAction(title: L("card.menu.deleteTag"), image: UIImage(systemName: "tag.slash"), attributes: .destructive) { [weak self] _ in self?.deleteTag(t, from: item) })
        return acts
    }

    // MARK: Folders

    /// Shows only one folder's media (nil = everything).
    func showFolder(_ name: String?) {
        guard let name else {
            if role == .browse && searchElsewhere { return }   // 浏览 has no search to clear
            searchField.tokens = searchField.tokens.filter { !(($0.representedObject as? String)?.hasPrefix("d:") ?? false) }
            return applyTokens()
        }
        var f = FeedFilter(); f.folder = name
        search(f)
    }

    /// "Add to folder" menu: existing folders plus a new one.
    private func folderAddMenu(title: String, image: String, media: [String] = [], posts: [String] = []) -> UIMenu {
        let pick = UIDeferredMenuElement.uncached { [weak self] done in
            var acts: [UIMenuElement] = Core.folders().map { f in
                UIAction(title: f.name, image: UIImage(systemName: "folder")) { _ in self?.addToFolder(f.name, media: media, posts: posts) }
            }
            acts.append(UIAction(title: L("common.newFolderEllipsis"), image: UIImage(systemName: "folder.badge.plus")) { _ in
                self?.askFolderName { name in self?.addToFolder(name, media: media, posts: posts) }
            })
            done(acts)
        }
        return UIMenu(title: title, image: UIImage(systemName: image), children: [pick])
    }

    private func addToFolder(_ name: String, media: [String], posts: [String]) {
        do {
            let receipt = try Core.action(.folderAdd, media: media, posts: posts, folder: name)
            let n = receipt.count
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            toast.show(n == 0 ? L("folder.already", name) : L("folder.added", n, name), action: n == 0 ? nil : L("common.undo")) { [weak self] in
                do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self?.reload(keepPosition: true)
            }
        } catch { alert(L("common.couldNotAddToFolder"), error.localizedDescription) }
    }

    func askFolderName(_ done: @escaping (String) -> Void) {
        let a = UIAlertController(title: L("common.newFolder"), message: nil, preferredStyle: .alert)
        a.addTextField { $0.placeholder = L("common.folderName") }
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("common.create"), style: .default) { _ in
            let n = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { done(n) }
        })
        present(a, animated: true)
    }

    // MARK: Renaming

    /// Renames a tag on every media (also merges into an existing tag of the new name).
    private func renameTag(_ old: String) {
        let a = UIAlertController(title: L("tag.rename.title", old), message: L("tag.rename.message"), preferredStyle: .alert)
        a.addTextField { $0.text = old; $0.clearButtonMode = .whileEditing; $0.accessibilityIdentifier = "renameField" }
        a.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel))
        a.addAction(UIAlertAction(title: L("common.rename"), style: .default) { [weak self] _ in
            let new = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespaces)
            guard !new.isEmpty, new.lowercased() != old else { return }
            do {
                let name = try Core.renameTag(old, to: new)
                self?.replaceTerm(old, with: name)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self?.reload(keepPosition: true)
                self?.toast.show(L("tag.renamed", old, name))
            } catch { self?.alert(L("common.couldNotRename"), error.localizedDescription) }
        })
        present(a, animated: true)
    }

    // MARK: Filters, deletion, repair

    private func onlyAuthor(_ key: String) {
        var f = FeedFilter(); f.author = key
        search(f)
    }

    private func onlyLabel(_ label: String) {
        var f = FeedFilter(); f.labels = [label]
        search(f)
    }

    private func setFavorite(_ on: Bool, for item: FeedItem) {
        guard let receipt = try? Core.action(on ? .favorite : .unfavorite, media: [item.mediaId]), receipt.count > 0 else { return }
        NotificationCenter.default.post(name: .libraryChanged, object: self)
        reload(keepPosition: true)
        toast.show(L(on ? "favorite.added" : "favorite.removed", receipt.count), action: L("common.undo")) { [weak self] in
            do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
            NotificationCenter.default.post(name: .libraryChanged, object: self)
            self?.reload(keepPosition: true)
        }
    }

    private func deleteTag(_ t: TagView, from item: FeedItem) {
        try? Core.removeTag(t.label, from: item.mediaId)
        reload(keepPosition: true)
        toast.show(L("tag.deleted", t.label), action: L("common.undo")) { [weak self] in
            // Put back the same origin (yours, AI, or endorsed).
            if t.isAI { try? Core.addTag(t.label, to: item.mediaId, ai: true) }
            if t.isUser { try? Core.addTag(t.label, to: item.mediaId) }
            self?.reload(keepPosition: true)
        }
    }

    private func deleteMedia(_ items: [FeedItem]) {
        do { afterDelete(try Core.action(.trash, media: items.map(\.mediaId))) }
        catch { toast.show(error.localizedDescription) }
    }

    private func deletePost(_ item: FeedItem) {
        do { afterDelete(try Core.action(.trash, posts: [item.postId])) }
        catch { toast.show(error.localizedDescription) }
    }

    private func afterDelete(_ receipt: Core.ActionReceipt) {
        guard receipt.count > 0 else { return }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        reload(keepPosition: true)
        toast.show(L("trash.moved", receipt.count), action: L("common.undo")) { [weak self] in
            do { self?.toast.show(try Core.undo(receipt)) } catch { self?.toast.show(error.localizedDescription) }
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            self?.reload(keepPosition: true)
        }
    }

    private func repair(_ item: FeedItem) {
        let overlay = BusyOverlay(title: L("common.redownloading"))
        overlay.show(in: view)
        Task.detached(priority: .userInitiated) {
            let r = Result { try Core.repair(item.mediaId) }
            await MainActor.run {
                overlay.dismiss {}
                switch r {
                case .success(.replaced): self.toast.show(L("repair.fixed"))
                case .success(.replacedNew): self.alert(L("repair.replacedNew.title"), L("repair.replacedNew.message"))
                case .success(.fromPeers): self.alert(L("repair.fromPeers.title"), L("repair.fromPeers.message"))
                case .failure(let e): self.alert(L("repair.failed"), e.localizedDescription)
                }
                MediaLoader.shared.forget(item)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self.reload(keepPosition: true)
            }
        }
    }

    func alert(_ title: String, _ message: String? = nil) {
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: L("common.ok"), style: .default))
        present(a, animated: true)
    }

    func feedCellDidTapAddTag(_ cell: FeedCell) {
        guard let item = cell.currentItem else { return }
        showTagPicker(item, post: cell.items, wholePost: false)
    }

    /// The tag adder (search, existing tags, create): from the "+" chip and from the long-press
    /// menu's "添加标签" items alike.
    private func showTagPicker(_ item: FeedItem, post: [FeedItem], wholePost: Bool) {
        guard let scope = try? Core.postScope(item.postId) else { alert(L("post.unreadable.title"), L("common.tryAgain")); return }
        let model = TagPickerModel(media: item, scope: scope, wholePost: wholePost)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.rootView = AnyView(TagPickerView(model: model) { [weak self, weak host] in
            host?.dismiss(animated: true)
            self?.reload(keepPosition: true)
        })
        // the sheet's glass shows through the list
        host.view.backgroundColor = .clear
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }

    private func showSources(_ item: FeedItem) {
        let vc = TagSourcesViewController(item: item)
        let nav = UINavigationController(rootViewController: vc)
        nav.sheetPresentationController?.detents = [.medium(), .large()]
        nav.sheetPresentationController?.prefersGrabberVisible = true
        present(nav, animated: true)
    }

}

/// Full-width divider at the end of the feed: "共 12 条帖子，已经到底".
final class FeedEndView: UICollectionReusableView {
    static let kind = "feed-end"
    static let height: CGFloat = 64
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let left = UIView(), right = UIView()
        [left, right].forEach { $0.backgroundColor = .separator; $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        isAccessibilityElement = true
        accessibilityIdentifier = "feedEnd"
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            left.centerYAnchor.constraint(equalTo: centerYAnchor), right.centerYAnchor.constraint(equalTo: centerYAnchor),
            left.heightAnchor.constraint(equalToConstant: 1), right.heightAnchor.constraint(equalToConstant: 1),
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24), left.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -12),
            right.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 12), right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(count: Int, grouped: Bool) {
        let a = NSMutableAttributedString(attachment: NSTextAttachment(image: UIImage(systemName: "checkmark.circle")!.withTintColor(.secondaryLabel)))
        a.append(NSAttributedString(string: "  " + L(grouped ? "feed.end.posts" : "feed.end.media", count)))
        label.attributedText = a
        accessibilityLabel = label.text
    }
}

/// Short message above the bottom bar with an optional action (e.g. undo).
final class ToastView: UIView {
    private let label = UILabel()
    private let button = UIButton(type: .system)
    private var action: (() -> Void)?
    private var hideWork: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
        blur.translatesAutoresizingMaskIntoConstraints = false
        blur.layer.cornerRadius = 18
        blur.layer.cornerCurve = .continuous
        blur.clipsToBounds = true
        addSubview(blur)
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white
        label.numberOfLines = 2
        button.titleLabel?.font = .systemFont(ofSize: 15, weight: .bold)
        button.addAction(UIAction { [weak self] _ in self?.action?(); self?.hide() }, for: .touchUpInside)
        button.accessibilityIdentifier = "toastAction"
        let st = UIStackView(arrangedSubviews: [label, button])
        st.spacing = 14
        st.alignment = .center
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([
            blur.topAnchor.constraint(equalTo: topAnchor), blur.bottomAnchor.constraint(equalTo: bottomAnchor),
            blur.leadingAnchor.constraint(equalTo: leadingAnchor), blur.trailingAnchor.constraint(equalTo: trailingAnchor),
            st.topAnchor.constraint(equalTo: topAnchor, constant: 12), st.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            st.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18), st.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
        alpha = 0
        isHidden = true
        accessibilityIdentifier = "toast"
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, action title: String? = nil, _ action: (() -> Void)? = nil) {
        label.text = text
        button.setTitle(title, for: .normal)
        button.isHidden = title == nil
        self.action = action
        hideWork?.cancel()
        isHidden = false
        superview?.bringSubviewToFront(self)
        transform = CGAffineTransform(translationX: 0, y: 12)
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.5) { self.alpha = 1; self.transform = .identity }
        let w = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
    }

    func hide() {
        hideWork?.cancel()
        UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, animations: { self.alpha = 0 }) { _ in self.isHidden = true; self.action = nil }
    }
}


/// A view whose visibility another view follows (the search bar and its separate chip row).
final class FollowedView: UIView {
    weak var follower: UIView?
    override var alpha: CGFloat { didSet { follower?.alpha = alpha } }
    override var isHidden: Bool { didSet { follower?.isHidden = isHidden } }
}


/// The 浏览 grid: cards as tall as their content in columns (as many as the width allows, each
/// card in the shortest column), and the footer at the end.
/// The placement is `FeedMasonry` (shared with the Mac).
final class FeedMasonryLayout: UICollectionViewLayout {
    /// The exact height of entry `i` at a column width.
    var height: ((Int, CGFloat) -> CGFloat)?
    /// Builds a per-pass fast sizer (cached exact height if available, otherwise O(len) estimate)
    /// so trait/cache-bucket setup runs once per layout pass instead of once per card.
    var makeFastSizer: ((CGFloat) -> ((Int) -> (height: CGFloat, exact: Bool)))?
    /// Called after `prepare()` finishes a layout that used any estimated heights, so the caller
    /// can populate exact heights off the main thread.
    var onApproximatePlan: ((CGFloat) -> Void)?
    private var plan: FeedMasonry?
    private var dirty = true
    private var passes = 0

    var currentColumnWidth: CGFloat { plan?.metrics.columnWidth ?? 0 }

    /// The entries changed (new order, other text, grouping): heights are read again.
    func invalidateHeights() { dirty = true; invalidateLayout() }

    /// One card is this tall now. Returns how much a pass of the grid grew.
    func resize(item: Int, height: CGFloat) -> CGFloat {
        let grown = plan?.resize(item: item, height: height) ?? 0
        invalidateLayout()
        return grown
    }

    /// The width the cards may use: the view less its safe area at the sides (a floating tab
    /// rail, a notch in landscape), which the collection view adds to its content insets.
    private func usableWidth(_ cv: UICollectionView) -> CGFloat {
        max(0, cv.bounds.width - cv.adjustedContentInset.left - cv.adjustedContentInset.right)
    }

    private func metrics(_ cv: UICollectionView) -> FeedMasonry.Metrics {
        let width = usableWidth(cv)
        let columns = LibraryPrefs.feedColumns(width: width, height: cv.bounds.height, base: 400, maxColumns: 4)
        return FeedMasonry.Metrics(width: width, columns: columns, side: width > 700 ? 24 : 12, columnGap: 14, rowGap: 18, footer: FeedEndView.height)
    }

    /// Builds `plan` for the current `collectionView` metrics, computes the anchored target scroll Y
    /// for `anchor`, refines ONLY the visible cards around that target Y synchronously (< 0.5 ms),
    /// and returns the clamped target `contentOffset.y`.
    func prepareAnchored(anchor: (ip: IndexPath, screenOffset: CGFloat)?, restingAtTop: Bool) -> CGFloat {
        guard let cv = collectionView else { return 0 }
        let minY = -cv.adjustedContentInset.top
        passes = cv.numberOfSections
        let count = passes > 0 ? cv.numberOfItems(inSection: 0) : 0
        let m = metrics(cv)

        let needsBuild = dirty || plan?.metrics != m || plan?.frames.count != count
        var built: FeedMasonry
        var hadApproximate = false
        if needsBuild {
            let keeping: FeedMasonry? = (!dirty && plan?.frames.count == count && plan?.metrics.columns == m.columns) ? plan : nil
            if let makeFastSizer {
                let sizer = makeFastSizer(m.columnWidth)
                built = FeedMasonry(count: count, metrics: m, keeping: keeping) { i, _ in
                    let r = sizer(i)
                    if !r.exact { hadApproximate = true }
                    return r.height
                }
            } else {
                built = FeedMasonry(count: count, metrics: m, keeping: keeping) { [weak self] i, w in
                    self?.height?(i, w) ?? w * 1.25
                }
            }
        } else {
            built = plan!
        }

        func computeTargetY(in masonry: FeedMasonry) -> CGFloat {
            let contentH = masonry.contentHeight(passes: passes)
            let maxY = max(minY, contentH - cv.bounds.height + cv.adjustedContentInset.bottom)
            if restingAtTop { return minY }
            if let anchor, anchor.ip.item < masonry.frames.count, anchor.ip.section < passes {
                let frame = masonry.frame(item: anchor.ip.item, pass: anchor.ip.section)
                return max(minY, min(maxY, frame.minY - anchor.screenOffset))
            }
            return max(minY, min(maxY, cv.contentOffset.y))
        }

        var targetY = computeTargetY(in: built)
        if hadApproximate, let exactHeight = height, count > 0, m.columnWidth > 0 {
            let visRect = CGRect(x: 0, y: targetY, width: max(1, m.width), height: cv.bounds.height).insetBy(dx: 0, dy: -cv.bounds.height * 0.35)
            let visible = built.elements(in: visRect, passes: passes).items
            var seen = Set<Int>()
            for e in visible where seen.insert(e.item).inserted {
                let exact = exactHeight(e.item, m.columnWidth)
                built.resize(item: e.item, height: exact)
            }
            targetY = computeTargetY(in: built)
        }

        if needsBuild {
            plan = built
            dirty = false
            invalidateLayout()
            if hadApproximate, m.columnWidth > 0 {
                let colW = m.columnWidth
                DispatchQueue.main.async { [weak self] in
                    self?.onApproximatePlan?(colW)
                }
            }
        }
        return targetY
    }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        passes = cv.numberOfSections
        let count = passes > 0 ? cv.numberOfItems(inSection: 0) : 0
        let m = metrics(cv)
        guard dirty || plan?.metrics != m || plan?.frames.count != count else { return }

        let keeping: FeedMasonry? = (!dirty && plan?.frames.count == count && plan?.metrics.columns == m.columns) ? plan : nil
        var hadApproximate = false
        var built: FeedMasonry
        if let makeFastSizer {
            let sizer = makeFastSizer(m.columnWidth)
            built = FeedMasonry(count: count, metrics: m, keeping: keeping) { i, _ in
                let r = sizer(i)
                if !r.exact { hadApproximate = true }
                return r.height
            }
        } else {
            built = FeedMasonry(count: count, metrics: m, keeping: keeping) { [weak self] i, w in
                self?.height?(i, w) ?? w * 1.25
            }
        }

        // Immediately refine just the currently visible items synchronously (< 0.5 ms) so on-screen
        // cards have exact caption heights on frame 0 with zero visual jump.
        if hadApproximate, let exactHeight = height, count > 0, m.columnWidth > 0 {
            let visRect = CGRect(origin: cv.contentOffset, size: cv.bounds.size).insetBy(dx: 0, dy: -cv.bounds.height * 0.35)
            let visible = built.elements(in: visRect, passes: passes).items
            var seen = Set<Int>()
            for e in visible where seen.insert(e.item).inserted {
                let exact = exactHeight(e.item, m.columnWidth)
                built.resize(item: e.item, height: exact)
            }
        }

        plan = built
        dirty = false

        if hadApproximate, m.columnWidth > 0 {
            let colW = m.columnWidth
            DispatchQueue.main.async { [weak self] in
                self?.onApproximatePlan?(colW)
            }
        }
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView.map(usableWidth) ?? 0, height: plan?.contentHeight(passes: passes) ?? 0)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let plan else { return [] }
        let found = plan.elements(in: rect, passes: passes)
        var out = found.items.map { e -> UICollectionViewLayoutAttributes in
            let a = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: e.item, section: e.pass))
            a.frame = plan.frame(item: e.item, pass: e.pass)
            return a
        }
        for s in found.footers { if let a = layoutAttributesForSupplementaryView(ofKind: FeedEndView.kind, at: IndexPath(item: 0, section: s)) { out.append(a) } }
        return out
    }

    override func layoutAttributesForItem(at ip: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let plan, ip.item < plan.frames.count, ip.section < passes else { return nil }
        let a = UICollectionViewLayoutAttributes(forCellWith: ip)
        a.frame = plan.frame(item: ip.item, pass: ip.section)
        return a
    }

    override func layoutAttributesForSupplementaryView(ofKind kind: String, at ip: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let plan, ip.section < passes else { return nil }
        let a = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: ip)
        a.frame = plan.footerFrame(pass: ip.section)
        return a
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        guard let cv = collectionView else { return false }
        return abs(newBounds.width - cv.bounds.width) > 0.5
    }

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
        // a batch update (cards removed, a pass appended) changes what is placed where
        if context.invalidateDataSourceCounts || context.invalidateEverything { dirty = true }
        super.invalidateLayout(with: context)
    }
}

private final class QuickDownloadDraft: ObservableObject {
    @Published var links = ""
}

private struct QuickDownloadPopover: View {
    @ObservedObject var draft: QuickDownloadDraft
    let width: CGFloat
    let openSettings: () -> Void
    let download: () -> Void

    var body: some View {
        QuickDownloadCard(links: $draft.links, width: width, openSettings: openSettings, download: download)
    }
}

private extension UIView {
    /// The content view of the feed card this view is in (the card's rounded clip).
    var superviewOfCardContent: UIView? {
        var v = superview
        while let s = v {
            if let cell = s.superview as? UICollectionViewCell, cell.contentView === s { return s }
            v = s.superview
        }
        return nil
    }
}
