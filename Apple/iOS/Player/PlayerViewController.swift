import UIKit
import UIKit.UIGestureRecognizerSubclass
import AVFoundation
import MediaPlayer
import AVKit
import SwiftUI

/// Custom fullscreen MP4 player (no AVPlayerViewController).
/// Double-tap: play/pause · left vertical pan: brightness · right vertical pan: volume
/// long-press: 2.5× while held · horizontal pan: seek · single tap: show/hide controls.
/// Bottom bar: play · progress · time · lock · close · picture in picture. The lock disables every
/// gesture and control (only the lock itself stays) until it is tapped again.
final class PlayerViewController: UIViewController, UIGestureRecognizerDelegate, AVPictureInPictureControllerDelegate, ViewerPage {
    /// A player shown as one page of the full-screen viewer (between the photos of a post): it
    /// plays while it is the page on screen, its close button closes the viewer, and — when the
    /// drags for seeking, volume and brightness are on, so a sideways swipe cannot turn the page —
    /// arrows on both sides step to the previous and next media.
    struct Embedding {
        var index: Int
        var hasPrevious: Bool
        var hasNext: Bool
        var step: (Int) -> Void
        var close: () -> Void
        /// It became the page on screen.
        var shown: () -> Void
        var canShowControls: () -> Bool = { true }
        /// The controls came or went (the viewer's caption follows them).
        var controlsVisible: (Bool) -> Void = { _ in }
        var mediaGeometryChanged: () -> Void = {}
        var layoutModeChanged: () -> Void = {}
        /// The video was turned on its own (the viewer hides its bar and caption and stops paging).
        var turned: (Bool) -> Void = { _ in }
        var paused: (CMTime) -> Void = { _ in }
        var keepsPlayingOnDismiss: () -> Bool = { false }
        var toggleFavorite: () -> Void = {}
        var toggleTags: () -> Void = {}
        var pipWillStart: () -> Void = {}
        var pipDidStart: () -> Void = {}
        var pipRestore: (@escaping (Bool) -> Void) -> Void = { $0(true) }
        var pipDidStop: () -> Void = {}
        /// The viewer itself follows a drag down (shrinking the page with the finger, closing or
        /// springing back), so the player adds no swipe of its own.
        var viewerDragsToClose = false
    }
    var embedding: Embedding?
    var viewerIndex: Int { embedding?.index ?? 0 }
    /// Read once: whether this player has the seek / volume / brightness drags (see `LibraryPrefs.playerGesturesOff`).
    let dragGestures = !LibraryPrefs.playerGesturesOff
    static let starGold = UIColor(red: 0.96, green: 0.72, blue: 0.0, alpha: 1)
    /// Keeps a player alive while it plays in picture-in-picture after its screen was closed.
    private static var inPiP: PlayerViewController?
    private static var pipOwner: UIViewController?
    private var pipActive = false
    /// Back from picture in picture outside the viewer: controls hidden until the window lands.
    private var restoringControls = false
    private weak var parkedPiPWindow: UIWindow?
    private var speedMenuBackdrop: UIControl?
    private var speedMenuCard: UIView?
    var isInPiP: Bool { pipActive || pip?.isPictureInPictureActive == true }
    var isFavorited = false { didSet { updateFavoriteButton() } }
    var onToggleFavorite: (() -> Void)?
    var tagCount = 0 { didSet { updateTagsButton() } }
    /// The viewer's size while its tags take some of it: this page is smaller then, but keeps the
    /// layout of the whole screen, and does not turn to its neighbours. Nil while they are closed.
    var sizeBesideTags: CGSize? {
        didSet {
            updateTagsButton()
            for b in turnButtons { b.isHidden = sizeBesideTags != nil }
        }
    }
    /// The page is growing or shrinking for the tags: the video goes along with it.
    var resizing = false
    private var turnButtons: [UIView] = []
    private let player: AVPlayer
    private let startAt: CMTime
    private var initialSeekTime: CMTime?
    private let playerLayer = AVPlayerLayer()
    private let posterView = UIImageView()
    private var posterObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var playbackVisible = false

    private let controls = UIView()
    /// Container inside `controls` (which rotates with `stage`) that hosts the viewer's post
    /// caption above the bottom dock or compact-landscape bottom row.
    let captionContainer = CaptionContainerView()
    /// Solid black bottom dock (Twitter-style) with the full-width progress bar flush along its top edge.
    private let dockView = UIView()
    private let scrubBar = IOSTopEdgeScrubBar()
    private let scrubTimeLabel: UILabel = {
        let l = UILabel()
        l.font = .monospacedDigitSystemFont(ofSize: 22, weight: .medium)
        l.textColor = .white
        l.textAlignment = .center
        l.alpha = 0
        l.isUserInteractionEnabled = false
        l.layer.shadowColor = UIColor.black.cgColor
        l.layer.shadowOpacity = 0.65
        l.layer.shadowRadius = 6
        l.layer.shadowOffset = CGSize(width: 0, height: 1)
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()
    private let pipButton = UIButton(type: .system)
    private let rotateButton = UIButton(type: .system)
    private let favoriteButton = UIButton(type: .system)
    private let shareButton = UIButton(type: .system)
    private let tagsButton = ViewerTagsButton.make(tint: .white, id: "playerTags")
    private let muteButton = UIButton(type: .system)
    private let speedButton = UIButton(type: .system)
    private let buttonRow = UIStackView()
    private let barSpacer = UIView()
    /// Compact-landscape (phone landscape) overlay chrome: top-left back button, bottom dark scrim,
    /// bottom-right translucent action pill, and bottom inline [play · scrubber · time] row.
    private let landscapeScrim = LandscapeGradientView()
    /// Back to where the viewer was opened from: at the top left, in every layout (whether or not
    /// the drags are on).
    private lazy var landscapeBackButton = ViewerBackButton.make(target: self, action: #selector(close), id: "playerClose")
    private let landscapeActionPill = UIView()
    private let landscapePillRow = UIStackView()
    private let landscapeBottomRow = UIStackView()
    private var dockConstraints: [NSLayoutConstraint] = []
    private var landscapeConstraints: [NSLayoutConstraint] = []
    private var lastCompactLandscape: Bool?
    private var playbackRate: Float = 1
    /// Everything the player shows (the video, its controls, gestures) lives on this stage. The
    /// rotate button turns only the stage a quarter turn: the app's own orientation is never
    /// changed, so nothing behind the player (the feed, the viewer) ever turns with it, nothing
    /// has to be turned back on the way out, and it works where the system does not let an app
    /// choose its orientation (an iPad with multitasking, the orientation lock).
    private let stage = UIView()
    /// The stage's safe area: the screen's, turned with the stage.
    private let safe = UILayoutGuide()
    private var safeTop: NSLayoutConstraint!, safeBottom: NSLayoutConstraint!, safeLeft: NSLayoutConstraint!, safeRight: NSLayoutConstraint!
    /// Quarter turns of the stage: 0 none, 1 clockwise, -1 counter-clockwise.
    private(set) var quarterTurns = 0
    private var url: URL
    private let lockButton = UIButton(type: .system)
    private let lockSlot = UIView()
    private var locked = false
    private var lockHideWork: DispatchWorkItem?
    private var pip: AVPictureInPictureController?
    private var volumeObservation: NSKeyValueObservation?
    private let playButton = UIButton(type: .system)
    private let timeLabel = UILabel()
    private let hud = HUDView()
    private let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 10, height: 10))
    private var hideTimer: Timer?

