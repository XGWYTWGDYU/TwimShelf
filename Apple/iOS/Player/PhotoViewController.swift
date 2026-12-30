import UIKit
import AVFoundation
import AVKit
import SwiftUI

/// Fullscreen photo with pinch/double-tap zoom.
/// Full-screen viewer: swipe left / right through every photo and video of the list it was opened
/// from (on past the end of a post into the next one), pinch or double-tap to zoom, tap or swipe down to close; the share button sends the
/// current file to other apps, Files, AirDrop, or copies it.
final class PhotoViewController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate, UISheetPresentationControllerDelegate {
    private var items: [FeedItem]
    private var index: Int
    /// The first page has been made: every page made after it was turned to.
    private var pagesShown = false
    var videoPosition: ((FeedItem) -> CMTime)?
    var saveVideoPosition: ((FeedItem, CMTime) -> Void)?
    var onEnteringPiP: (() -> Void)?
    var onDismissed: (() -> Void)?
    private(set) var didMutate = false
    /// Keeps the viewer alive while one of its videos plays in picture-in-picture after dismissal.
    private static var inPiP: PhotoViewController?
    private var dismissingForPiP = false
    /// Coming back from picture in picture until its window has landed (`pipDidStop`).
    private var restoringFromPiP = false
    private var zoomSourceProvider: ((FeedItem) -> UIView?)?
    private var gridTransition: GridViewerTransition?
    private let backdropView = UIView()
    private var dismissPan: UIPanGestureRecognizer?
    private var dismissSwipe: UISwipeGestureRecognizer?
    private var panBaseMediaFrame: CGRect = .zero
    private var hasAppeared = false
    /// Portrait photo bar: solid black bottom dock (favorite + share).
    private let photoDock = UIView()
    private let bar = UIStackView()
    /// Landscape photo controls: Favorite and Share grouped on a single Liquid Glass capsule.
    private let photoGlassPill: UIVisualEffectView = {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) { effect = UIGlassEffect(style: .regular) }
        else { effect = UIBlurEffect(style: .systemChromeMaterial) }
        let v = UIVisualEffectView(effect: effect)
        v.layer.cornerRadius = 22
        v.clipsToBounds = true
        return v
    }()
    /// Back, at the top left (a video page has its own).
    private lazy var photoBack = ViewerBackButton.make(target: self, action: #selector(close), id: "photoClose")
    private let glassFavoriteButton = UIButton(type: .system)
    private let glassShareButton = UIButton(type: .system)
    private let glassTagsButton = ViewerTagsButton.make(tint: .label, id: "photoGlassTags")
    /// The tags of the media on screen, while they are open: beside it, or in a sheet.
    private var tags: ViewerTagsModel?
    private var tagsPanel: UIViewController?
    private var tagsPanelEdge: NSLayoutConstraint?
    private var tagsSheet: UIViewController?
    /// What the open tags take of the screen: the media and its controls have the rest.
    private var tagsRoom = UIEdgeInsets.zero
    private var resizing = false
    /// The safe area without the open tags' room: the viewer's own controls keep to it.
    private let free = UILayoutGuide()
    private var freeTrailing: NSLayoutConstraint!, freeBottom: NSLayoutConstraint!, captionTrailing: NSLayoutConstraint!
    private var libraryObserver: NSObjectProtocol?
    private let offloadProgressBar = UIProgressView(progressViewStyle: .bar)
    private let offloadBanner = UIStackView()
    private let offloadIcon = UIImageView(image: UIImage(systemName: "icloud.and.arrow.down"))
    private let offloadLabel = UILabel()
    private let offloadRetryButton = UIButton(type: .system)
    private var offloadRetryAction: (() -> Void)?
    private var lastOffloadBannerIndex: Int?
    /// A photo's controls float as on the desktop versions (Favorite and Share in a glass capsule
    /// at the bottom right, the caption beside it, the post's strip above its text), in portrait as in
    /// landscape; the black bottom dock is the video player's.
    private var isLandscapePhoto: Bool { true }
    private var lastLandscapePhoto: Bool?
    private let pages = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 16])
    private let favoriteButton = UIButton(type: .system)
    private let shareButton = UIButton(type: .system)
    /// The post of the media on screen, over the bottom (above the bar, or inside a video's rotating controls).
    private let caption = UIHostingController(rootView: PostCaptionView(item: nil))
    private let captionHost = PassThroughView()
    private var captionPhotoConstraints: [NSLayoutConstraint] = []
    private var captionAboveBar: NSLayoutConstraint!
    private var captionAboveLandscape: NSLayoutConstraint!

    /// The feed card's player of the opened video (one player for both), and where it goes back.
    private var lentPlayer: AVPlayer?
    private let lentIndex: Int
    private var lentPage: PlayerViewController?
    private let giveBack: ((AVPlayer) -> Void)?

    init(items: [FeedItem], index: Int, player: AVPlayer? = nil, giveBack: ((AVPlayer) -> Void)? = nil) {
        Self.inPiP?.stopPiPAndCleanup()
        self.items = items
        let firstIndex = max(0, min(index, items.count - 1))
        self.index = firstIndex
        self.lentIndex = firstIndex
        self.lentPlayer = player
        self.giveBack = giveBack
        super.init(nibName: nil, bundle: nil)
    }

    private func stopPiPAndCleanup() {
        let p = currentPlayer
        if Self.inPiP === self { Self.inPiP = nil }
        dismissingForPiP = false
        zoomSourceProvider = nil
        onEnteringPiP = nil
        if let lent = lentPlayer {
            lentPlayer = nil
            lentPage?.handBack()
            p?.closePiPImmediately()
            giveBack?(lent)
        } else {
            p?.closePiPImmediately()
        }
        if presentingViewController == nil {
            finishDismissal()
        }
    }

    func setGridTransition(source: @escaping (FeedItem, UICoordinateSpace, Bool) -> GridTileTransitionInfo?,
                           setHiddenMediaId: @escaping (String?) -> Void) {
        zoomSourceProvider = nil
        preferredTransition = nil
        let t = GridViewerTransition(source: source, setHiddenMediaId: setHiddenMediaId)
        gridTransition = t
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
        transitioningDelegate = t
    }

    var currentItem: FeedItem { items[index] }

    var currentMediaImage: UIImage? {
        guard currentPlayer == nil else { return nil }
        return (pages.viewControllers?.first as? ZoomPage)?.currentImage
    }

    func currentVideoSnapshot(in rectInView: CGRect) -> UIView? {
        guard let player = currentPlayer else { return nil }
        let localRect = player.view.convert(rectInView, from: view)
        guard !localRect.isEmpty else { return nil }
        return player.view.resizableSnapshotView(from: localRect, afterScreenUpdates: false, withCapInsets: .zero)
    }

    func currentTransitionVideoView() -> UIView? {
        loadViewIfNeeded()
        return currentPlayer?.transitionVideoView()
    }

    func showInitialTransitionPoster(_ image: UIImage) {
        loadViewIfNeeded()
        if let player = currentPlayer { player.showTransitionPoster(image) }
        else { (pages.viewControllers?.first as? ZoomPage)?.showTransitionPoster(image) }
    }

    var transitionBackdrop: UIView { backdropView }

    func setTransitionMediaHidden(_ hidden: Bool) {
        (pages.viewControllers?.first as? ViewerPage)?.setTransitionMediaHidden(hidden)
    }

    /// Puts a transition's morph at the media's level: above the page's media and below every
    /// control and the caption, which fade over it.
    func insertTransitionMorph(_ morph: UIView) {
        if let page = pages.viewControllers?.first as? ViewerPage { page.insertTransitionMorph(morph) }
        else { view.insertSubview(morph, aboveSubview: pages.view) }
    }

    func mediaFrameIn(_ coordinateView: UIView) -> CGRect? {
        guard let frame = mediaFrame, !frame.isEmpty else { return nil }
        return view.convert(frame, to: coordinateView)
    }

    func setZoomSource(_ source: @escaping (FeedItem) -> UIView?) {
        zoomSourceProvider = source
        modalPresentationStyle = .fullScreen
        let options = UIViewController.Transition.ZoomOptions()
        options.alignmentRectProvider = { context in
            guard let viewer = context.zoomedViewController as? PhotoViewController,
                  let frame = viewer.mediaFrame, !frame.isEmpty else { return nil }
            return AVMakeRect(aspectRatio: context.sourceView.bounds.size, insideRect: frame)
        }
        options.interactiveDismissShouldBegin = { [weak self] context in
            let begins = context.willBegin && self?.tags == nil && self?.currentPlayer == nil
                && (self?.pages.viewControllers?.first as? ZoomPage)?.isZoomed != true
            // the zoom takes the viewer as it is when it starts: the controls and the caption
            // must already be going, or they shrink with the photo into its card
            if begins, let self { self.fadeChromeOutForDismiss() }
            return begins
        }
        preferredTransition = .zoom(options: options) { context in
            guard let viewer = context.zoomedViewController as? PhotoViewController,
                  let origin = source(viewer.items[viewer.index]) else { return nil }
            if !viewer.hasAppeared,
               let image = (origin as? MediaPageView)?.transitionImage ?? (origin as? UIImageView)?.image {
                viewer.loadViewIfNeeded()
                if let player = viewer.currentPlayer { player.showTransitionPoster(image) }
                else { (viewer.pages.viewControllers?.first as? ZoomPage)?.showTransitionPoster(image) }
            }
            return origin
        }
    }

    private var mediaFrame: CGRect? {
        let item = items[index]
        let size = item.width > 0 && item.height > 0 ? CGSize(width: item.width, height: item.height) : view.bounds.size
        if let player = currentPlayer { return player.mediaFrame(in: view, size: size) }
        return (pages.viewControllers?.first as? ZoomPage)?.mediaFrame(in: view, size: size)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        view.isUserInteractionEnabled = true
        if preferredTransition == nil, let provider = zoomSourceProvider {
            setZoomSource(provider)
        }
        hasAppeared = true
        if !restoringFromPiP {
            revealChrome()
            currentPlayer?.showPageControls()
        }
        #if DEBUG
        // tests: the viewer closes by itself after this many seconds (the card ↔ viewer video handoff)
        if let s = ProcessInfo.processInfo.environment["TL_VIEWER_AUTOCLOSE"].flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in self?.dismiss(animated: true) }
        }
        #endif
    }

    func revealChrome() {
        photoDock.alpha = chromeAlpha
        photoGlassPill.alpha = chromeAlpha
        photoBack.alpha = chromeAlpha
        captionHost.alpha = chromeAlpha
        offloadProgressBar.alpha = 1
        offloadBanner.alpha = 1
        currentPlayer?.revealControlsForTransition()
    }

    func hideChrome() {
        photoDock.alpha = 0
        photoGlassPill.alpha = 0
        photoBack.alpha = 0
        captionHost.alpha = 0
        offloadProgressBar.alpha = 0
        offloadBanner.alpha = 0
        currentPlayer?.hideControlsForDismiss()
    }

    private func updateOffloadBanner(for pageIndex: Int, state: OffloadBannerState?) {
        guard pageIndex == index else { return }
        lastOffloadBannerIndex = pageIndex
        if let p = state?.progress {
            offloadProgressBar.isHidden = false
            offloadProgressBar.setProgress(max(0.05, p), animated: true)
        } else {
            offloadProgressBar.isHidden = true
        }
        if let text = state?.text, !text.isEmpty {
            offloadLabel.text = text
            offloadRetryAction = state?.retry
            offloadRetryButton.isHidden = state?.retry == nil
            offloadBanner.isHidden = false
        } else {
            offloadRetryAction = nil
            offloadBanner.isHidden = true
        }
    }

    /// Lets touches pass straight through the dismissing viewer and UIKit's `.zoom` morph/dimming
    /// layers to the underlying feed/grid (`toView`) inside `containerView`, while keeping
    /// `containerView` and `toView` interactive.
    private func setDismissPassThrough(_ passThrough: Bool, coordinator: UIViewControllerTransitionCoordinator) {
        let container = coordinator.containerView
        let toView = coordinator.view(forKey: .to)
            ?? presentingViewController?.view.window?.rootViewController?.view
        view.isUserInteractionEnabled = !passThrough
        container.isUserInteractionEnabled = true
        for sub in container.subviews {
            let holdsTarget = toView.map { sub === $0 || $0.isDescendant(of: sub) } ?? false
            if !holdsTarget {
                sub.isUserInteractionEnabled = !passThrough
            } else {
                sub.isUserInteractionEnabled = true
            }
        }
        toView?.isUserInteractionEnabled = true
        for g in container.gestureRecognizers ?? [] {
            g.isEnabled = !passThrough
        }
    }

    /// Accelerates UIKit's `.zoom` spring so opening feels immediate and closing drops its long
    /// sub-pixel tail (which otherwise swallows immediate taps on the underlying grid/feed).
    private func quickenZoom(in window: UIWindow?, isDismiss: Bool) {
        guard let window, let coordinator = transitionCoordinator, coordinator.isAnimated else { return }
        let speed: Float = isDismiss ? 2.8 : 2.4
        let commitDismissPassThrough = { [weak self] (ctx: UIViewControllerTransitionCoordinatorContext) in
            guard let self, let coord = self.transitionCoordinator else { return }
            self.setDismissPassThrough(true, coordinator: coord)
            // UIKit's `.zoom` animator starts right after `viewWillDisappear` and may re-enable
            // its overlay wrappers / catch gestures; enforce pass-through again on the next tick.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isBeingDismissed, let c = self.transitionCoordinator, !c.isInteractive, !c.isCancelled else { return }
                self.setDismissPassThrough(true, coordinator: c)
            }
            _ = ctx
        }
        if coordinator.isInteractive {
            coordinator.notifyWhenInteractionChanges { [weak self] ctx in
                if !ctx.isInteractive && !ctx.isCancelled {
                    if isDismiss { commitDismissPassThrough(ctx) }
                    window.layer.speed = speed
                }
            }
        } else {
            if isDismiss { commitDismissPassThrough(coordinator) }
            window.layer.speed = speed
        }
        coordinator.animate(alongsideTransition: { [weak self] ctx in
            if isDismiss && !ctx.isInteractive {
                self?.setDismissPassThrough(true, coordinator: coordinator)
            }
        }) { [weak self] ctx in
            window.layer.speed = 1
            if isDismiss {
                for g in coordinator.containerView.gestureRecognizers ?? [] { g.isEnabled = true }
                if ctx.isCancelled {
                    self?.setDismissPassThrough(false, coordinator: coordinator)
                }
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard isBeingPresented else { return }
        dismissingForPiP = false
        closing = false
        view.isUserInteractionEnabled = true
        pages.view.transform = .identity
        backdropView.alpha = 1
        hasAppeared = true
        if preferredTransition != nil {
            quickenZoom(in: presentingViewController?.view.window, isDismiss: false)
        }
        // Reveal caption & controls in parallel with the zoom opening so they are ready on arrival.
        if restoringFromPiP {
            hideChrome()
        } else if let coordinator = transitionCoordinator {
            coordinator.animate(alongsideTransition: { _ in self.revealChrome() })
        } else {
            revealChrome()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed else { return }
        if dismissingForPiP {
            // PiP is taking over: keep the player alive and avoid running `.zoom` / `finishDismissal` handback.
            return
        }
        view.isUserInteractionEnabled = false
        if preferredTransition != nil {
            quickenZoom(in: view.window, isDismiss: true)
        }
        if let coordinator = transitionCoordinator {
            // The controls and the caption go quickly on their own (as in Photos) rather than
            // along with the transition, where they would shrink with the media into its card.
            UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                self.hideChrome()
            }
            coordinator.animate(alongsideTransition: nil, completion: { [weak self] context in
                if !context.isCancelled {
                    self?.finishDismissal()
                } else {
                    self?.view.isUserInteractionEnabled = true
                    UIView.animate(withDuration: 0.2) { self?.revealChrome() }
                }
            })
        } else {
            finishDismissal()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if dismissingForPiP {
            // Let the underlying feed/grid resume interaction while the floating PiP window plays,
            // without handing back `lentPlayer` or dropping `onDismissed` for final cleanup later.
            onDismissed?()
            return
        }
        if isBeingDismissed || presentingViewController == nil {
            finishDismissal()
        }
    }

    private func finishDismissal() {
        holdMedia(nil)
        if Self.inPiP === self { Self.inPiP = nil }
        if let p = lentPlayer {
            lentPlayer = nil
            lentPage?.handBack()
            giveBack?(p)
        }
        let done = onDismissed
        onDismissed = nil
        done?()
    }
    deinit {
        if let prev = heldMediaId { Core.mediaHold(prev, held: false) }
        if let libraryObserver { NotificationCenter.default.removeObserver(libraryObserver) }
    }
    private var heldMediaId: String?
    private func holdMedia(_ id: String?) {
        guard heldMediaId != id else { return }
        if let prev = heldMediaId { Core.mediaHold(prev, held: false) }
        heldMediaId = id
        if let id {
            Core.mediaHold(id, held: true)
            Core.mediaUsed(id)
            // back already (fetched for something else): the list does not know yet
            if let i = items.firstIndex(where: { $0.mediaId == id }), items[i].isOffloaded, Core.mediaViewPath(id)?.original == true {
                markOriginalArrived(at: i)
            }
        }
    }
    private func markOriginalArrived(at i: Int) {
        guard items.indices.contains(i), items[i].isOffloaded else { return }
        items[i].offloaded = false
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
    }
    /// The video on screen has only its preview here: its original is fetched while it is the
    /// page on screen (the banner at the top tells how far), then it plays in the same player.
    private var videoFetch: (index: Int, task: Task<Void, Never>, state: OffloadBannerState?)?
    private func fetchPendingVideo() {
        guard let p = currentPlayer, p.isPending else {
            videoFetch?.task.cancel()
            videoFetch = nil
            return
        }
        if let f = videoFetch, f.index == index {
            updateOffloadBanner(for: index, state: f.state)
            return
        }
        videoFetch?.task.cancel()
        let i = index, mediaId = items[i].mediaId
        let report: (OffloadBannerState?) -> Void = { [weak self] st in
            guard let self, self.videoFetch?.index == i else { return }
            self.videoFetch?.state = st
            self.updateOffloadBanner(for: i, state: st)
        }
        let task = Task { [weak self, weak p] in
            let outcome = await OffloadSupport.ensureOriginal(mediaId) { st in
                if let pr = st.progress {
                    report(OffloadBannerState(text: L("offload.fetchingProgress", "\(Int((pr * 100).rounded()))%"),
                                              progress: Float(max(0.05, pr)), retry: nil))
                }
            }
            await MainActor.run {
                guard let self, self.videoFetch?.index == i else { return }
                switch outcome {
                case .done(let url):
                    report(nil)
                    self.videoFetch = nil
                    self.markOriginalArrived(at: i)
                    p?.attachOriginal(url)
                case .unavailable, .failed:
                    let text = L(outcome == .unavailable ? "offload.unavailable" : "offload.failed")
                    report(OffloadBannerState(text: text, progress: nil, retry: { [weak self] in
                        self?.videoFetch = nil
                        self?.fetchPendingVideo()
                    }))
                case .cancelled:
                    report(nil)
                }
            }
        }
        videoFetch = (i, task, OffloadBannerState(text: L("offload.fetching"), progress: 0.05, retry: nil))
        updateOffloadBanner(for: i, state: videoFetch?.state)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var prefersStatusBarHidden: Bool { true }
    private var currentPlayer: PlayerViewController? { pages.viewControllers?.first as? PlayerViewController }
    override var prefersHomeIndicatorAutoHidden: Bool { currentPlayer != nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = gridTransition != nil ? .clear : PlayerViewController.viewerBackdrop
        backdropView.backgroundColor = PlayerViewController.viewerBackdrop
        backdropView.frame = view.bounds
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdropView)
        // the caption's shade reaches past the edges; while the viewer zooms open it must not
        // spill over what is behind it
        view.clipsToBounds = true
        view.accessibilityIdentifier = "photoViewer"
        pages.dataSource = items.count > 1 ? self : nil
        pages.delegate = self
        addChild(pages)
        pages.view.frame = view.bounds
        pages.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pages.view)
        pages.didMove(toParent: self)
        pages.setViewControllers([page(index)], direction: .forward, animated: false)
        pagesShown = true
        if let sv = pages.view.subviews.compactMap({ $0 as? UIScrollView }).first {
            pageScrollObservation = sv.observe(\.contentOffset) { [weak self] sv, _ in
                MainActor.assumeIsolated { self?.pagesScrolled(sv) }
            }
        }

        // the portrait bottom dock: the video's bar, a black veil over a live blur
        photoDock.backgroundColor = .clear
        photoDock.overrideUserInterfaceStyle = .dark
        addLiveBlurBackground(to: photoDock)
        photoDock.alpha = 0
        photoDock.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(photoDock)

        func styleDock(_ b: UIButton, _ sym: String, _ label: String, _ id: String, _ action: Selector) {
            b.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
            b.tintColor = .white
            b.accessibilityLabel = label
            b.accessibilityIdentifier = id
            b.addTarget(self, action: action, for: .touchUpInside)
            b.widthAnchor.constraint(equalToConstant: 40).isActive = true
            b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        styleDock(favoriteButton, "star", L("common.favorite"), "photoFavorite", #selector(toggleFavorite))
        styleDock(shareButton, "square.and.arrow.up", L("viewer.share"), "photoShare", #selector(share))
        [UIView(), favoriteButton, shareButton].forEach { bar.addArrangedSubview($0) }
        bar.spacing = 8
        bar.alignment = .center
        bar.translatesAutoresizingMaskIntoConstraints = false
        photoDock.addSubview(bar)

        // Landscape Liquid Glass pill holding Favorite + Share
        func styleGlass(_ b: UIButton, _ sym: String, _ label: String, _ id: String, _ action: Selector) {
            b.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
            b.tintColor = .label
            b.accessibilityLabel = label
            b.accessibilityIdentifier = id
            b.addTarget(self, action: action, for: .touchUpInside)
            b.widthAnchor.constraint(equalToConstant: 38).isActive = true
            b.heightAnchor.constraint(equalToConstant: 36).isActive = true
        }
        styleGlass(glassFavoriteButton, "star", L("common.favorite"), "photoGlassFavorite", #selector(toggleFavorite))
        styleGlass(glassShareButton, "square.and.arrow.up", L("viewer.share"), "photoGlassShare", #selector(share))
        glassTagsButton.addTarget(self, action: #selector(toggleTags), for: .touchUpInside)
        glassTagsButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 38).isActive = true
        glassTagsButton.heightAnchor.constraint(equalToConstant: 36).isActive = true
        libraryObserver = NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.readTags() }
        }
        let glassRow = UIStackView(arrangedSubviews: [glassTagsButton, glassFavoriteButton, glassShareButton])
        glassRow.spacing = 4
        glassRow.alignment = .center
        glassRow.translatesAutoresizingMaskIntoConstraints = false
        photoGlassPill.contentView.addSubview(glassRow)
        photoGlassPill.alpha = 0
        photoGlassPill.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(photoGlassPill)
        photoBack.alpha = 0
        view.addSubview(photoBack)


        offloadProgressBar.trackTintColor = UIColor.white.withAlphaComponent(0.2)
        offloadProgressBar.progressTintColor = .white
        offloadProgressBar.isHidden = true
        offloadProgressBar.alpha = 0
        offloadProgressBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(offloadProgressBar)

        offloadBanner.axis = .horizontal
        offloadBanner.spacing = 8
        offloadBanner.alignment = .center
        offloadBanner.isLayoutMarginsRelativeArrangement = true
        offloadBanner.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
        offloadBanner.backgroundColor = UIColor.black.withAlphaComponent(0.76)
        offloadBanner.layer.cornerRadius = 18
        offloadBanner.isHidden = true
        offloadBanner.alpha = 0
        offloadBanner.translatesAutoresizingMaskIntoConstraints = false
        offloadIcon.tintColor = .white
        offloadIcon.preferredSymbolConfiguration = .init(pointSize: 14, weight: .semibold)
        offloadIcon.setContentHuggingPriority(.required, for: .horizontal)
        offloadIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
        offloadLabel.font = .systemFont(ofSize: 13, weight: .medium)
        offloadLabel.textColor = .white
        offloadLabel.numberOfLines = 2
        offloadRetryButton.setTitle(L("offload.retry"), for: .normal)
        offloadRetryButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        offloadRetryButton.tintColor = .systemBlue
        offloadRetryButton.setContentHuggingPriority(.required, for: .horizontal)
        offloadRetryButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        offloadRetryButton.addAction(UIAction { [weak self] _ in self?.offloadRetryAction?() }, for: .touchUpInside)
        offloadBanner.addArrangedSubview(offloadIcon)
        offloadBanner.addArrangedSubview(offloadLabel)
        offloadBanner.addArrangedSubview(offloadRetryButton)
        view.addSubview(offloadBanner)

        view.addLayoutGuide(free)
        freeTrailing = free.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        freeBottom = free.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate([
            free.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            free.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            freeTrailing, freeBottom,
            photoDock.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            photoDock.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            photoDock.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bar.topAnchor.constraint(equalTo: photoDock.topAnchor, constant: 4),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
            bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            glassRow.leadingAnchor.constraint(equalTo: photoGlassPill.contentView.leadingAnchor, constant: 8),
            glassRow.trailingAnchor.constraint(equalTo: photoGlassPill.contentView.trailingAnchor, constant: -8),
            glassRow.topAnchor.constraint(equalTo: photoGlassPill.contentView.topAnchor, constant: 4),
            glassRow.bottomAnchor.constraint(equalTo: photoGlassPill.contentView.bottomAnchor, constant: -4),
            photoGlassPill.trailingAnchor.constraint(equalTo: free.trailingAnchor, constant: -16),
            photoBack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            photoBack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            photoBack.widthAnchor.constraint(equalToConstant: 44), photoBack.heightAnchor.constraint(equalToConstant: 44),
            photoGlassPill.bottomAnchor.constraint(equalTo: free.bottomAnchor, constant: -12),
            offloadProgressBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            offloadProgressBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            offloadProgressBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            offloadProgressBar.heightAnchor.constraint(equalToConstant: 2),
            offloadBanner.centerXAnchor.constraint(equalTo: free.centerXAnchor),
            offloadBanner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            // clear of the back button at the top left (centred: as far from the right edge)
            offloadBanner.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 66),
            offloadBanner.trailingAnchor.constraint(lessThanOrEqualTo: free.trailingAnchor, constant: -66),
        ])
        // the caption's host fills the screen above the bar (the caption sits at its bottom and
        // may grow when opened); only the caption itself takes touches
        caption.safeAreaRegions = []
        caption.view.backgroundColor = .clear
        addChild(caption)
        captionHost.addSubview(caption.view)
        view.insertSubview(captionHost, belowSubview: photoDock)
        caption.didMove(toParent: self)
        caption.view.frame = captionHost.bounds
        caption.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        captionHost.translatesAutoresizingMaskIntoConstraints = false
        captionTrailing = captionHost.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        captionPhotoConstraints = [
            captionHost.topAnchor.constraint(equalTo: view.topAnchor),
            captionHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            captionTrailing,
        ]
        captionAboveBar = captionHost.bottomAnchor.constraint(equalTo: photoDock.topAnchor)
        captionAboveLandscape = captionHost.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate(captionPhotoConstraints + [captionAboveBar])
        if gridTransition != nil {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
            pan.delegate = self
            view.addGestureRecognizer(pan)
            dismissPan = pan
        } else {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(close))
            swipe.direction = .down
            swipe.delegate = self
            view.addGestureRecognizer(swipe)
            dismissSwipe = swipe
        }
        pageChanged()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutTagsRoom()
        let landscape = isLandscapePhoto
        if lastLandscapePhoto != landscape {
            lastLandscapePhoto = landscape
            pageChanged()
        }
    }

    /// A photo is a zoomable page; a video is the player itself, so turning to it plays it.
    private func page(_ i: Int) -> UIViewController {
        guard items[i].kind == .video else {
            let p = ZoomPage(item: items[i], index: i)
            p.onTap = { [weak self] in self?.toggleChrome() }
            p.onShown = { [weak self] in self?.shown(i) }
            p.onOriginalArrived = { [weak self] in self?.markOriginalArrived(at: i) }
            p.onOffloadStatus = { [weak self] st in self?.updateOffloadBanner(for: i, state: st) }
            return p
        }
        if i == lentIndex, let lentPage { return lentPage }
        let item = items[i]
        let vp = Core.mediaViewPath(item.mediaId)
        // a video whose original is on other devices: the same player, over its preview, until
        // the original is here (`fetchPendingVideo`)
        let pending = item.isOffloaded || vp?.original == false
        // Only the media the viewer opened on goes on from where its card was; one turned to
        // starts from its beginning (seeking a new player shows its first frame before the place).
        let start = i == lentIndex && !pagesShown ? (videoPosition?(item) ?? .zero) : .zero
        let lent = i == lentIndex && !pending ? lentPlayer : nil
        let p = pending ? PlayerViewController(pendingPreview: vp?.path)
                        : PlayerViewController(url: vp?.url ?? item.fileURL, startAt: start, player: lent)
        p.isFavorited = item.isFavorite
        p.captionItem = item
        p.captionHeader = stripHeader(for: i)
        p.tagCount = item.tags.count
        if lent != nil { lentPage = p }
        p.embedding = .init(index: i, hasPrevious: i > 0, hasNext: i < items.count - 1,
                            step: { [weak self] d in self?.step(d) }, close: { [weak self] in self?.close() },
                            shown: { [weak self] in self?.shown(i) },
                            canShowControls: { [weak self] in (self?.hasAppeared ?? true) && self?.restoringFromPiP != true },
                            layoutModeChanged: { [weak self, weak p] in
                                guard let self, let p, self.currentPlayer === p else { return }
                                self.updateCaption()
                            },
                            turned: { [weak self, weak p] _ in
                                guard let self, let p, self.currentPlayer === p else { return }
                                self.pageChanged()
                            },
                            paused: { [weak self] time in
                                guard let self else { return }
                                if lent == nil { self.saveVideoPosition?(item, time) }
                            },
                            keepsPlayingOnDismiss: { [weak self] in
                                lent != nil && self?.isBeingDismissed == true
                            },
                            toggleFavorite: { [weak self] in self?.toggleFavorite() },
                            toggleTags: { [weak self] in self?.toggleTags() },
                            pipWillStart: { [weak self, weak p] in
                                guard let self else { return }
                                Self.inPiP = self
                                guard self.presentingViewController != nil else { return }
                                self.dismissingForPiP = true
                                // Clear `preferredTransition` without retaining the old Transition object
                                // so UIKit releases its internal zoom source-view hiding state immediately.
                                self.preferredTransition = nil
                                self.gridTransition?.setHiddenMediaId(nil)
                                p?.parkLayerInWindowForPiP()
                                self.onEnteringPiP?()
                                self.closeTags(animated: false) { [weak self] in self?.dismiss(animated: false) }
                            },
                            pipDidStart: { [weak self] in
                                guard let self else { return }
                                Self.inPiP = self
                                if self.presentingViewController != nil {
                                    self.dismissingForPiP = true
                                    self.preferredTransition = nil
                                    self.gridTransition?.setHiddenMediaId(nil)
                                    self.onEnteringPiP?()
                                    self.closeTags(animated: false) { [weak self] in self?.dismiss(animated: false) }
                                }
                            },
                            pipRestore: { [weak self] done in
                                guard let self else { done(true); return }
                                // The system's window flies in above everything: the controls and the
                                // caption stay hidden until it has become the video (`pipDidStop`),
                                // or it would cover the dock and then drop behind it.
                                self.restoringFromPiP = true
                                guard self.presentingViewController == nil, let host = PlayerViewController.topViewController() else {
                                    self.view.isUserInteractionEnabled = true
                                    self.hideChrome()
                                    done(true)
                                    return
                                }
                                self.dismissingForPiP = false
                                // Back from picture in picture: the viewer fades in around a black
                                // video place (no zoom from the card or tile, which would show the
                                // video a second time under the window), then the window flies
                                // into that place. The zoom or tile transition is set again for closing.
                                let gt = self.gridTransition
                                self.preferredTransition = nil
                                self.transitioningDelegate = nil
                                self.modalPresentationStyle = gt != nil ? .overFullScreen : .fullScreen
                                self.modalPresentationCapturesStatusBarAppearance = gt != nil
                                self.modalTransitionStyle = .crossDissolve
                                host.present(self, animated: true) { [weak self] in
                                    guard let self else { done(true); return }
                                    self.modalTransitionStyle = .coverVertical
                                    if let gt { self.transitioningDelegate = gt }
                                    else if let provider = self.zoomSourceProvider { self.setZoomSource(provider) }
                                    self.view.isUserInteractionEnabled = true
                                    done(true)
                                }
                            },
                            pipDidStop: { [weak self] in
                                guard let self else { return }
                                let retained = Self.inPiP === self
                                if retained { Self.inPiP = nil }
                                if self.restoringFromPiP {
                                    self.restoringFromPiP = false
                                    if self.presentingViewController != nil {
                                        UIView.animate(withDuration: 0.25) { self.revealChrome() }
                                        self.currentPlayer?.showPageControls()
                                    }
                                }
                                self.dismissingForPiP = false
                                if self.presentingViewController == nil {
                                    self.currentPlayer?.pauseIfHidden()
                                    self.finishDismissal()
                                }
                            })
        p.embedding?.viewerDragsToClose = gridTransition != nil
        return p
    }

    /// A page appeared (a swipe, an arrow, or a swipe given up halfway): it is the current one.
    /// (The page view controller does not always report the end of a transition.)
    private func shown(_ i: Int) {
        guard pages.viewControllers?.first.map({ ($0 as? ViewerPage)?.viewerIndex == i }) == true else { return }
        index = i
        pageChanged()
    }

    /// The page on screen changed: the viewer's own bar is for photos (a video has its own
    /// controls), and while a video with the seek / volume / brightness drags is on screen, a
    /// sideways swipe belongs to it (its arrows turn the page instead).
    /// A video turned on its own fills the screen alone: no caption, no paging (a swipe would
    /// cross the turned picture) until it is turned back or left with its arrows.
    private func pageChanged() {
        if items.indices.contains(index) { holdMedia(items[index].mediaId) }
        for case let p as PlayerViewController in pages.children { p.pinControls(dx: 0, shown: true) }
        endSwipeBack()
        // the photos either side are decoded ahead: a swipe shows them at once
        let near = [index - 1, index + 1].filter { items.indices.contains($0) }.map { items[$0] }.filter { $0.kind == .photo }
        MediaLoader.shared.prefetch(near, maxPixel: 2048)
        let video = currentPlayer
        if lastOffloadBannerIndex != index || video != nil {
            updateOffloadBanner(for: index, state: nil)
        }
        fetchPendingVideo()
        // a video's controls are its own: its banner always shows; a photo's goes with the tap
        if hasAppeared, !isBeingDismissed {
            offloadBanner.alpha = video != nil ? 1 : chromeAlpha
            offloadProgressBar.alpha = offloadBanner.alpha
        }
        let turned = (video?.quarterTurns ?? 0) != 0
        let landscape = isLandscapePhoto
        photoDock.isHidden = video != nil || landscape
        photoGlassPill.isHidden = video != nil || !landscape
        photoBack.isHidden = video != nil
        updateFavoriteButtons()
        updateTagsButtons()
        updateCaption()
        let scroll = pages.view.subviews.compactMap { $0 as? UIScrollView }.first
        scroll?.isScrollEnabled = items.count > 1 && ViewerRules.canTurnPages(tagsOpen: tags != nil) && (video?.dragGestures != true) && !turned
        if photoChromeFaded {
            // on a video the photo pieces are hidden now; back on a photo (a swipe given up) they return
            photoChromeFaded = false
            if video == nil {
                UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.setPhotoChromeAlpha(self.chromeAlpha) }
            } else {
                setPhotoChromeAlpha(1)
            }
        }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    /// A swipe from a photo toward a video: the photo's bar, capsule and caption (with its strip) fade as
    /// the swipe starts. They are the viewer's (they do not move with the page), and the video
    /// page reports itself only once it has appeared, a few frames after it has settled, so
    /// until then they would stand over the video's own controls.
    private var photoChromeFaded = false
    func pageViewController(_ pvc: UIPageViewController, willTransitionTo pending: [UIViewController]) {
        guard pending.first is PlayerViewController, currentPlayer == nil, hasAppeared else { return }
        photoChromeFaded = true
        // (not the back button: it stays through the swipe)
        UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.setPhotoChromeAlpha(0, back: false) }
    }

    /// A tap on a photo puts its controls and the post's text away, as a video's tap does; the
    /// next tap brings them back. They stay away while swiping through photos.
    private var chromeTappedAway = false
    private var chromeAlpha: CGFloat { chromeTappedAway ? 0 : 1 }
    private func toggleChrome() {
        chromeTappedAway.toggle()
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.setPhotoChromeAlpha(self.chromeAlpha)
            self.offloadBanner.alpha = self.chromeAlpha
            self.offloadProgressBar.alpha = self.chromeAlpha
        }
    }

    private func setPhotoChromeAlpha(_ a: CGFloat, back: Bool = true) {
        photoDock.alpha = a
        photoGlassPill.alpha = a
        if back { photoBack.alpha = a }
        captionHost.alpha = a
    }

    /// The arrows of a video page.
    private func step(_ d: Int) {
        let i = index + d
        guard items.indices.contains(i), ViewerRules.canTurnPages(tagsOpen: tags != nil) else { return }
        pages.setViewControllers([page(i)], direction: d > 0 ? .forward : .reverse, animated: true) { [weak self] _ in
            self?.index = i
            self?.pageChanged()
        }
    }

    /// The caption for the media on screen: a photo's sits above the viewer's bar; a video page
    /// shows its own (inside its rotating controls), so the viewer's is hidden then.
    private func updateCaption() {
        guard captionAboveBar != nil, captionAboveLandscape != nil else { return }
        let it = items[index]
        let landscape = isLandscapePhoto
        guard currentPlayer == nil else {
            captionHost.isHidden = true
            return
        }
        captionAboveBar.isActive = !landscape
        captionAboveLandscape.isActive = landscape
        captionAboveLandscape.constant = -tagsRoom.bottom
        captionTrailing.constant = -tagsRoom.right
        let right = tagsRoom.right > 0 ? 0 : view.safeAreaInsets.right, bottom = tagsRoom.bottom > 0 ? 0 : view.safeAreaInsets.bottom
        caption.rootView = PostCaptionView(item: it, maxExpandedHeight: (view.bounds.height - tagsRoom.bottom) * 0.45,
                                           leadingInset: 16 + view.safeAreaInsets.left,
                                           trailingInset: (landscape ? photoGlassPill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width + 32 : 16) + right,
                                           // level with the capsule (12 pt above the safe area)
                                           bottomInset: landscape ? bottom + 12 : 12,
                                           onHeight: { [weak self] h in self?.captionHost.activeHeight = h },
                                           header: stripHeader(for: index))
        stripShown = index
        captionHost.alpha = hasAppeared ? chromeAlpha : 0
        captionHost.isHidden = !PostCaptionView.shows(it) && caption.rootView.header == nil
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // only the caption's insets follow the safe area: while the viewer opens or closes its
        // chrome keeps the transition's alpha (updateCaption would show it again mid-morph)
        guard hasAppeared, !isBeingDismissed, !isBeingPresented else { return }
        let alpha = captionHost.alpha
        updateCaption()
        captionHost.alpha = alpha
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { _ in
            self.placeTagsAfterTurning()
            self.pageChanged()
        }
    }

    /// Dragging down shrinks the page with the finger and closes it on release (or springs back),
    /// a photo or a video alike; not a video whose vertical drags set volume and brightness.
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === dismissPan {
            guard tags == nil, currentPlayer?.allowsDragToClose ?? true,
                  (pages.viewControllers?.first as? ZoomPage)?.isZoomed != true,
                  let pan = g as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: view)
            return v.y > 0 && v.y > abs(v.x)
        }
        return !(g is UISwipeGestureRecognizer && (currentPlayer != nil || tags != nil))
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard g === dismissPan else { return false }
        let pageScroll = pages.view.subviews.compactMap { $0 as? UIScrollView }.first
        return other === pageScroll?.panGestureRecognizer
    }

    @objc private func handleDismissPan(_ g: UIPanGestureRecognizer) {
        guard let gt = gridTransition else { return }
        let t = g.translation(in: view)
        let v = g.velocity(in: view)
        switch g.state {
        case .began:
            panBaseMediaFrame = mediaFrame ?? view.bounds
            currentPlayer?.setBackdropShown(false)
            UIView.animate(withDuration: 0.12) { self.hideChrome() }
            let info = gt.sourceProvider(items[index], view, true)
            gt.setHiddenMediaId(info?.mediaId)
        case .changed:
            let progress = min(max(t.y / 320, 0), 1)
            let scale = max(0.42, 1 - progress * 0.48)
            pages.view.transform = CGAffineTransform(translationX: t.x, y: t.y).scaledBy(x: scale, y: scale)
            backdropView.alpha = max(0, 1 - progress * 1.15)
        case .ended, .cancelled, .failed:
            let shouldDismiss = (g.state == .ended) && (t.y > 90 || v.y > 500)
            if shouldDismiss {
                let c = pages.view.center
                let tf = pages.view.transform
                let translated = panBaseMediaFrame.offsetBy(dx: -c.x, dy: -c.y).applying(tf).offsetBy(dx: c.x, dy: c.y)
                gt.interactiveDismissStartFrame = translated
                gt.interactiveDismissBackdropAlpha = backdropView.alpha
                gt.interactiveDismissVelocity = v
                dismiss(animated: true) { [weak self] in
                    self?.finishDismissal()
                }
            } else {
                UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0, options: [.allowUserInteraction]) {
                    self.pages.view.transform = .identity
                    self.backdropView.alpha = 1
                    self.revealChrome()
                } completion: { _ in
                    self.currentPlayer?.setBackdropShown(true)
                    gt.setHiddenMediaId(nil)
                }
            }
        default:
            break
        }
    }

    /// The media of the post of `i` around it in the list (a post's media are side by side).
    private func postRange(_ i: Int) -> ClosedRange<Int> {
        let post = items[i].postId
        var lo = i, hi = i
        guard !post.isEmpty, !items[i].isLoose else { return i...i }
        while lo > 0, items[lo - 1].postId == post { lo -= 1 }
        while hi < items.count - 1, items[hi + 1].postId == post { hi += 1 }
        return lo...hi
    }

    /// The strip above the post's text for the media at `i`: none for media alone (loose media,
    /// or a post of one).
    private func stripHeader(for i: Int) -> AnyView? {
        guard ViewerRules.canTurnPages(tagsOpen: tags != nil) else { return nil }
        let r = postRange(i)
        let post = Array(items[r])
        guard PostMediaStrip.wanted(post) else { return nil }
        let lo = r.lowerBound
        return AnyView(PostMediaStrip(items: post, current: i - lo) { [weak self] j in self?.jump(to: lo + j) })
    }

    /// While a finger slides the pages, the strip follows it: past halfway, the media coming in is
    /// the one it marks (not only once the page has settled).
    private var pageScrollObservation: NSKeyValueObservation?
    private var stripShown: Int?
    /// Whether the back button showed as the current swipe began (nil: not sliding).
    private var swipeBack: Bool?

    /// The swipe is over: the page's own back button again (a video's, or the photo's).
    private func endSwipeBack() {
        guard swipeBack != nil else { return }
        swipeBack = nil
        for case let p as PlayerViewController in pages.children { p.backSuppressed = false }
        let video = currentPlayer != nil
        if photoBack.isHidden != video { photoBack.isHidden = video }
        if !video, !photoChromeFaded, photoBack.alpha != chromeAlpha { photoBack.alpha = chromeAlpha }
    }

    private func pagesScrolled(_ sv: UIScrollView) {
        guard !resizing else { return }
        let w = sv.bounds.width
        // while sliding, one back button: the viewer's, shown as it was on the page the swipe left
        if w > 0, abs(sv.contentOffset.x - w) > 0.5, hasAppeared, !closing {
            if swipeBack == nil {
                swipeBack = currentPlayer.map { $0.controlsShown } ?? (!photoBack.isHidden && photoBack.alpha > 0.5)
            }
            for case let p as PlayerViewController in pages.children where !p.backSuppressed { p.backSuppressed = true }
            // (only when it changes: the glass redraws itself on every write)
            let a: CGFloat = swipeBack == true ? 1 : 0
            if photoBack.isHidden { photoBack.isHidden = false }
            if photoBack.alpha != a { photoBack.alpha = a }
        } else if swipeBack != nil, !sv.isDragging, !sv.isDecelerating, abs(sv.contentOffset.x - w) <= 0.5 {
            endSwipeBack()   // (back at rest, perhaps without a new page)
        }
        // a video page's controls stay put on the screen while its video slides
        if w > 0 {
            for case let p as PlayerViewController in pages.children where p.isViewLoaded {
                let x = p.view.convert(CGPoint.zero, to: view).x
                p.pinControls(dx: -x, shown: abs(x) < view.bounds.width / 2)
            }
        }
        guard w > 0, currentPlayer == nil, captionAboveBar != nil, items.indices.contains(index) else { return }
        let progress = (sv.contentOffset.x - w) / w
        var shown = index
        if progress > 0.5 { shown = index + 1 } else if progress < -0.5 { shown = index - 1 }
        guard shown != (stripShown ?? index), postRange(index).contains(shown) || shown == index else { return }
        stripShown = shown
        caption.rootView.header = stripHeader(for: shown)
    }

    /// To another media at once (the strip): no sliding, the page is simply the other one.
    private func jump(to i: Int) {
        guard items.indices.contains(i), i != index, !closing, ViewerRules.canTurnPages(tagsOpen: tags != nil) else { return }
        pages.setViewControllers([page(i)], direction: i > index ? .forward : .reverse, animated: false)
        index = i
        pageChanged()
    }

    func pageViewController(_ pvc: UIPageViewController, viewControllerBefore vc: UIViewController) -> UIViewController? {
        guard let p = vc as? ViewerPage, p.viewerIndex > 0 else { return nil }
        return page(p.viewerIndex - 1)
    }
    func pageViewController(_ pvc: UIPageViewController, viewControllerAfter vc: UIViewController) -> UIViewController? {
        guard let p = vc as? ViewerPage, p.viewerIndex < items.count - 1 else { return nil }
        return page(p.viewerIndex + 1)
    }
    func pageViewController(_ pvc: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        if !completed, photoChromeFaded { pageChanged() }
        guard completed, let p = pvc.viewControllers?.first as? ViewerPage else { return }
        index = p.viewerIndex
        pageChanged()
    }

    private func updateFavoriteButtons() {
        let fav = items[index].isFavorite
        let sym = fav ? "star.fill" : "star"
        let label = fav ? L("common.unfavorite") : L("common.favorite")
        favoriteButton.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        favoriteButton.tintColor = fav ? PlayerViewController.starGold : .white
        favoriteButton.accessibilityLabel = label
        glassFavoriteButton.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        glassFavoriteButton.tintColor = fav ? PlayerViewController.starGold : .label
        glassFavoriteButton.accessibilityLabel = label
        currentPlayer?.isFavorited = fav
    }

    // MARK: Tags

    private func updateTagsButtons() {
        ViewerTagsButton.update(glassTagsButton, count: items[index].tags.count, open: tags != nil)
        currentPlayer?.tagCount = items[index].tags.count
    }

    /// The tags of the post's media as they are now (they change while the viewer is open).
    private func readTags() {
        var changed = false
        for i in postRange(index) {
            let known = Dictionary(items[i].tags.map { ($0.label, $0.models) }, uniquingKeysWith: { a, _ in a })
            let now = Core.tagViews(of: items[i].mediaId).map { TagView(label: $0.label, origin: $0.origin, models: known[$0.label] ?? []) }
            if now != items[i].tags { items[i].tags = now; changed = true }
        }
        guard changed else { return }
        didMutate = true
        updateTagsButtons()
        if !captionHost.isHidden { updateCaption() }
    }

    @objc private func toggleTags() {
        if tags != nil { closeTags() } else { openTags() }
    }

    private var tagsBeside: Bool { ViewerRules.tagsBeside(size: view.bounds.size, isPad: traitCollection.userInterfaceIdiom == .pad) }

    private func openTags() {
        guard tags == nil, tagsSheet == nil, !closing, !isBeingDismissed, let model = ViewerTagsModel(item: items[index]) else { return }
        tags = model
        // a video turned on its own stands upright again: the tags do not turn with it
        currentPlayer?.setQuarterTurns(0, animated: false)
        (pages.viewControllers?.first as? ZoomPage)?.unzoom()
        tagsChanged()
        showTags(model)
    }

    private func showTags(_ model: ViewerTagsModel) {
        // (a ground of its own: a sheet's glass over the viewer's black is a grey the text is lost on)
        let host = UIHostingController(rootView: ViewerTagsView(model: model) { [weak self] in self?.closeTags() }
            .background(Color(uiColor: .secondarySystemBackground), ignoresSafeAreaEdges: .all))
        host.overrideUserInterfaceStyle = .dark
        if tagsBeside { showPanel(host) } else { showSheet(host) }
    }

    private func showPanel(_ host: UIViewController) {
        let width = ViewerRules.tagsWidth(available: view.bounds.width) + view.safeAreaInsets.right
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        let edge = host.view.leadingAnchor.constraint(equalTo: view.trailingAnchor)
        NSLayoutConstraint.activate([edge, host.view.widthAnchor.constraint(equalToConstant: width),
                                     host.view.topAnchor.constraint(equalTo: view.topAnchor), host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        host.didMove(toParent: self)
        tagsPanel = host
        tagsPanelEdge = edge
        view.layoutIfNeeded()
        edge.constant = -width
        setTagsRoom(UIEdgeInsets(top: 0, left: 0, bottom: 0, right: width), animated: true)
    }

    private func showSheet(_ host: UIViewController) {
        host.modalPresentationStyle = .pageSheet
        if let sheet = host.sheetPresentationController {
            // (an iPad held upright too: from the bottom edge, not a card in the middle)
            sheet.traitOverrides.horizontalSizeClass = .compact
            let half = UISheetPresentationController.Detent.custom(identifier: .init("half")) { $0.maximumDetentValue * 0.5 }
            sheet.detents = [half, .large()]
            // the media above it can still be played, sought and zoomed
            sheet.largestUndimmedDetentIdentifier = half.identifier
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
            sheet.delegate = self
        }
        tagsSheet = host
        present(host, animated: true)
        setTagsRoom(sheetRoom, animated: true)
    }

    /// A sheet over half the height leaves the media the rest; on a phone held sideways it covers all.
    private var sheetRoom: UIEdgeInsets {
        guard view.bounds.height > view.bounds.width || view.bounds.height >= 600 else { return .zero }
        let safe = view.safeAreaInsets
        return UIEdgeInsets(top: 0, left: 0, bottom: ((view.bounds.height - safe.top - safe.bottom) * 0.5 + safe.bottom).rounded(), right: 0)
    }

    private func closeTags(animated: Bool = true, then done: (() -> Void)? = nil) {
        guard tags != nil else { done?(); return }
        tags = nil
        tagsChanged()
        let panel = tagsPanel, sheet = tagsSheet
        tagsPanel = nil
        tagsSheet = nil
        view.endEditing(true)
        tagsPanelEdge?.constant = 0
        tagsPanelEdge = nil
        setTagsRoom(.zero, animated: animated) {
            panel?.willMove(toParent: nil)
            panel?.view.removeFromSuperview()
            panel?.removeFromParent()
            if sheet == nil { done?() }
        }
        sheet?.dismiss(animated: animated) { done?() }
    }

    /// The sheet was swept down.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard tagsSheet === presentationController.presentedViewController else { return }
        tagsSheet = nil
        tags = nil
        tagsChanged()
        setTagsRoom(.zero, animated: true)
    }

    /// The tags opened or closed: no page is turned meanwhile, and what turns pages goes.
    private func tagsChanged() {
        for case let p as PlayerViewController in pages.children {
            p.sizeBesideTags = tags == nil ? nil : view.bounds.size
            p.captionHeader = stripHeader(for: p.viewerIndex)
        }
        pageChanged()
    }

    /// The screen turned with the tags open: the same tags, in the place they have now.
    private func placeTagsAfterTurning() {
        guard let model = tags else { return }
        for case let p as PlayerViewController in pages.children { p.sizeBesideTags = view.bounds.size }
        if tagsBeside == (tagsPanel != nil) {
            if tagsSheet != nil { setTagsRoom(sheetRoom, animated: true) }
            return
        }
        if let panel = tagsPanel {
            panel.willMove(toParent: nil)
            panel.view.removeFromSuperview()
            panel.removeFromParent()
            tagsPanel = nil
            tagsPanelEdge = nil
            showTags(model)
        } else if let sheet = tagsSheet {
            tagsSheet = nil
            sheet.dismiss(animated: false) { [weak self] in
                guard let self, self.tags === model else { return }
                self.showTags(model)
            }
        }
    }

    private func setTagsRoom(_ room: UIEdgeInsets, animated: Bool, then done: (() -> Void)? = nil) {
        tagsRoom = room
        let players = pages.children.compactMap { $0 as? PlayerViewController }
        let apply = {
            self.resizing = true
            for p in players { p.resizing = true }
            self.layoutTagsRoom()
            if self.currentPlayer == nil { self.updateCaption() }
            self.view.layoutIfNeeded()
            self.pages.view.layoutIfNeeded()
            for p in players { p.resizing = false }
            self.resizing = false
        }
        guard animated, view.window != nil, !UIAccessibility.isReduceMotionEnabled else { apply(); done?(); return }
        UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction], animations: apply) { _ in done?() }
    }

    private func layoutTagsRoom() {
        let safe = view.safeAreaInsets
        freeTrailing.constant = -max(safe.right, tagsRoom.right)
        freeBottom.constant = -max(safe.bottom, tagsRoom.bottom)
        // (not while the finger drags the page down)
        if pages.view.transform.isIdentity {
            let f = view.bounds.inset(by: tagsRoom)
            if pages.view.frame != f { pages.view.frame = f }
        }
    }

    @objc private func toggleFavorite() {
        let next = !items[index].isFavorite
        guard (try? Core.action(next ? .favorite : .unfavorite, media: [items[index].mediaId])) != nil else { return }
        items[index].favorite = next
        didMutate = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        updateFavoriteButtons()
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
    }

    /// Share the current file (other apps, Files, AirDrop, Copy, Save Image).
    @objc private func share() {
        let item = items[index]
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            presentShareSheet(for: vp.url)
            return
        }
        let alert = UIAlertController(title: L("offload.share.fetching"), message: nil, preferredStyle: .alert)
        var task: Task<Void, Never>?
        alert.addAction(UIAlertAction(title: L("common.cancel"), style: .cancel) { _ in task?.cancel() })
        topPresented.present(alert, animated: true)
        task = Task { [weak self] in
            let outcome = await OffloadSupport.ensureOriginal(item.mediaId) { st in
                if let p = st.progress {
                    alert.message = "\(Int((p * 100).rounded()))%"
                }
            }
            await MainActor.run {
                alert.dismiss(animated: true) {
                    guard let self else { return }
                    switch outcome {
                    case .done(let url):
                        if let i = self.items.firstIndex(where: { $0.mediaId == item.mediaId }) { self.markOriginalArrived(at: i) }
                        self.presentShareSheet(for: url)
                    case .unavailable, .failed:
                        let err = UIAlertController(title: L("common.notDone"), message: L("offload.share.unavailable"), preferredStyle: .alert)
                        err.addAction(UIAlertAction(title: L("common.ok"), style: .default))
                        self.topPresented.present(err, animated: true)
                    case .cancelled:
                        break
                    }
                }
            }
        }
    }

    private func presentShareSheet(for url: URL) {
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = isLandscapePhoto ? glassShareButton : shareButton
        topPresented.present(vc, animated: true)
    }
    /// (A turned video turned only itself: nothing to turn back.)
    /// The controls and the caption fade first (briefly, as in Photos): the way back into the
    /// card or tile takes the media as it shows when it starts (a video is a snapshot of its
    /// page), so anything still showing over it would shrink with it into the card.
    @objc private func close() {
        guard !closing else { return }
        if tags != nil { closeTags(animated: false) { [weak self] in self?.close() }; return }
        closing = true
        let go = { [weak self] in
            guard let self else { return }
            self.dismiss(animated: true) { [weak self] in
                self?.closing = false
                self?.finishDismissal()
            }
        }
        guard preferredTransition != nil || gridTransition != nil, view.window != nil, !UIAccessibility.isReduceMotionEnabled else { go(); return }
        fadeChromeOutForDismiss(then: go)
    }
    private var closing = false

    private func fadeChromeOutForDismiss(then done: (() -> Void)? = nil) {
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .curveEaseOut], animations: {
            self.hideChrome()
        }, completion: { _ in done?() })
    }
}