    private enum PanMode { case none, seek, brightness, volume }
    private var panMode = PanMode.none
    private var panStartValue: Double = 0
    private var isScrubbing = false
    private var rateBeforeBoost: Float = 1

    private var duration: Double {
        let d = player.currentItem?.duration.seconds ?? 0
        return d.isFinite ? d : 0
    }

    /// `player`: the feed card's own player, playing this video now (it goes on here, nothing is
    /// loaded or sought); it is given back with `handBack`.
    init(url: URL, startAt: CMTime = .zero, player lent: AVPlayer? = nil) {
        self.url = url
        if let lent {
            player = lent
            self.startAt = .zero
            isLentPlayer = true
        } else {
            let item = AVPlayerItem(asset: AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]))
            item.preferredForwardBufferDuration = 2
            player = AVPlayer(playerItem: item)
            self.startAt = startAt
        }
        player.automaticallyWaitsToMinimizeStalling = false
        super.init(nibName: nil, bundle: nil)
    }

    /// The card's own player, taken over as it played (it already shows its picture).
    private var isLentPlayer = false

    /// A video whose original is on other devices (Optimize Storage): the player shows its
    /// preview with all its controls, and takes the original in place once it is here
    /// (`attachOriginal`), so the page never turns into another kind of page.
    private(set) var isPending = false
    private var pendingPreviewPath: String?
    init(pendingPreview path: String?) {
        url = URL(fileURLWithPath: path ?? "/dev/null")
        player = AVPlayer()
        startAt = .zero
        isPending = true
        pendingPreviewPath = path
        player.automaticallyWaitsToMinimizeStalling = false
        super.init(nibName: nil, bundle: nil)
    }

    /// While the viewer's pages slide: the controls (and the caption with them) stay where they
    /// are on the screen, `dx` against the page's own movement, so only the video moves; of two
    /// video pages on the screen, only the one nearer the middle shows its controls.
    /// While the viewer's pages slide, its own back button (which stays put) stands in for this
    /// one, so the way back neither moves nor blinks between a photo and a video.
    var backSuppressed = false {
        didSet { if isViewLoaded { landscapeBackButton.isHidden = backSuppressed } }
    }

    func pinControls(dx: CGFloat, shown: Bool) {
        guard isViewLoaded else { return }
        let t = dx == 0 ? CGAffineTransform.identity : CGAffineTransform(translationX: dx, y: 0)
        for v in [controls, lockButton] {
            v.transform = t
            v.isHidden = !shown
        }
    }

    /// The original arrived: it plays here, in place of the preview.
    func attachOriginal(_ original: URL) {
        guard isPending else { return }
        isPending = false
        url = original
        let item = AVPlayerItem(asset: AVURLAsset(url: original, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]))
        item.preferredForwardBufferDuration = 2
        player.replaceCurrentItem(with: item)
        observeEnd()
        soundOn()
        guard isViewLoaded else { return }
        if playbackVisible {
            resumePlayback()
            updatePlayButton()
        }
    }

    private func observeEnd() {
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.player.seek(to: .zero)
            if self.playbackVisible || self.pip?.isPictureInPictureActive == true {
                self.player.play()
            }
        }
    }

    /// A second layer on this page's player for an opening transition's morph: the card's video
    /// goes on playing in it as it grows, the same player as the card's and the viewer's, so no
    /// still (a video's poster is its first frame) stands in for it. Only for a player taken over
    /// from its card: a new one has no picture yet.
    func transitionVideoView() -> UIView? {
        guard isLentPlayer, !handedBack, player.currentItem?.status == .readyToPlay else { return nil }
        let v = TransitionVideoView()
        v.playerLayer.videoGravity = .resizeAspectFill
        v.playerLayer.player = player
        return v
    }

    /// The player went back to its feed card: this screen no longer pauses or seeks it.
    private(set) var handedBack = false
    func handBack() {
        handedBack = true
        if let e = endObserver { NotificationCenter.default.removeObserver(e); endObserver = nil }
        playerLayer.player = nil
    }
    required init?(coder: NSCoder) { fatalError() }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    /// While locked, system edge swipes need a second swipe (no accidental exits).
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { locked ? .all : [] }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = Self.viewerBackdrop
        stage.backgroundColor = Self.viewerBackdrop
        stage.accessibilityIdentifier = "player"
        view.addSubview(stage)
        stage.addLayoutGuide(safe)
        safeTop = safe.topAnchor.constraint(equalTo: stage.topAnchor)
        safeBottom = stage.bottomAnchor.constraint(equalTo: safe.bottomAnchor)
        safeLeft = safe.leadingAnchor.constraint(equalTo: stage.leadingAnchor)
        safeRight = stage.trailingAnchor.constraint(equalTo: safe.trailingAnchor)
        NSLayoutConstraint.activate([safeTop, safeBottom, safeLeft, safeRight])
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        stage.layer.addSublayer(playerLayer)
        posterView.contentMode = .scaleAspectFit
        posterView.isHidden = true
        stage.addSubview(posterView)
        stage.addSubview(volumeView)
        buildControls()
        installCaption()
        if !canShowControls {
            controls.alpha = 0
            lockButton.alpha = 0
        }
        buildGestures()

        hud.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(hud)
        NSLayoutConstraint.activate([hud.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
                                     hud.topAnchor.constraint(equalTo: safe.topAnchor, constant: 40)])

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] _ in
            self?.syncProgress()
            self?.layoutMediaShade()
            self?.embedding?.mediaGeometryChanged()
        }
        // (a pending player has no item yet: nil would hear every item's end)
        if !isPending { observeEnd() }
        if let path = pendingPreviewPath, isPending {
            MediaLoader.shared.load(path: path, isVideo: false, maxPixel: 2048) { [weak self] img in
                if let img { self?.showTransitionPoster(img) }
            }
        }
        if startAt > .zero {
            initialSeekTime = startAt
            player.seek(to: startAt, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                DispatchQueue.main.async { if finished { self?.initialSeekTime = nil } }
            }
        }
        soundOn()
        // a page of the viewer starts when it is the page on screen (the next one is made early)
        if embedding == nil { player.playImmediately(atRate: 1) }
        scheduleHide()

        setUpPiP()
        // The hidden MPVolumeView (used for the volume gesture) suppresses the system volume
        // HUD, so show our own when the hardware volume buttons are pressed.
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let v = change.newValue else { return }
            DispatchQueue.main.async {
                guard let self, self.panMode != .volume else { return }
                self.hud.show(symbol: v == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", progress: Double(v))
                self.hud.hide(after: 1.2)
            }
        }
    }

    // MARK: Rotation

    static let viewerBackdrop: UIColor = .black

    /// Whether the stage (what the player shows) is wider than tall.
    private var isLandscape: Bool { stage.bounds.width > stage.bounds.height }
    /// Compact-screen landscape (iPhone physical or rotated landscape, not iPad).
    var isCompactLandscape: Bool {
        let s = sizeBesideTags ?? stage.bounds.size
        return s.width > s.height && min(s.width, s.height) < 600
    }
    /// Stage height in the player's own (possibly quarter-turned) coordinate space.
    var stageHeight: CGFloat { isViewLoaded && stage.bounds.height > 0 ? stage.bounds.height : view.bounds.height }
    /// Trailing clearance reserved for the bottom-right landscape action pill.
    var landscapeTrailingInset: CGFloat {
        guard isViewLoaded, isCompactLandscape else { return 16 }
        stage.layoutIfNeeded()
        return max(180, landscapeActionPill.bounds.width + 28)
    }

    /// Portrait ⇄ landscape for the video alone (the button at the bottom right).
    @objc private func rotate() {
        guard !locked else { return }
        setQuarterTurns(quarterTurns != 0 ? 0 : Self.turnTowardsHolding(screenLandscape: view.bounds.width > view.bounds.height, scene: view.window?.windowScene), animated: true)
    }

    /// Which way to turn: towards how the device is held when that is known (lying flat or with
    /// the orientation lock on it may not be), else clockwise.
    static func turnTowardsHolding(screenLandscape: Bool, scene: UIWindowScene?) -> Int {
        if !screenLandscape {
            switch UIDevice.current.orientation {
            case .landscapeRight: return -1   // turned clockwise: the top of the video at the left edge
            default: return 1                 // turned counter-clockwise, or not known
            }
        }
        // a landscape screen back to portrait, the way the device turns back upright
        return scene?.effectiveGeometry.interfaceOrientation == .landscapeLeft ? 1 : -1
    }

    func setQuarterTurns(_ turns: Int, animated: Bool) {
        guard turns != quarterTurns else { return }
        dismissSpeedMenu(animated: false)
        quarterTurns = turns
        rotateButton.accessibilityValue = (turns != 0) != (view.bounds.width > view.bounds.height) ? L("viewer.landscape") : L("viewer.portrait")
        let apply = {
            self.layoutStage()
            self.applyLayoutMode()
            self.stage.layoutIfNeeded()
        }
        if animated, view.window != nil {
            UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0, options: [.beginFromCurrentState], animations: apply)
        } else { apply() }
        embedding?.turned(turns != 0)
        setControls(visible: true)
    }

    /// Places the stage over the whole view, turned by `quarterTurns`, with the screen's safe
    /// area turned along (the notch of a portrait iPhone is at the side of a turned video).
    private func layoutStage() {
        let b = view.bounds
        let turned = quarterTurns != 0
        stage.transform = .identity
        stage.bounds = CGRect(origin: .zero, size: turned ? CGSize(width: b.height, height: b.width) : b.size)
        stage.center = CGPoint(x: b.midX, y: b.midY)
        stage.transform = CGAffineTransform(rotationAngle: CGFloat(quarterTurns) * .pi / 2)
        let i = view.safeAreaInsets
        let (t, l, bo, r): (CGFloat, CGFloat, CGFloat, CGFloat) = switch quarterTurns {
        case 1: (i.right, i.top, i.left, i.bottom)     // clockwise: the stage's top is the screen's right
        case -1: (i.left, i.bottom, i.right, i.top)    // counter-clockwise: its top is the screen's left
        default: (i.top, i.left, i.bottom, i.right)
        }
        safeTop.constant = t; safeLeft.constant = l; safeBottom.constant = bo; safeRight.constant = r
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        layoutStage()
        refreshCaption()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        playbackVisible = true
        if let e = embedding {
            resumePlayback()
            updatePlayButton()
            showPageControls()
            e.shown()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        playbackVisible = false
        // turned away from in the viewer: it stops (it plays on if it comes back)
        if let embedding, !isInPiP, !handedBack {
            if !embedding.keepsPlayingOnDismiss() { player.pause() }
            embedding.paused(initialSeekTime ?? player.currentTime())
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // a page left in the viewer comes back upright
        if embedding != nil, !isInPiP { setQuarterTurns(0, animated: false) }
        // A pager may reuse this controller. Keep its observers until deallocation.
        if isInPiP || Self.inPiP === self || handedBack || embedding?.keepsPlayingOnDismiss() == true { return }
        player.pause()
        // A page swiped away starts over when it comes back, and it is rewound now, while nobody
        // sees it: the pager keeps the page, so it comes back showing its first frame, never the
        // old frame jumping to another (or the first frame jumping to the old place).
        if embedding != nil {
            initialSeekTime = nil
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func mediaFrame(in view: UIView, size: CGSize) -> CGRect {
        let rect = playerLayer.videoRect
        return stage.convert(rect.isEmpty ? AVMakeRect(aspectRatio: size, insideRect: stage.bounds) : rect, to: view)
    }

    func showTransitionPoster(_ image: UIImage) {
        loadViewIfNeeded()
        guard !playerLayer.isReadyForDisplay else { return }
        posterView.image = image
        posterView.isHidden = false
        posterObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                self?.posterView.isHidden = true
                self?.posterView.image = nil
                self?.posterObservation = nil
            }
        }
    }

    /// Whether the viewer may drag this page down to close it: not while locked or turned on its
    /// own, and not when vertical drags set volume and brightness.
    var allowsDragToClose: Bool { !dragGestures && !locked && quarterTurns == 0 }

    /// The black behind the video goes while the viewer drags the page (its own backdrop fades
    /// instead, showing what is behind), and comes back if the drag is given up.
    func setBackdropShown(_ shown: Bool) {
        let c = shown ? Self.viewerBackdrop : UIColor.clear
        view.backgroundColor = c
        stage.backgroundColor = c
    }

    func setTransitionMediaHidden(_ hidden: Bool) {
        loadViewIfNeeded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.isHidden = hidden
        CATransaction.commit()
        posterView.alpha = hidden ? 0 : 1
        let backdrop = hidden ? UIColor.clear : Self.viewerBackdrop
        view.backgroundColor = backdrop
        stage.backgroundColor = backdrop
    }

    func insertTransitionMorph(_ morph: UIView) {
        loadViewIfNeeded()
        stage.insertSubview(morph, belowSubview: controls)
    }

    // MARK: Picture in picture

    private func setUpPiP() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { pipButton.isHidden = true; return }
        let p = AVPictureInPictureController(playerLayer: playerLayer)
        p?.delegate = self
        p?.canStartPictureInPictureAutomaticallyFromInline = true
        pip = p
    }

    @objc private func togglePiP() {
        guard let pip else { return }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() } else { pip.startPictureInPicture() }
    }

    func stopPiP() {
        if pip?.isPictureInPictureActive == true { pip?.stopPictureInPicture() }
    }

    func closePiPImmediately() {
        pipActive = false
        parkedPiPWindow = nil
        dismissSpeedMenu(animated: false)
        let activePiP = pip
        pip = nil
        activePiP?.delegate = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.player = nil
        playerLayer.removeFromSuperlayer()
        playerLayer.frame = .zero
        CATransaction.commit()
        if !handedBack { player.pause() }
        if activePiP?.isPictureInPictureActive == true {
            activePiP?.stopPictureInPicture()
        }
        if Self.inPiP === self { Self.inPiP = nil }
        Self.pipOwner = nil
    }

    /// Parks `playerLayer` invisibly inside the `UIWindow` at its exact screen rect during
    /// `willStart -> didStart` so the fullscreen viewer can dismiss at Frame 0 without showing
    /// lingering player/placeholder frames while AVKit animates the PiP tile out from that rect.
    func parkLayerInWindowForPiP() {
        guard let win = view.window else { return }
        let frameInWindow = stage.layer.convert(playerLayer.frame, to: win.layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        win.layer.addSublayer(playerLayer)
        playerLayer.frame = frameInWindow
        playerLayer.opacity = 0.001
        CATransaction.commit()
        parkedPiPWindow = win
    }

    func restoreLayerToStageFromPiP() {
        parkedPiPWindow = nil
        guard isViewLoaded else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if playerLayer.superlayer !== stage.layer {
            stage.layer.insertSublayer(playerLayer, at: 0)
        }
        playerLayer.frame = stage.bounds
        playerLayer.opacity = 1
        CATransaction.commit()
    }

    func pauseIfHidden() {
        if !playbackVisible && !handedBack { player.pause() }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        pipActive = true
        Self.inPiP = self
        dismissSpeedMenu(animated: false)
        if let embedding {
            embedding.pipWillStart()
        } else {
            Self.pipOwner = self
            parkLayerInWindowForPiP()
            if presentingViewController != nil {
                dismiss(animated: false)
            }
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        restoreLayerToStageFromPiP()
        if let embedding {
            embedding.pipDidStart()
        } else if presentingViewController != nil {
            dismiss(animated: false)
        }
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        restoreLayerToStageFromPiP()
        // The picture-in-picture window flies back into this layer's place and becomes the
        // video there: until it has landed (`didStop`) the place stays black, so the video never
        // shows twice (the window over the same video already playing underneath).
        hideVideoUntilPiPStops()
        if let embedding {
            embedding.pipRestore(done)
            return
        }
        // the controls come back once the window has become the video (`didStop`)
        hideControlsForDismiss()
        restoringControls = true
        guard presentingViewController == nil, let host = Self.topViewController() else { done(true); return }
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
        host.present(self, animated: true) { [weak self] in
            self?.modalTransitionStyle = .coverVertical
            done(true)
        }
    }

    private func hideVideoUntilPiPStops() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.opacity = 0
        CATransaction.commit()
        posterView.isHidden = true
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        pipActive = false
        restoreLayerToStageFromPiP()
        if let embedding {
            embedding.pipDidStop()
        } else {
            if !playbackVisible { player.pause() }
            Self.pipOwner = nil
            if restoringControls { restoringControls = false; setControls(visible: true) }
        }
        if Self.inPiP === self { Self.inPiP = nil }
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        pipActive = false
        restoreLayerToStageFromPiP()
        if Self.inPiP === self { Self.inPiP = nil }
        Self.pipOwner = nil
        embedding?.pipDidStop()
        hud.show(symbol: "pip", text: L("viewer.pipFailed"))
    }

    static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let p = top?.presentedViewController { top = p }
        return top
    }

    // MARK: Lock

    /// The lock sits in its slot among the buttons; while locked it slides sideways to the
    /// middle of the screen's width at the same height (springing there), and on unlocking it is
    /// back in its slot at once, so the two places never show a lock at the same time.
    private var lockAtSlot: [NSLayoutConstraint] = []
    private var lockAtCenter: [NSLayoutConstraint] = []

    @objc private func toggleLock() {
        dismissSpeedMenu(animated: false)
        locked.toggle()
        // the hidden controls must not take the touches meant for the lock (a turned stage still
        // hit-tested them at alpha 0, over the lock)
        controls.isUserInteractionEnabled = !locked
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        updateLockButton()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        if locked {
            hideTimer?.invalidate()
            stage.layoutIfNeeded()
            lockButton.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            NSLayoutConstraint.deactivate(lockAtSlot)
            NSLayoutConstraint.activate(lockAtCenter)
            UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { self.controls.alpha = 0 }
            UIView.animate(withDuration: 0.55, delay: 0, usingSpringWithDamping: 0.78, initialSpringVelocity: 0.3) { self.stage.layoutIfNeeded() }
            hud.show(symbol: "lock.fill", text: L("viewer.locked"))
            flashLockButton()
        } else {
            lockButton.backgroundColor = .clear
            NSLayoutConstraint.deactivate(lockAtCenter)
            NSLayoutConstraint.activate(lockAtSlot)
            UIView.performWithoutAnimation { stage.layoutIfNeeded() }
            hud.show(symbol: "lock.open.fill", text: L("viewer.unlocked"))
            setControls(visible: true)
        }
    }

    private func updateLockButton() {
        lockButton.setImage(UIImage(systemName: locked ? "lock.fill" : "lock.open", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        lockButton.accessibilityLabel = locked ? L("viewer.unlock") : L("viewer.lock")
        lockButton.accessibilityValue = locked ? L("viewer.locked") : L("viewer.notLocked")
    }

    /// While locked only the lock button exists; a tap anywhere shows it for a moment.
    private func flashLockButton() {
        lockHideWork?.cancel()
        UIView.animate(withDuration: 0.15, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { self.lockButton.alpha = 1 }
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.locked else { return }
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { self.lockButton.alpha = 0 }
        }
        lockHideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: w)
    }

    /// A video that comes here from its muted card, or is turned to again, has its sound.
    private func soundOn() {
        player.isMuted = false
        updateMuteButton()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutStage()
        applyLayoutMode()
        stage.layoutIfNeeded()
        CATransaction.begin()
        if resizing, UIView.inheritedAnimationDuration > 0 {
            CATransaction.setAnimationDuration(UIView.inheritedAnimationDuration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else { CATransaction.setDisableActions(true) }
        if parkedPiPWindow == nil { playerLayer.frame = stage.bounds }
        posterView.frame = stage.bounds
        CATransaction.commit()
        layoutMediaShade()
        if abs(stageHeight - captionStageHeight) > 1 { refreshCaption() }
        embedding?.mediaGeometryChanged()
    }


    deinit {
        if playerLayer.superlayer !== stage.layer { playerLayer.removeFromSuperlayer() }
        if let t = timeObserver { player.removeTimeObserver(t); timeObserver = nil }
        if let e = endObserver { NotificationCenter.default.removeObserver(e); endObserver = nil }
        volumeObservation = nil
        hideTimer?.invalidate()
        lockHideWork?.cancel()
    }

    private func resumePlayback() {
        guard !isPending else { return }      // nothing to play until the original is here
        if duration > 0, player.currentTime().seconds >= duration {
            player.seek(to: .zero)
        }
        player.playImmediately(atRate: playbackRate)
    }

    @objc private func toggleMute() {
        player.isMuted.toggle()
        updateMuteButton()
    }

    private func updateMuteButton() {
        let sym = player.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        muteButton.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        muteButton.accessibilityLabel = player.isMuted ? L("audio.turnOn") : nil
    }

    private static func formatRate(_ r: Float) -> String {
        r == floor(r) ? "\(Int(r))×" : String(format: "%g×", r)
    }

    private func updateSpeedButton() {
        speedButton.setTitle(Self.formatRate(playbackRate), for: .normal)
    }

    /// Presents a Liquid Glass / dark blurred speed picker directly inside `controls` (which rotates
    /// with `stage`), so quarter-turned videos always show properly oriented menu text instead of an
    /// unrotated window-level `UIMenu`.
    @objc private func toggleSpeedMenu() {
        if speedMenuBackdrop != nil {
            dismissSpeedMenu(animated: true)
            return
        }
        let backdrop = UIControl()
        backdrop.backgroundColor = .clear
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addTarget(self, action: #selector(closeSpeedMenuFromBackdrop), for: .touchDown)
        controls.addSubview(backdrop)

        let effect: UIVisualEffect
        if #available(iOS 26.0, *) { effect = UIGlassEffect(style: .regular) }
        else { effect = UIBlurEffect(style: .systemChromeMaterialDark) }
        let glass = UIVisualEffectView(effect: effect)
        glass.overrideUserInterfaceStyle = .dark
        glass.layer.cornerRadius = 16
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        glass.layer.borderWidth = 0.5
        glass.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        glass.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(glass)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(stack)

        let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]
        // every speed fits above the button: a phone on its side has little height
        let button: UIView = isCompactLandscape ? landscapeActionPill : speedButton
        let room = button.convert(button.bounds, to: controls).minY - controls.safeAreaInsets.top - 8 - 8 - 12
        let rowHeight = max(28, min(40, floor(room / CGFloat(rates.count))))
        for (idx, r) in rates.enumerated() {
            if idx > 0 {
                let sep = UIView()
                sep.backgroundColor = UIColor.white.withAlphaComponent(0.12)
                sep.translatesAutoresizingMaskIntoConstraints = false
                sep.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
                stack.addArrangedSubview(sep)
            }
            let selected = abs(r - playbackRate) < 0.01
            let row = UIButton(type: .system)
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: rowHeight).isActive = true
            row.widthAnchor.constraint(equalToConstant: 132).isActive = true

            let title = UILabel()
            title.text = Self.formatRate(r)
            title.font = .monospacedDigitSystemFont(ofSize: 15, weight: selected ? .semibold : .regular)
            title.textColor = .white
            title.isUserInteractionEnabled = false
            title.translatesAutoresizingMaskIntoConstraints = false

            let check = UIImageView(image: UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
            check.tintColor = .white
            check.isHidden = !selected
            check.isUserInteractionEnabled = false
            check.translatesAutoresizingMaskIntoConstraints = false

            row.addSubview(title)
            row.addSubview(check)
            NSLayoutConstraint.activate([
                title.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
                title.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                check.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -14),
                check.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
            row.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.playbackRate = r
                if self.player.timeControlStatus != .paused { self.player.rate = r }
                self.updateSpeedButton()
                self.dismissSpeedMenu(animated: true)
            }, for: .touchUpInside)
            stack.addArrangedSubview(row)
        }

        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: controls.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: controls.bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            stack.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            glass.trailingAnchor.constraint(equalTo: speedButton.trailingAnchor),
            glass.bottomAnchor.constraint(equalTo: button.topAnchor, constant: -8),
        ])

        speedMenuBackdrop = backdrop
        speedMenuCard = glass
        glass.alpha = 0
        glass.transform = CGAffineTransform(scaleX: 0.86, y: 0.86).translatedBy(x: 8, y: 12)
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.84, initialSpringVelocity: 0) {
            glass.alpha = 1
            glass.transform = .identity
        }
    }

    @objc private func closeSpeedMenuFromBackdrop() {
        dismissSpeedMenu(animated: true)
    }

    private func dismissSpeedMenu(animated: Bool) {
        guard let backdrop = speedMenuBackdrop else { return }
        let card = speedMenuCard
        speedMenuBackdrop = nil
        speedMenuCard = nil
        guard animated else {
            backdrop.removeFromSuperview()
            return
        }
        UIView.animate(withDuration: 0.15, delay: 0, options: [.curveEaseOut]) {
            card?.alpha = 0
            card?.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
        } completion: { _ in
            backdrop.removeFromSuperview()
        }
    }

    // MARK: Controls

    private func buildControls() {
        controls.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(controls)

        // the bottom dock, the full-width progress bar flush along its top edge: a black veil over a
        // live blur of what is under it (the video where it reaches the dock, else the black around it)
        dockView.backgroundColor = .clear
        dockView.overrideUserInterfaceStyle = .dark
        addLiveBlurBackground(to: dockView)
        dockView.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(dockView)


        pipButton.setImage(UIImage(systemName: "pip.enter", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        pipButton.tintColor = .white
        pipButton.addTarget(self, action: #selector(togglePiP), for: .touchUpInside)
        pipButton.accessibilityLabel = L("viewer.pip")
        pipButton.accessibilityIdentifier = "playerPiP"

        rotateButton.setImage(UIImage(systemName: "rotate.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        rotateButton.tintColor = .white
        rotateButton.addTarget(self, action: #selector(rotate), for: .touchUpInside)
        rotateButton.accessibilityLabel = L("viewer.rotate")
        rotateButton.accessibilityIdentifier = "playerRotate"

        lockButton.tintColor = .white
        lockButton.layer.cornerRadius = 20
        lockButton.addTarget(self, action: #selector(toggleLock), for: .touchUpInside)
        lockButton.accessibilityIdentifier = "playerLock"
        updateLockButton()

        playButton.tintColor = .white
        playButton.addTarget(self, action: #selector(togglePlay), for: .touchUpInside)

        scrubBar.onScrubBegan = { [weak self] in self?.scrubBegan() }
        scrubBar.onScrubChanged = { [weak self] f in self?.scrubChanged(fraction: f) }
        scrubBar.onScrubEnded = { [weak self] in self?.scrubEnded() }
        scrubBar.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(scrubBar)
        controls.addSubview(scrubTimeLabel)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timeLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        timeLabel.accessibilityIdentifier = "time"
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        // (a long video's time gives way to the buttons on a narrow phone)
        timeLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        timeLabel.adjustsFontSizeToFitWidth = true
        timeLabel.minimumScaleFactor = 0.7

        favoriteButton.addTarget(self, action: #selector(toggleFavorite), for: .touchUpInside)
        favoriteButton.accessibilityIdentifier = "playerFavorite"
        updateFavoriteButton()

        shareButton.setImage(UIImage(systemName: "square.and.arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        shareButton.tintColor = .white
        shareButton.addTarget(self, action: #selector(share), for: .touchUpInside)
        shareButton.accessibilityLabel = L("viewer.share")
        shareButton.accessibilityIdentifier = "playerShare"

        tagsButton.addTarget(self, action: #selector(toggleTags), for: .touchUpInside)
        tagsButton.isHidden = embedding == nil
        updateTagsButton()

        muteButton.tintColor = .white
        muteButton.addTarget(self, action: #selector(toggleMute), for: .touchUpInside)
        muteButton.accessibilityIdentifier = "playerMute"
        updateMuteButton()

        speedButton.tintColor = .white
        speedButton.setTitleColor(.white, for: .normal)
        speedButton.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        speedButton.addTarget(self, action: #selector(toggleSpeedMenu), for: .touchUpInside)
        speedButton.accessibilityLabel = L("player.speed")
        speedButton.accessibilityIdentifier = "playerSpeed"
        updateSpeedButton()

        // Compact-landscape overlay pieces (p3 design: top-left back button, bottom gradient scrim,
        // bottom-right dark translucent action pill, bottom inline play + scrubber + time row).
        landscapeScrim.isUserInteractionEnabled = false
        landscapeScrim.translatesAutoresizingMaskIntoConstraints = false
        controls.insertSubview(landscapeScrim, at: 0)

        captionContainer.translatesAutoresizingMaskIntoConstraints = false
        controls.insertSubview(captionContainer, aboveSubview: landscapeScrim)

        controls.addSubview(landscapeBackButton)
        landscapeBackButton.isHidden = backSuppressed

        landscapeActionPill.backgroundColor = UIColor.black.withAlphaComponent(0.48)
        landscapeActionPill.layer.cornerRadius = 20
        landscapeActionPill.layer.borderWidth = 0.5
        landscapeActionPill.layer.borderColor = UIColor.white.withAlphaComponent(0.16).cgColor
        landscapeActionPill.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(landscapeActionPill)

        landscapePillRow.spacing = 4
        landscapePillRow.alignment = .center
        landscapePillRow.translatesAutoresizingMaskIntoConstraints = false
        landscapeActionPill.addSubview(landscapePillRow)

        landscapeBottomRow.spacing = 10
        landscapeBottomRow.alignment = .center
        landscapeBottomRow.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(landscapeBottomRow)

        // Dock row for portrait phones & iPads
        buttonRow.spacing = 6
        buttonRow.alignment = .center
        barSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        dockView.addSubview(buttonRow)
        lockButton.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(lockButton)

        let g = safe
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: stage.topAnchor), controls.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            controls.leadingAnchor.constraint(equalTo: stage.leadingAnchor), controls.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
            captionContainer.topAnchor.constraint(equalTo: controls.topAnchor),
            captionContainer.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            captionContainer.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            dockView.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            dockView.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            dockView.bottomAnchor.constraint(equalTo: controls.bottomAnchor),
            buttonRow.topAnchor.constraint(equalTo: dockView.topAnchor, constant: 6),
            buttonRow.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12),
            buttonRow.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -12),
            buttonRow.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -4),
            buttonRow.heightAnchor.constraint(equalToConstant: 44),
            landscapeScrim.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            landscapeScrim.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            landscapeScrim.bottomAnchor.constraint(equalTo: controls.bottomAnchor),
            landscapeScrim.heightAnchor.constraint(equalToConstant: 150),
            landscapeBackButton.topAnchor.constraint(equalTo: g.topAnchor, constant: 12),
            landscapeBackButton.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12),
            landscapeBackButton.widthAnchor.constraint(equalToConstant: 44),
            landscapeBackButton.heightAnchor.constraint(equalToConstant: 44),
            landscapeBottomRow.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 14),
            landscapeBottomRow.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -14),
            landscapeBottomRow.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -6),
            landscapeBottomRow.heightAnchor.constraint(equalToConstant: 36),
            landscapeActionPill.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -14),
            landscapeActionPill.bottomAnchor.constraint(equalTo: landscapeBottomRow.topAnchor, constant: -10),
            landscapeActionPill.heightAnchor.constraint(equalToConstant: 40),
            landscapePillRow.leadingAnchor.constraint(equalTo: landscapeActionPill.leadingAnchor, constant: 8),
            landscapePillRow.trailingAnchor.constraint(equalTo: landscapeActionPill.trailingAnchor, constant: -8),
            landscapePillRow.topAnchor.constraint(equalTo: landscapeActionPill.topAnchor),
            landscapePillRow.bottomAnchor.constraint(equalTo: landscapeActionPill.bottomAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 34), playButton.heightAnchor.constraint(equalToConstant: 36),
            tagsButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 32), tagsButton.heightAnchor.constraint(equalToConstant: 36),
            favoriteButton.widthAnchor.constraint(equalToConstant: 32), favoriteButton.heightAnchor.constraint(equalToConstant: 36),
            shareButton.widthAnchor.constraint(equalToConstant: 32), shareButton.heightAnchor.constraint(equalToConstant: 36),
            lockSlot.widthAnchor.constraint(equalToConstant: 32), lockSlot.heightAnchor.constraint(equalToConstant: 36),
            pipButton.widthAnchor.constraint(equalToConstant: 32), pipButton.heightAnchor.constraint(equalToConstant: 36),
            rotateButton.widthAnchor.constraint(equalToConstant: 32), rotateButton.heightAnchor.constraint(equalToConstant: 36),
            muteButton.widthAnchor.constraint(equalToConstant: 32), muteButton.heightAnchor.constraint(equalToConstant: 36),
            speedButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 34), speedButton.heightAnchor.constraint(equalToConstant: 36),

            lockButton.widthAnchor.constraint(equalToConstant: 40), lockButton.heightAnchor.constraint(equalToConstant: 40),
        ])
        dockConstraints = [
            scrubBar.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            scrubBar.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            scrubBar.centerYAnchor.constraint(equalTo: dockView.topAnchor),
            scrubBar.heightAnchor.constraint(equalToConstant: 40),
            scrubTimeLabel.centerXAnchor.constraint(equalTo: controls.centerXAnchor),
            scrubTimeLabel.bottomAnchor.constraint(equalTo: scrubBar.topAnchor, constant: -24),
            captionContainer.bottomAnchor.constraint(equalTo: dockView.topAnchor),
        ]
        landscapeConstraints = [
            scrubBar.heightAnchor.constraint(equalToConstant: 36),
            captionContainer.bottomAnchor.constraint(equalTo: landscapeBottomRow.topAnchor, constant: -6),
        ]
        lockAtSlot = [lockButton.centerXAnchor.constraint(equalTo: lockSlot.centerXAnchor), lockButton.centerYAnchor.constraint(equalTo: lockSlot.centerYAnchor)]
        lockAtCenter = [lockButton.centerXAnchor.constraint(equalTo: stage.centerXAnchor), lockButton.centerYAnchor.constraint(equalTo: lockSlot.centerYAnchor)]
        applyLayoutMode()
        // in the viewer, with the drags on (a sideways swipe seeks): arrows to the neighbours
        if let e = embedding, dragGestures {
            for (on, symbol, label, id, action, left) in [(e.hasPrevious, "chevron.left", L("viewer.previous"), "playerPrevious", #selector(stepPrevious), true),
                                                          (e.hasNext, "chevron.right", L("viewer.next"), "playerNext", #selector(stepNext), false)] where on {
                let b = Self.makeAdaptiveNavButton(symbol: symbol, label: label, id: id, target: self, action: action)
                controls.addSubview(b)
                b.isHidden = sizeBesideTags != nil
                turnButtons.append(b)
                NSLayoutConstraint.activate([
                    b.widthAnchor.constraint(equalToConstant: 44), b.heightAnchor.constraint(equalToConstant: 44),
                    b.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
                    left ? b.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 12) : b.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -12),
                ])
            }
        }
        updatePlayButton()
    }

    private static func makeAdaptiveNavButton(symbol: String, label: String, id: String, target: Any, action: Selector) -> UIView {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) { effect = UIGlassEffect(style: .regular) }
        else { effect = UIBlurEffect(style: .systemChromeMaterial) }
        let glass = UIVisualEffectView(effect: effect)
        glass.layer.cornerRadius = 22
        glass.clipsToBounds = true
        glass.translatesAutoresizingMaskIntoConstraints = false
        let b = UIButton(type: .system)
        b.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)), for: .normal)
        b.tintColor = .label
        b.accessibilityLabel = label
        b.accessibilityIdentifier = id
        b.addTarget(target, action: action, for: .touchUpInside)
        b.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(b)
        NSLayoutConstraint.activate([
            b.topAnchor.constraint(equalTo: glass.contentView.topAnchor), b.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            b.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor), b.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
        ])
        return glass
    }

    /// Switches cleanly between the solid black bottom dock (portrait phones & iPads) and the
    /// compact-landscape p3 overlay layout (iPhones in landscape or rotated landscape).
    private func applyLayoutMode() {
        let compact = isCompactLandscape
        guard lastCompactLandscape != compact else { return }
        let hadMode = lastCompactLandscape != nil
        lastCompactLandscape = compact

        NSLayoutConstraint.deactivate(dockConstraints)
        NSLayoutConstraint.deactivate(landscapeConstraints)
        NSLayoutConstraint.deactivate(lockAtSlot)
        NSLayoutConstraint.deactivate(lockAtCenter)
        for stack in [buttonRow, landscapePillRow, landscapeBottomRow] {
            for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        }
        scrubBar.removeFromSuperview()

        dockView.isHidden = compact
        landscapeScrim.isHidden = !compact
        landscapeActionPill.isHidden = !compact
        landscapeBottomRow.isHidden = !compact

        if compact {
            [tagsButton, favoriteButton, shareButton, lockSlot, pipButton, rotateButton, muteButton, speedButton].forEach { landscapePillRow.addArrangedSubview($0) }
            [playButton, scrubBar, timeLabel].forEach { landscapeBottomRow.addArrangedSubview($0) }
            NSLayoutConstraint.activate(landscapeConstraints)
        } else {
            let items: [UIView] = [playButton, timeLabel, barSpacer, tagsButton, favoriteButton, shareButton, lockSlot, pipButton, rotateButton]
            items.forEach { buttonRow.addArrangedSubview($0) }
            controls.addSubview(scrubBar)
            NSLayoutConstraint.activate(dockConstraints)
        }
        NSLayoutConstraint.activate(locked ? lockAtCenter : lockAtSlot)
        refreshCaption()
        if hadMode { embedding?.layoutModeChanged() }
    }

    // MARK: Caption

    /// The post of this page's video. Every video page carries its own caption (inside its
    /// rotating controls, above the dock), so turning the page slides the caption away and in
    /// with its video: the next video never shows the previous post's text.
    var captionItem: FeedItem? { didSet { refreshCaption() } }
    /// Above the post's text: where this video is among its post's media (set by the viewer).
    var captionHeader: AnyView? { didSet { refreshCaption() } }
    private var captionHosting: UIHostingController<PostCaptionView>?
    private let captionHost = PassThroughView()
    private var captionStageHeight: CGFloat = 0

    private func installCaption() {
        let h = UIHostingController(rootView: PostCaptionView(item: nil))
        h.safeAreaRegions = []
        h.view.backgroundColor = .clear
        addChild(h)
        captionHost.addSubview(h.view)
        h.view.frame = captionHost.bounds
        h.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        captionHost.translatesAutoresizingMaskIntoConstraints = false
        captionContainer.addSubview(captionHost)
        NSLayoutConstraint.activate([
            captionHost.topAnchor.constraint(equalTo: captionContainer.topAnchor),
            captionHost.bottomAnchor.constraint(equalTo: captionContainer.bottomAnchor),
            captionHost.leadingAnchor.constraint(equalTo: captionContainer.leadingAnchor),
            captionHost.trailingAnchor.constraint(equalTo: captionContainer.trailingAnchor),
        ])
        h.didMove(toParent: self)
        captionHosting = h
        refreshCaption()
    }

    private func refreshCaption() {
        guard isViewLoaded, let h = captionHosting else { return }
        let it = captionItem
        let compact = isCompactLandscape
        captionStageHeight = stageHeight
        captionHost.overrideUserInterfaceStyle = compact ? .dark : .unspecified
        h.rootView = PostCaptionView(item: it, maxExpandedHeight: max(160, captionStageHeight) * 0.45,
                                     leadingInset: 16 + (safeLeft?.constant ?? 0),
                                     trailingInset: (compact ? landscapeTrailingInset : 16) + (safeRight?.constant ?? 0),
                                     bottomInset: compact ? 0 : 12,
                                     showsScrim: !compact,
                                     onHeight: { [weak self] in self?.captionHost.activeHeight = $0 },
                                     header: captionHeader)
        captionHost.isHidden = !PostCaptionView.shows(it) && captionHeader == nil
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        dismissSpeedMenu(animated: false)
        // the screen itself turned (the device was turned): it now fits by itself
        if quarterTurns != 0 { quarterTurns = 0; embedding?.turned(false) }
        coordinator.animate(alongsideTransition: { _ in
            self.layoutStage()
            self.applyLayoutMode()
            self.stage.layoutIfNeeded()
        })
    }

    /// Share the video file (to other apps, Files, AirDrop…).
    @objc private func share() {
        guard !isPending else { return }      // (the original is still on its way)
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = shareButton
        topPresented.present(vc, animated: true)
    }

    @objc private func toggleFavorite() {
        if let embedding { embedding.toggleFavorite() } else { onToggleFavorite?() }
    }

    @objc private func toggleTags() {
        dismissSpeedMenu(animated: false)
        embedding?.toggleTags()
    }
    private func updateTagsButton() { ViewerTagsButton.update(tagsButton, count: tagCount, open: sizeBesideTags != nil) }

    private func updateFavoriteButton() {
        let sym = isFavorited ? "star.fill" : "star"
        favoriteButton.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        favoriteButton.tintColor = isFavorited ? Self.starGold : .white
        favoriteButton.accessibilityLabel = isFavorited ? L("common.unfavorite") : L("common.favorite")
    }

    private func syncProgress() {
        let t = player.currentTime().seconds
        if !isScrubbing, duration > 0 { scrubBar.progress = Float(t / duration) }
        let shownText = "\(Self.fmt(isScrubbing ? Double(scrubBar.progress) * duration : t)) / \(Self.fmt(duration))"
        timeLabel.text = shownText
        scrubTimeLabel.text = shownText
        updatePlayButton()
    }

    private func updatePlayButton() {
        let name = player.timeControlStatus == .paused ? "play.fill" : "pause.fill"
        playButton.accessibilityLabel = player.timeControlStatus == .paused ? L("viewer.play") : L("viewer.pause")
        playButton.accessibilityIdentifier = "playPause"
        playButton.setImage(UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)), for: .normal)
    }

    static func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let i = Int(s)
        return i >= 3600 ? String(format: "%d:%02d:%02d", i / 3600, i / 60 % 60, i % 60) : String(format: "%d:%02d", i / 60, i % 60)
    }

    private var canShowControls: Bool { embedding?.canShowControls() ?? true }

    func showPageControls() {
        setControls(visible: true)
        soundOn()
    }

    func revealControlsForTransition() {
        guard !locked else { return }
        controls.alpha = 1
        lockButton.alpha = 1
    }

    func hideControlsForDismiss() {
        dismissSpeedMenu(animated: false)
        controls.alpha = 0
        lockButton.alpha = 0
    }

    private func setControls(visible: Bool) {
        hideTimer?.invalidate()
        if !visible { dismissSpeedMenu(animated: false) }
        guard !locked, canShowControls else { return }
        UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { self.controls.alpha = visible ? 1 : 0; self.lockButton.alpha = visible ? 1 : 0 }
        embedding?.controlsVisible(visible)
        if visible { scheduleHide() }
    }

    private func layoutMediaShade() {}

    /// Whether the controls are showing (the viewer's caption shows with them).
    var controlsShown: Bool { controls.alpha > 0.5 && !locked }
    /// How far up from the bottom the controls reach (the viewer's caption sits above them).
    var controlsClearance: CGFloat {
        guard isViewLoaded else { return 90 }
        stage.layoutIfNeeded()
        if isCompactLandscape {
            return stage.bounds.height - landscapeBottomRow.frame.minY + 6
        }
        return stage.bounds.height - dockView.frame.minY + 4
    }

    private func scheduleHide() {
        // Bottom controls stay visible on inactivity across all versions; single tap toggles manually.
        hideTimer?.invalidate()
    }

    @objc private func close() {
        if let e = embedding { e.close() } else { dismiss(animated: true) }
    }

    @objc private func stepPrevious() { embedding?.step(-1) }
    @objc private func stepNext() { embedding?.step(1) }

    @objc private func togglePlay() {
        guard !locked else { return }
        // no badge at the top: the play/pause button below shows the state and stays there
        if player.timeControlStatus == .paused { resumePlayback() } else { player.pause() }
        updatePlayButton()
        setControls(visible: true)
    }

    private func scrubBegan() {
        isScrubbing = true
        hideTimer?.invalidate()
        syncProgress()
        setScrubOverlay(active: true)
    }
    private func scrubChanged(fraction: Float) {
        let t = Double(fraction) * duration
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        syncProgress()
    }
    private func scrubEnded() {
        isScrubbing = false
        setScrubOverlay(active: false)
        scheduleHide()
    }

    private func setScrubOverlay(active: Bool) {
        UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.scrubTimeLabel.alpha = active ? 1 : 0
            self.buttonRow.alpha = active ? 0.25 : 1
            if !self.locked { self.lockButton.alpha = active ? 0.25 : 1 }
            self.captionContainer.alpha = active ? 0 : 1
        }
    }

    // MARK: Gestures

    private func buildGestures() {
        let double = UITapGestureRecognizer(target: self, action: #selector(togglePlay))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(singleTap))
        single.require(toFail: double)
        let long = UILongPressGestureRecognizer(target: self, action: #selector(longPress(_:)))
        long.minimumPressDuration = 0.25
        [double, single, long].forEach { $0.delegate = self; stage.addGestureRecognizer($0) }
        if dragGestures {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
            // a finger or the Pencil: a trackpad's or a mouse's drag does not seek or set volume / brightness
            pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue), NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            stage.addGestureRecognizer(pan)
        } else if embedding?.viewerDragsToClose != true {
            // without the drags, dragging down closes the player (or the viewer it is a page of),
            // as in the photo viewer
            let down = UISwipeGestureRecognizer(target: self, action: #selector(close))
            down.direction = .down
            down.delegate = self
            stage.addGestureRecognizer(down)
        }
    }

    private var singleTapPoint = CGPoint.zero
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        singleTapPoint = touch.location(in: stage)
        if let v = touch.view, v === lockButton || v.isDescendant(of: lockButton) { return false }
        // Locked: nothing but a single tap, which only reveals the lock button.
        if locked { return g is UITapGestureRecognizer && (g as! UITapGestureRecognizer).numberOfTapsRequired == 1 }
        if g is UISwipeGestureRecognizer { return true }
        // Leave the bottom dock / compact-landscape overlays and scrub bar to their own controls.
        guard controls.alpha > 0.01, let v = touch.view else { return true }
        if let menuBg = speedMenuBackdrop, v === menuBg || v.isDescendant(of: menuBg) { return false }
        if v === dockView || v.isDescendant(of: dockView)
            || v === scrubBar || v.isDescendant(of: scrubBar)
            || v === captionContainer || v.isDescendant(of: captionContainer)
            || v === landscapeBackButton || v.isDescendant(of: landscapeBackButton)
            || v === landscapeActionPill || v.isDescendant(of: landscapeActionPill)
            || v === landscapeBottomRow || v.isDescendant(of: landscapeBottomRow) { return false }
        return !(v is UIControl) && !(v.superview is UIControl)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g is UILongPressGestureRecognizer && other is UIPanGestureRecognizer) || (g is UIPanGestureRecognizer && other is UILongPressGestureRecognizer)
    }

    @objc private func singleTap() {
        if locked {
            // a tap on the lock's place unlocks even when the lock itself missed it
            if lockButton.alpha > 0.5, lockButton.frame.insetBy(dx: -16, dy: -16).contains(singleTapPoint) { toggleLock(); return }
            flashLockButton(); return
        }
        setControls(visible: controls.alpha < 0.5)
    }

    @objc private func longPress(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            rateBeforeBoost = player.rate == 0 ? 1 : player.rate
            player.rate = 2.5
            hud.show(symbol: "forward.fill", text: "2.5×", sticky: true)
        case .ended, .cancelled, .failed:
            player.rate = rateBeforeBoost
            hud.hide()
        default: break
        }
    }

    @objc private func pan(_ g: UIPanGestureRecognizer) {
        let tr = g.translation(in: stage)
        switch g.state {
        case .began:
            let v = g.velocity(in: stage)
            if abs(v.x) > abs(v.y) {
                panMode = .seek
                panStartValue = player.currentTime().seconds
                isScrubbing = true
            } else if g.location(in: stage).x < stage.bounds.midX {
                panMode = .brightness
                panStartValue = Double(view.window?.windowScene?.screen.brightness ?? UIScreen.main.brightness)
            } else {
                panMode = .volume
                panStartValue = Double(volumeSlider?.value ?? AVAudioSession.sharedInstance().outputVolume)
            }
        case .changed:
            switch panMode {
            case .seek:
                // A full-width drag covers min(duration, 120 s); feels precise on short clips and still fast on long ones.
                let span = min(max(duration, 1), 120)
                let target = min(max(panStartValue + Double(tr.x / stage.bounds.width) * span, 0), duration)
                player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                if duration > 0 { scrubBar.progress = Float(target / duration) }
                let delta = target - panStartValue
                hud.show(symbol: delta >= 0 ? "goforward" : "gobackward", text: "\(Self.fmt(target)) / \(Self.fmt(duration))", sticky: true)
            case .brightness:
                let v = clamp(panStartValue - Double(tr.y / (stage.bounds.height * 0.7)))
                (view.window?.windowScene?.screen ?? UIScreen.main).brightness = CGFloat(v)
                hud.show(symbol: "sun.max.fill", progress: v)
            case .volume:
                let v = clamp(panStartValue - Double(tr.y / (stage.bounds.height * 0.7)))
                if let s = volumeSlider { s.value = Float(v); s.sendActions(for: .valueChanged) } else { player.volume = Float(v) }
                hud.show(symbol: v == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", progress: v)
            case .none: break
            }
        default:
            if panMode == .seek { isScrubbing = false }
            panMode = .none
            hud.hide(after: 0.4)
        }
    }

    private func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
    private var volumeSlider: UISlider? { volumeView.subviews.compactMap { $0 as? UISlider }.first }
}
