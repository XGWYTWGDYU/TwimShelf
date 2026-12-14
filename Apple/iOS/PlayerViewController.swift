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
    private let player: AVPlayer
    private let startAt: CMTime
    private var initialSeekTime: CMTime?
    private let playerLayer = AVPlayerLayer()
    /// Where the video leaves the stage bare (its bars): the same picture filling it, blurred
    /// under a dark veil. The video itself keeps its own fit.
    private let backdrop = VideoBackdropView()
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
        applyAudioPolicy()
        guard isViewLoaded else { return }
        if playbackVisible {
            resumePlayback()
            updatePlayButton()
            autoLandscapeIfWanted()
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
        backdrop.fill.player = nil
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

        backdrop.fill.player = player
        stage.addSubview(backdrop)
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
        applyAudioPolicy()
        audioObserver = NotificationCenter.default.addObserver(forName: AudioPolicy.changed, object: nil, queue: .main) { [weak self] _ in self?.applyAudioPolicy() }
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
    var isCompactLandscape: Bool { stage.bounds.width > stage.bounds.height && min(stage.bounds.width, stage.bounds.height) < 600 }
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

    /// "自动横屏播放横屏视频": a video wider than tall, opened on a portrait screen, is turned.
    private func autoLandscapeIfWanted() {
        guard LibraryPrefs.autoLandscape, quarterTurns == 0, view.bounds.height > view.bounds.width else { return }
        let asset = AVURLAsset(url: url)
        Task { [weak self] in
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let (size, t) = try? await track.load(.naturalSize, .preferredTransform) else { return }
            let s = size.applying(t)
            guard abs(s.width) > abs(s.height) else { return }
            await MainActor.run {
                guard let self, self.playbackVisible, self.quarterTurns == 0, self.view.bounds.height > self.view.bounds.width else { return }
                self.setQuarterTurns(Self.turnTowardsHolding(screenLandscape: false, scene: self.view.window?.windowScene), animated: true)
            }
        }
    }

    private var autoTurnChecked = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        playbackVisible = true
        if let e = embedding {
            resumePlayback()
            updatePlayButton()
            showPageControls()
            e.shown()
        }
        if !autoTurnChecked, !isPending { autoTurnChecked = true; autoLandscapeIfWanted() }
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
        backdrop.still.image = image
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
        backdrop.isHidden = !shown
    }

    func setTransitionMediaHidden(_ hidden: Bool) {
        loadViewIfNeeded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.isHidden = hidden
        CATransaction.commit()
        posterView.alpha = hidden ? 0 : 1
        self.backdrop.alpha = hidden ? 0 : 1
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
        backdrop.fill.player = nil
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
            stage.layer.insertSublayer(playerLayer, above: backdrop.layer)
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

    private var audioObserver: NSObjectProtocol?

    /// Headphones-only: mute unless headphones are the current output.
    /// The user chose to hear this video through the speaker (reset when headphones go away).
    private var allowSpeaker = false
    private var hadHeadphones = AudioPolicy.headphonesConnected
    private weak var soundPrompt: UIView?

    private func applyAudioPolicy() {
        let now = AudioPolicy.headphonesConnected
        if hadHeadphones && !now { allowSpeaker = false }   // unplugged: ask again
        hadHeadphones = now
        let mute = AudioPolicy.shouldMute(allowSpeaker: allowSpeaker)
        player.isMuted = mute
        updateMuteButton()
        if !mute { soundPrompt?.removeFromSuperview(); return }
        guard canShowControls, soundPrompt == nil else { return }
        let url = url
        Task { [weak self] in
            guard await AudioPolicy.hasAudio(url) else { return }
            await MainActor.run { self?.showSoundPrompt() }
        }
    }

    /// "没有连接耳机，已静音 · 开启声音": the user may hear this video through the speaker.
    private func showSoundPrompt() {
        guard canShowControls, soundPrompt == nil, player.isMuted else { return }
        let label = UILabel()
        label.text = AudioPolicy.promptText
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .white
        let on = UIButton(type: .system)
        on.setTitle(L("audio.turnOn"), for: .normal)
        on.titleLabel?.font = .systemFont(ofSize: 14, weight: .bold)
        on.tintColor = .systemYellow
        on.accessibilityIdentifier = "soundOn"
        let box = UIStackView(arrangedSubviews: [UIImageView(image: UIImage(systemName: "speaker.slash.fill")), label, on])
        (box.arrangedSubviews[0] as? UIImageView)?.tintColor = .white
        box.spacing = 10
        box.alignment = .center
        box.isLayoutMarginsRelativeArrangement = true
        box.layoutMargins = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        box.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        box.layer.cornerRadius = 18
        box.accessibilityIdentifier = "audioBanner"
        on.addAction(UIAction { [weak self, weak box] _ in
            self?.allowSpeaker = true
            self?.player.isMuted = false
            UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, animations: { box?.alpha = 0 }) { _ in box?.removeFromSuperview() }
        }, for: .touchUpInside)
        box.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(box)
        NSLayoutConstraint.activate([box.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
                                     box.topAnchor.constraint(equalTo: safe.topAnchor, constant: 60)])
        soundPrompt = box
        box.alpha = 0
        UIView.animate(withDuration: 0.25, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { box.alpha = 1 }
        // it steps aside after a while; the video stays muted
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak box] in
            UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, animations: { box?.alpha = 0 }) { _ in box?.removeFromSuperview() }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutStage()
        applyLayoutMode()
        stage.layoutIfNeeded()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if parkedPiPWindow == nil { playerLayer.frame = stage.bounds }
        posterView.frame = stage.bounds
        backdrop.frame = stage.bounds
        CATransaction.commit()
        layoutMediaShade()
        if abs(stageHeight - captionStageHeight) > 1 { refreshCaption() }
        embedding?.mediaGeometryChanged()
    }


    deinit {
        if playerLayer.superlayer !== stage.layer { playerLayer.removeFromSuperlayer() }
        if let t = timeObserver { player.removeTimeObserver(t); timeObserver = nil }
        if let a = audioObserver { NotificationCenter.default.removeObserver(a); audioObserver = nil }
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
        allowSpeaker = player.isMuted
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

        let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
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
            row.heightAnchor.constraint(equalToConstant: 40).isActive = true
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
            glass.bottomAnchor.constraint(equalTo: isCompactLandscape ? landscapeActionPill.topAnchor : speedButton.topAnchor, constant: -8),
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

        // Twitter-style solid black bottom dock with the full-width progress bar flush along its top edge.
        dockView.backgroundColor = .black
        dockView.overrideUserInterfaceStyle = .dark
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
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        favoriteButton.addTarget(self, action: #selector(toggleFavorite), for: .touchUpInside)
        favoriteButton.accessibilityIdentifier = "playerFavorite"
        updateFavoriteButton()

        shareButton.setImage(UIImage(systemName: "square.and.arrow.up", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        shareButton.tintColor = .white
        shareButton.addTarget(self, action: #selector(share), for: .touchUpInside)
        shareButton.accessibilityLabel = L("viewer.share")
        shareButton.accessibilityIdentifier = "playerShare"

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
            [favoriteButton, shareButton, lockSlot, pipButton, rotateButton, muteButton, speedButton].forEach { landscapePillRow.addArrangedSubview($0) }
            [playButton, scrubBar, timeLabel].forEach { landscapeBottomRow.addArrangedSubview($0) }
            NSLayoutConstraint.activate(landscapeConstraints)
        } else {
            var items: [UIView] = [playButton, timeLabel, barSpacer, favoriteButton, shareButton, lockSlot, pipButton, rotateButton]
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
        present(vc, animated: true)
    }

    @objc private func toggleFavorite() {
        if let embedding { embedding.toggleFavorite() } else { onToggleFavorite?() }
    }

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
        applyAudioPolicy()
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

/// Full-width hairline progress bar sitting flush on the top edge of the Twitter-style black video bar.
/// While scrubbing, smoothly expands into a thick pill bar (like X) with rounded ends and no circular knob.
final class IOSTopEdgeScrubBar: UIControl {
    var progress: Float = 0 { didSet { updateFill() } }
    var onScrubBegan: (() -> Void)?
    var onScrubChanged: ((Float) -> Void)?
    var onScrubEnded: (() -> Void)?
    private var dragging = false { didSet { guard dragging != oldValue else { return }; animateTrack() } }
    private let trackView = UIView()
    private let fillView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        trackView.backgroundColor = UIColor.white.withAlphaComponent(0.28)
        trackView.isUserInteractionEnabled = false
        fillView.backgroundColor = .white
        fillView.isUserInteractionEnabled = false
        addSubview(trackView)
        trackView.addSubview(fillView)
        addGestureRecognizer(ScrubTouchGuard(target: nil, action: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A drag that starts on the bar scrubs: the pages' sideways swipe (and any other pan of the
    /// views around it) does not start from here, as a UISlider keeps its track to itself.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g is UIPanGestureRecognizer, g.view !== self { return false }
        return super.gestureRecognizerShouldBegin(g)
    }

    private func fraction(for touch: UITouch) -> Float {
        let x = touch.location(in: self).x
        return bounds.width > 0 ? Float(min(1, max(0, x / bounds.width))) : 0
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        dragging = true
        progress = fraction(for: touch)
        onScrubBegan?()
        onScrubChanged?(progress)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        progress = fraction(for: touch)
        onScrubChanged?(progress)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch { progress = fraction(for: touch); onScrubChanged?(progress) }
        dragging = false
        onScrubEnded?()
    }

    override func cancelTracking(with event: UIEvent?) {
        dragging = false
        onScrubEnded?()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Expand generously upward over the video edge, but stop at +6pt below the bar's midline
        // so the dock's buttonRow (starting at dockView.top + 6) is never obscured.
        let top = bounds.minY - 12
        let bottom = bounds.midY + 6
        return CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bottom - top)).contains(point)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyTrackLayout()
    }

    private func animateTrack() {
        UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.applyTrackLayout()
        }
    }

    private func applyTrackLayout() {
        let trackH: CGFloat = dragging ? 11.0 : 2.5
        let radius: CGFloat = dragging ? trackH / 2 : 0
        let y = (bounds.height - trackH) / 2
        let w = bounds.width
        trackView.frame = CGRect(x: 0, y: y, width: w, height: trackH)
        trackView.layer.cornerRadius = radius
        updateFill()
    }

    private func updateFill() {
        let w = trackView.bounds.width
        let h = trackView.bounds.height
        let fillW = max(0, min(w, w * CGFloat(progress)))
        fillView.frame = CGRect(x: 0, y: 0, width: fillW, height: h)
        fillView.layer.cornerRadius = dragging ? h / 2 : 0
    }
}

/// Holds the drags of the views around the scrub bar (the pages' sideways swipe, the viewer's
/// drag down, the player's own seek / volume / brightness drags) while a finger is on the bar,
/// wherever along the bar it went down: the whole touch scrubs. Asking those drags not to begin
/// (`gestureRecognizerShouldBegin`) is not enough on its own, so they are switched off from the
/// moment the finger lands (a recognizer sees the touch before the page scroller's delayed
/// touches reach the bar) until it lifts. It never recognizes anything itself.
private final class ScrubTouchGuard: UIGestureRecognizer {
    private var held: [UIGestureRecognizer] = []

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard held.isEmpty else { return }
        var v = view?.superview
        while let cur = v {
            for g in cur.gestureRecognizers ?? [] where g.isEnabled && (g is UIPanGestureRecognizer || g is UISwipeGestureRecognizer) {
                g.isEnabled = false
                held.append(g)
            }
            v = cur.superview
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        state = .failed
    }

    override func reset() {
        super.reset()
        held.forEach { $0.isEnabled = true }
        held.removeAll()
    }
}

/// Top-centered rounded-rectangle Liquid Glass HUD for player feedback (speed, seek, brightness, volume, lock).
final class HUDView: UIView {
    private let glass: UIVisualEffectView
    private let icon = UIImageView()
    private let label = UILabel()
    private let bar = UIProgressView(progressViewStyle: .bar)
    private var hideWork: DispatchWorkItem?

    override init(frame: CGRect) {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            effect = UIGlassEffect(style: .regular)
        } else {
            effect = UIBlurEffect(style: .systemChromeMaterialDark)
        }
        glass = UIVisualEffectView(effect: effect)
        super.init(frame: frame)
        overrideUserInterfaceStyle = .dark
        backgroundColor = .clear
        alpha = 0
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityIdentifier = "hud"

        glass.overrideUserInterfaceStyle = .dark
        glass.layer.cornerRadius = 14
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        icon.tintColor = .white
        icon.preferredSymbolConfiguration = .init(pointSize: 15, weight: .semibold)
        label.textColor = .white
        label.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        bar.progressTintColor = .white
        bar.trackTintColor = UIColor.white.withAlphaComponent(0.25)
        bar.layer.cornerRadius = 2.5
        bar.clipsToBounds = true
        let stack = UIStackView(arrangedSubviews: [icon, label, bar])
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor), glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor), glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -16),
            bar.widthAnchor.constraint(equalToConstant: 120),
            bar.heightAnchor.constraint(equalToConstant: 5),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(symbol: String, text: String? = nil, progress: Double? = nil, sticky: Bool = false) {
        icon.image = UIImage(systemName: symbol)
        label.text = text
        label.isHidden = text == nil
        accessibilityLabel = text
        bar.isHidden = progress == nil
        if let p = progress { bar.progress = Float(p) }
        hideWork?.cancel()
        if alpha < 1 { UIView.animate(withDuration: 0.12, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { self.alpha = 1 } }
        if !sticky && progress == nil { hide(after: 0.6) }
    }

    func hide(after delay: TimeInterval = 0) {
        hideWork?.cancel()
        let w = DispatchWorkItem { UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { self.alpha = 0 } }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }
}

final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    init(colors: [UIColor]) {
        super.init(frame: .zero)
        (layer as! CAGradientLayer).colors = colors.map(\.cgColor)
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Pure geometry + thumbnail snapshot of a grid tile (matching Apple Photos' `PXRegionOfInterest`).
struct GridTileTransitionInfo {
    let mediaId: String
    let frame: CGRect
    let cornerRadius: CGFloat
    let image: UIImage?
    /// Which corners are round there (a feed card rounds only the corners of the card itself:
    /// media at its top has square bottom corners), so the morph lands with the same shape.
    var corners: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
}

/// A view drawn by an `AVPlayerLayer`: it follows its view's animated frame.
private final class TransitionVideoView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// Apple Photos-style custom modal transition for the Metal photo grid (`UIViewControllerAnimatedTransitioning`
/// over `.overFullScreen`, instead of UIKit's `.zoom`). The Metal grid stays live underneath and only hides
/// the active tile (`setHiddenMediaId`) while the morph view animates between the tile rect and full screen.
private final class GridViewerTransition: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    let sourceProvider: (FeedItem, UICoordinateSpace, Bool) -> GridTileTransitionInfo?
    let setHiddenMediaId: (String?) -> Void
    private var isPresenting = true

    /// One-shot handoff state populated when committing an interactive drag-down-to-dismiss.
    var interactiveDismissStartFrame: CGRect?
    var interactiveDismissBackdropAlpha: CGFloat?
    var interactiveDismissVelocity: CGPoint?

    init(source: @escaping (FeedItem, UICoordinateSpace, Bool) -> GridTileTransitionInfo?,
         setHiddenMediaId: @escaping (String?) -> Void) {
        self.sourceProvider = source
        self.setHiddenMediaId = setHiddenMediaId
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        isPresenting = true
        return self
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        isPresenting = false
        return self
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        isPresenting ? 0.34 : 0.28
    }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        if isPresenting {
            animatePresent(using: context)
        } else {
            animateDismiss(using: context)
        }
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

    private func animatePresent(using context: any UIViewControllerContextTransitioning) {
        let container = context.containerView
        guard let viewer = context.viewController(forKey: .to) as? PhotoViewController else {
            context.completeTransition(false)
            return
        }
        let finalFrame = context.finalFrame(for: viewer)
        viewer.view.frame = finalFrame
        container.addSubview(viewer.view)
        viewer.view.layoutIfNeeded()

        let source = sourceProvider(viewer.currentItem, container, false)
        if let img = source?.image {
            viewer.showInitialTransitionPoster(img)
        }
        let destFrame = viewer.mediaFrameIn(container)

        guard let source, let destFrame, !destFrame.isEmpty, !UIAccessibility.isReduceMotionEnabled else {
            viewer.view.alpha = 0
            UIView.animate(withDuration: 0.2, animations: {
                viewer.view.alpha = 1
                viewer.revealChrome()
            }, completion: { _ in
                context.completeTransition(!context.transitionWasCancelled)
            })
            return
        }

        setHiddenMediaId(source.mediaId)

        // The viewer is there from the start with its black backdrop faded out and its media
        // hidden: the morph grows at the media's level while the backdrop, the controls and the
        // caption fade in with it (as Photos does), so nothing pops in when it lands.
        viewer.transitionBackdrop.alpha = 0
        viewer.setTransitionMediaHidden(true)

        // Explicit clipping container + inner image view: starts at exact center-cropped square
        // matching the Metal grid tile and smoothly un-crops into the full aspect-ratio destFrame
        // with zero blur-to-sharp or square-to-aspect pop.
        let morphContainer = UIView()
        morphContainer.backgroundColor = .secondarySystemBackground
        morphContainer.clipsToBounds = true
        morphContainer.isUserInteractionEnabled = false
        morphContainer.layer.cornerCurve = .continuous
        morphContainer.layer.cornerRadius = source.cornerRadius
        morphContainer.layer.maskedCorners = source.corners
        viewer.insertTransitionMorph(morphContainer)
        let host = morphContainer.superview ?? container
        morphContainer.frame = container.convert(source.frame, to: host)
        let destInHost = container.convert(destFrame, to: host)

        let morphImage = viewer.currentMediaImage ?? source.image
        let inner = UIImageView(image: morphImage)
        inner.contentMode = .scaleToFill
        let contentSize = morphImage?.size ?? destFrame.size
        inner.frame = Self.aspectFillFrame(of: contentSize, inside: source.frame.size)
        morphContainer.addSubview(inner)
        // a video playing in its card goes on playing as it grows (the same player); the still
        // stays under it only until its first frame is drawn
        if let live = viewer.currentTransitionVideoView() {
            live.frame = inner.bounds
            live.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            inner.addSubview(live)
        }

        let animator = UIViewPropertyAnimator(duration: transitionDuration(using: context), dampingRatio: 0.88) {
            morphContainer.frame = destInHost
            morphContainer.layer.cornerRadius = 0
            inner.frame = CGRect(origin: .zero, size: destInHost.size)
            viewer.transitionBackdrop.alpha = 1
            viewer.revealChrome()
        }
        animator.addCompletion { [weak self] _ in
            viewer.setTransitionMediaHidden(false)
            viewer.transitionBackdrop.alpha = 1
            morphContainer.removeFromSuperview()
            // Viewer now fully covers the grid; restore the hidden tile immediately so PiP or
            // non-animated dismiss never leaves a hole in the Metal grid.
            self?.setHiddenMediaId(nil)
            context.completeTransition(!context.transitionWasCancelled)
        }
        animator.startAnimation()
    }

    private func animateDismiss(using context: any UIViewControllerContextTransitioning) {
        let container = context.containerView
        guard let viewer = context.viewController(forKey: .from) as? PhotoViewController else {
            context.completeTransition(false)
            return
        }

        let handoffFrame = interactiveDismissStartFrame
        let startBackdropAlpha = interactiveDismissBackdropAlpha ?? 1.0
        let handoffVelocity = interactiveDismissVelocity
        interactiveDismissStartFrame = nil
        interactiveDismissBackdropAlpha = nil
        interactiveDismissVelocity = nil

        let target = sourceProvider(viewer.currentItem, container, true)
        let startFrame = handoffFrame.map { viewer.view.convert($0, to: container) }
            ?? viewer.mediaFrameIn(container)
            ?? viewer.view.bounds

        guard let target, !startFrame.isEmpty, !UIAccessibility.isReduceMotionEnabled else {
            setHiddenMediaId(nil)
            UIView.animate(withDuration: 0.22, animations: {
                viewer.view.alpha = 0
            }, completion: { _ in
                viewer.view.removeFromSuperview()
                context.completeTransition(true)
            })
            return
        }

        setHiddenMediaId(target.mediaId)

        let backdrop = UIView(frame: container.bounds)
        backdrop.backgroundColor = PlayerViewController.viewerBackdrop
        backdrop.alpha = startBackdropAlpha
        backdrop.isUserInteractionEnabled = false
        container.insertSubview(backdrop, belowSubview: viewer.view)

        // Photos morph with a crisp aspect-fill UIImageView; live videos use a snapshot of the
        // current video rect inside a clipping container so the active playback frame flies back
        // smoothly with zero distortion.
        let morphContainer = UIView(frame: startFrame)
        morphContainer.clipsToBounds = true
        morphContainer.layer.maskedCorners = target.corners
        morphContainer.backgroundColor = .secondarySystemBackground
        morphContainer.layer.cornerCurve = .continuous
        morphContainer.layer.cornerRadius = 0
        morphContainer.isUserInteractionEnabled = false

        var innerView: UIView?
        if let photoImage = viewer.currentMediaImage {
            let iv = UIImageView(image: photoImage)
            iv.contentMode = .scaleToFill
            iv.frame = morphContainer.bounds
            morphContainer.addSubview(iv)
            innerView = iv
        } else if let snap = viewer.currentVideoSnapshot(in: startFrame) {
            snap.frame = morphContainer.bounds
            morphContainer.addSubview(snap)
            innerView = snap
        } else if let thumb = target.image {
            let iv = UIImageView(image: thumb)
            iv.contentMode = .scaleToFill
            iv.frame = morphContainer.bounds
            morphContainer.addSubview(iv)
            innerView = iv
        }
        // Below the viewer, whose media is hidden and backdrop cleared: its controls and caption
        // fade out quickly over the morph instead of vanishing at once or shrinking with it.
        container.insertSubview(morphContainer, belowSubview: viewer.view)
        viewer.setTransitionMediaHidden(true)
        viewer.transitionBackdrop.alpha = 0
        UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            viewer.hideChrome()
        }

        let initialVelocity: CGVector
        if let v = handoffVelocity {
            let dx = target.frame.midX - startFrame.midX
            let dy = target.frame.midY - startFrame.midY
            let vx = abs(dx) > 1 ? min(max(v.x / dx, -6), 6) : 0
            let vy = abs(dy) > 1 ? min(max(v.y / dy, -6), 6) : 0
            initialVelocity = CGVector(dx: vx, dy: vy)
        } else {
            initialVelocity = .zero
        }

        let timing = UISpringTimingParameters(dampingRatio: 0.92, initialVelocity: initialVelocity)
        let animator = UIViewPropertyAnimator(duration: transitionDuration(using: context), timingParameters: timing)
        let targetInnerFrame = Self.aspectFillFrame(of: startFrame.size, inside: target.frame.size)
        animator.addAnimations {
            morphContainer.frame = target.frame
            morphContainer.layer.cornerRadius = target.cornerRadius
            innerView?.frame = targetInnerFrame
            backdrop.alpha = 0
        }
        animator.addCompletion { [weak self] _ in
            // Draw the tile back into the Metal grid synchronously before dropping the morph view
            // on the next tick, so no frame ever shows neither.
            self?.setHiddenMediaId(nil)
            viewer.view.removeFromSuperview()
            DispatchQueue.main.async {
                morphContainer.removeFromSuperview()
                backdrop.removeFromSuperview()
            }
            context.completeTransition(true)
        }
        animator.startAnimation()
    }
}

/// Fullscreen photo with pinch/double-tap zoom.
/// Full-screen viewer: swipe left / right through every photo and video of the list it was opened
/// from (on past the end of a post into the next one), pinch or double-tap to zoom, tap or swipe down to close; the share button sends the
/// current file to other apps, Files, AirDrop, or copies it.
final class PhotoViewController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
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

    fileprivate var currentItem: FeedItem { items[index] }

    fileprivate var currentMediaImage: UIImage? {
        guard currentPlayer == nil else { return nil }
        return (pages.viewControllers?.first as? ZoomPage)?.currentImage
    }

    fileprivate func currentVideoSnapshot(in rectInView: CGRect) -> UIView? {
        guard let player = currentPlayer else { return nil }
        let localRect = player.view.convert(rectInView, from: view)
        guard !localRect.isEmpty else { return nil }
        return player.view.resizableSnapshotView(from: localRect, afterScreenUpdates: false, withCapInsets: .zero)
    }

    fileprivate func currentTransitionVideoView() -> UIView? {
        loadViewIfNeeded()
        return currentPlayer?.transitionVideoView()
    }

    fileprivate func showInitialTransitionPoster(_ image: UIImage) {
        loadViewIfNeeded()
        if let player = currentPlayer { player.showTransitionPoster(image) }
        else { (pages.viewControllers?.first as? ZoomPage)?.showTransitionPoster(image) }
    }

    fileprivate var transitionBackdrop: UIView { backdropView }

    fileprivate func setTransitionMediaHidden(_ hidden: Bool) {
        (pages.viewControllers?.first as? ViewerPage)?.setTransitionMediaHidden(hidden)
    }

    /// Puts a transition's morph at the media's level: above the page's media and below every
    /// control and the caption, which fade over it.
    fileprivate func insertTransitionMorph(_ morph: UIView) {
        if let page = pages.viewControllers?.first as? ViewerPage { page.insertTransitionMorph(morph) }
        else { view.insertSubview(morph, aboveSubview: pages.view) }
    }

    fileprivate func mediaFrameIn(_ coordinateView: UIView) -> CGRect? {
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
            let begins = context.willBegin && self?.currentPlayer == nil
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

    fileprivate func revealChrome() {
        photoDock.alpha = chromeAlpha
        photoGlassPill.alpha = chromeAlpha
        photoBack.alpha = chromeAlpha
        captionHost.alpha = chromeAlpha
        offloadProgressBar.alpha = 1
        offloadBanner.alpha = 1
        currentPlayer?.revealControlsForTransition()
    }

    fileprivate func hideChrome() {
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
    }
    private var heldMediaId: String?
    private func holdMedia(_ id: String?) {
        guard heldMediaId != id else { return }
        if let prev = heldMediaId { Core.mediaHold(prev, held: false) }
        heldMediaId = id
        if let id {
            Core.mediaHold(id, held: true)
            Core.mediaUsed(id)
        }
    }
    private func markOriginalArrived(at i: Int) {
        guard items.indices.contains(i) else { return }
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

        // Portrait solid black bottom dock
        photoDock.backgroundColor = .black
        photoDock.overrideUserInterfaceStyle = .dark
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
        let glassRow = UIStackView(arrangedSubviews: [glassFavoriteButton, glassShareButton])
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

        NSLayoutConstraint.activate([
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
            photoGlassPill.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            photoBack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            photoBack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            photoBack.widthAnchor.constraint(equalToConstant: 44), photoBack.heightAnchor.constraint(equalToConstant: 44),
            photoGlassPill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            offloadProgressBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            offloadProgressBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            offloadProgressBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            offloadProgressBar.heightAnchor.constraint(equalToConstant: 2),
            offloadBanner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            offloadBanner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            // clear of the back button at the top left (centred: as far from the right edge)
            offloadBanner.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 66),
            offloadBanner.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -66),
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
        captionPhotoConstraints = [
            captionHost.topAnchor.constraint(equalTo: view.topAnchor),
            captionHost.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            captionHost.trailingAnchor.constraint(equalTo: view.trailingAnchor),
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
                                self.dismiss(animated: false)
                            },
                            pipDidStart: { [weak self] in
                                guard let self else { return }
                                Self.inPiP = self
                                if self.presentingViewController != nil {
                                    self.dismissingForPiP = true
                                    self.preferredTransition = nil
                                    self.gridTransition?.setHiddenMediaId(nil)
                                    self.onEnteringPiP?()
                                    self.dismiss(animated: false)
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
        updateCaption()
        let scroll = pages.view.subviews.compactMap { $0 as? UIScrollView }.first
        scroll?.isScrollEnabled = items.count > 1 && (video?.dragGestures != true) && !turned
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
        guard items.indices.contains(i) else { return }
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
        caption.rootView = PostCaptionView(item: it, maxExpandedHeight: view.bounds.height * 0.45,
                                           leadingInset: 16 + view.safeAreaInsets.left,
                                           trailingInset: (landscape ? 128 : 16) + view.safeAreaInsets.right,
                                           // level with the capsule (12 pt above the safe area)
                                           bottomInset: landscape ? view.safeAreaInsets.bottom + 12 : 12,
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
        coordinator.animate(alongsideTransition: nil) { _ in self.pageChanged() }
    }

    /// Dragging down shrinks the page with the finger and closes it on release (or springs back),
    /// a photo or a video alike; not a video whose vertical drags set volume and brightness.
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === dismissPan {
            guard currentPlayer?.allowsDragToClose ?? true,
                  (pages.viewControllers?.first as? ZoomPage)?.isZoomed != true,
                  let pan = g as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: view)
            return v.y > 0 && v.y > abs(v.x)
        }
        return !(g is UISwipeGestureRecognizer && currentPlayer != nil)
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
        guard items.indices.contains(i), i != index, !closing else { return }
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
        present(alert, animated: true)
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
                        self.present(err, animated: true)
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
        present(vc, animated: true)
    }
    /// (A turned video turned only itself: nothing to turn back.)
    /// The controls and the caption fade first (briefly, as in Photos): the way back into the
    /// card or tile takes the media as it shows when it starts (a video is a snapshot of its
    /// page), so anything still showing over it would shrink with it into the card.
    @objc private func close() {
        guard !closing else { return }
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

/// Bottom vertical dark scrim for compact-landscape video overlay legibility.
private final class LandscapeGradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    override init(frame: CGRect) {
        super.init(frame: frame)
        guard let g = layer as? CAGradientLayer else { return }
        g.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.72).cgColor]
        g.startPoint = CGPoint(x: 0.5, y: 0)
        g.endPoint = CGPoint(x: 0.5, y: 1)
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Passes touches through unless they hit an interactive descendant (such as `PassThroughView`).
final class CaptionContainerView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Takes touches only in its bottom `activeHeight` points (the caption); above, they reach what
/// is underneath.
final class PassThroughView: UIView {
    var activeHeight: CGFloat = 0
    override func point(inside p: CGPoint, with e: UIEvent?) -> Bool { p.y >= bounds.height - activeHeight && super.point(inside: p, with: e) }
}

/// A page of the full-screen viewer: its position in the list.
protocol ViewerPage: UIViewController {
    var viewerIndex: Int { get }
    /// Hides the media itself while a transition's morph stands in for it (the page's own
    /// controls stay, so they can fade in or out over the morph).
    func setTransitionMediaHidden(_ hidden: Bool)
    /// Puts a transition's morph where the media is, below the page's own controls.
    func insertTransitionMorph(_ morph: UIView)
}

/// Status reported by a viewer page to the global top offload banner.
fileprivate struct OffloadBannerState {
    var text: String?
    var progress: Float?
    var retry: (() -> Void)?
}

/// One zoomable photo of the viewer.
final class ZoomPage: UIViewController, UIScrollViewDelegate, ViewerPage {
    let item: FeedItem
    let index: Int
    var viewerIndex: Int { index }
    /// A single tap: the viewer shows or hides its controls and the post's text.
    var onTap: (() -> Void)?
    /// It became the page on screen.
    var onShown: (() -> Void)?
    var onOriginalArrived: (() -> Void)?
    fileprivate var onOffloadStatus: ((OffloadBannerState?) -> Void)?

    private var ensureTask: Task<Void, Never>?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onShown?()
        loadPhoto(pixels: 2048)
        startEnsureIfOffloaded()
    }
    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    var currentImage: UIImage? { imageView.image }
    var isZoomed: Bool { scroll.zoomScale > 1.001 }
    func showTransitionPoster(_ image: UIImage) {
        loadViewIfNeeded()
        if imageView.image == nil { imageView.image = image }
    }
    func setTransitionMediaHidden(_ hidden: Bool) {
        loadViewIfNeeded()
        imageView.isHidden = hidden
    }
    func insertTransitionMorph(_ morph: UIView) {
        loadViewIfNeeded()
        view.addSubview(morph)
    }
    func mediaFrame(in view: UIView, size: CGSize) -> CGRect {
        let frame = imageView.convert(AVMakeRect(aspectRatio: imageView.image?.size ?? size, insideRect: imageView.bounds), to: view)
        return frame.intersection(scroll.convert(scroll.bounds, to: view))
    }
    var onMediaGeometryChanged: (() -> Void)?
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onMediaGeometryChanged?()
    }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { onMediaGeometryChanged?() }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { onMediaGeometryChanged?() }

    init(item: FeedItem, index: Int) { self.item = item; self.index = index; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.delegate = self
        scroll.maximumZoomScale = item.kind == .video ? 1 : 5
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        imageView.contentMode = .scaleAspectFit
        imageView.frame = scroll.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(imageView)
        view.addSubview(scroll)

        // a copy already decoded (the card's, a neighbour's prefetch) shows at once: no black page
        // while the full picture is decoded
        imageView.image = MediaLoader.shared.anyCached(item, near: 2048)
        loadPhoto(pixels: 2048)
        let dbl = UITapGestureRecognizer(target: self, action: #selector(zoom(_:)))
        dbl.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped))
        single.require(toFail: dbl)
        view.addGestureRecognizer(dbl)
        view.addGestureRecognizer(single)
    }

    private var imageToken: MediaLoader.Token?
    private var loadedPixels: CGFloat = 0
    private func loadPhoto(pixels: CGFloat) {
        guard pixels > loadedPixels else { return }
        loadedPixels = pixels
        MediaLoader.shared.cancel(imageToken)
        imageToken = MediaLoader.shared.load(item, maxPixel: pixels) { [weak self] img in
            guard let self else { return }
            if let img { self.imageView.image = img }
            else { self.loadedPixels = 0 }
            self.onMediaGeometryChanged?()
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ensureTask?.cancel(); ensureTask = nil
        MediaLoader.shared.cancel(imageToken); imageToken = nil
        loadedPixels = 0
        imageView.image = nil
    }

    /// Back on screen (a swipe given up, or back to it): its picture again, the cached one first.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if imageView.image == nil {
            imageView.image = MediaLoader.shared.anyCached(item, near: 2048)
            loadPhoto(pixels: 2048)
        }
    }

    private func startEnsureIfOffloaded() {
        ensureTask?.cancel()
        ensureTask = nil
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            onOffloadStatus?(nil)
            return
        }
        onOffloadStatus?(OffloadBannerState(text: nil, progress: 0.05, retry: nil))
        let mediaId = item.mediaId
        ensureTask = Task { [weak self] in
            let outcome = await OffloadSupport.ensureOriginal(mediaId) { [weak self] st in
                if let p = st.progress {
                    self?.onOffloadStatus?(OffloadBannerState(text: nil, progress: Float(max(0.05, p)), retry: nil))
                }
            }
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                case .done(let url):
                    self.onOffloadStatus?(nil)
                    self.onOriginalArrived?()
                    self.loadedPixels = 0
                    MediaLoader.shared.cancel(self.imageToken)
                    self.imageToken = MediaLoader.shared.load(path: url.path, isVideo: false, maxPixel: 2048) { [weak self] img in
                        guard let self, let img else { return }
                        self.imageView.image = img
                        self.onMediaGeometryChanged?()
                    }
                case .unavailable:
                    self.onOffloadStatus?(OffloadBannerState(text: L("offload.unavailable"), progress: nil, retry: { [weak self] in self?.startEnsureIfOffloaded() }))
                case .failed:
                    self.onOffloadStatus?(OffloadBannerState(text: L("offload.failed"), progress: nil, retry: { [weak self] in self?.startEnsureIfOffloaded() }))
                case .cancelled:
                    self.onOffloadStatus?(nil)
                }
            }
        }
    }
    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scale > 1.2, item.kind == .photo { loadPhoto(pixels: 4096) }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    @objc private func zoom(_ g: UITapGestureRecognizer) {
        guard item.kind == .photo else { return }
        if scroll.zoomScale > 1 { scroll.setZoomScale(1, animated: true); return }
        let p = g.location(in: imageView)
        scroll.zoom(to: CGRect(x: p.x - 80, y: p.y - 80, width: 160, height: 160), animated: true)
    }
    @objc private func tapped() { onTap?() }
}

/// Waiting page for an offloaded video: shows its poster and fetches the original before handing off to `PlayerViewController`.

// MARK: - Where the media is among its post's

/// Above a post's text in the viewer: where the media on screen is among its post's. A post of
/// photos only shows them as small squares (tap one, or hold the row and slide along it, to go
/// to it); a post that also has videos shows a dot for each. One media alone shows nothing.
struct PostMediaStrip: View {
    let items: [FeedItem]
    let current: Int
    let onSelect: (Int) -> Void

    static let thumbSide: CGFloat = 40
    static let gap: CGFloat = 6
    /// More squares than this would not fit a phone's width: dots instead.
    static let maxThumbs = 7

    static func wanted(_ items: [FeedItem]) -> Bool { items.count > 1 }
    private var thumbs: Bool { items.count <= Self.maxThumbs && items.allSatisfy { $0.kind == .photo } }

    var body: some View {
        Group {
            if thumbs { thumbRow } else { dotRow }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(current + 1) / \(items.count)")
        .accessibilityIdentifier("photoCounter")
        .accessibilityAdjustableAction { d in
            switch d {
            case .increment where current < items.count - 1: onSelect(current + 1)
            case .decrement where current > 0: onSelect(current - 1)
            default: break
            }
        }
    }

    private var dotRow: some View {
        HStack(spacing: 7) {
            ForEach(items.indices, id: \.self) { i in
                Circle()
                    .fill(Color.white.opacity(i == current ? 1 : 0.4))
                    .frame(width: 7, height: 7)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle().inset(by: -4))
                    .onTapGesture { if i != current { onSelect(i) } }
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 2, x: 0, y: 1)
        .animation(.easeOut(duration: 0.15), value: current)
    }

    private var thumbRow: some View {
        HStack(spacing: Self.gap) {
            ForEach(items.indices, id: \.self) { i in
                StripThumb(item: items[i], selected: i == current)
            }
        }
        .contentShape(Rectangle())
        // a touch picks the square under it, and sliding along the row goes through them
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local).onChanged { v in
            let slot = Self.thumbSide + Self.gap
            let i = min(max(Int((v.location.x + Self.gap / 2) / slot), 0), items.count - 1)
            if i != current { onSelect(i) }
        })
        .sensoryFeedback(.selection, trigger: current)
    }
}

/// One photo of the strip, square-cropped; the one on screen is bright and outlined.
private struct StripThumb: View {
    let item: FeedItem
    let selected: Bool
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.white.opacity(0.18)
            if let image { Image(uiImage: image).resizable().scaledToFill() }
        }
        .frame(width: PostMediaStrip.thumbSide, height: PostMediaStrip.thumbSide)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white, lineWidth: selected ? 2 : 0))
        .opacity(selected ? 1 : 0.6)
        .animation(.easeOut(duration: 0.12), value: selected)
        .onAppear(perform: load)
        .onChange(of: item.mediaId) { _, _ in image = nil; load() }
    }

    private func load() {
        let px = PostMediaStrip.thumbSide * 3
        // whatever the card or the page already decoded; otherwise a small one, after the pages
        if let img = MediaLoader.shared.anyCached(item, near: px) { image = img; return }
        let id = item.mediaId
        MediaLoader.shared.load(item, maxPixel: px, background: true) { img in
            guard id == item.mediaId else { return }
            image = img
        }
    }
}

/// Behind a video in the player: the same picture filling the stage, blurred under a dark veil,
/// where the video's own fit leaves bars (the preview's picture until the video has frames).
final class VideoBackdropView: UIView {
    let fill = AVPlayerLayer()
    let still = UIImageView()
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
    private let veil = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        still.contentMode = .scaleAspectFill
        addSubview(still)
        fill.videoGravity = .resizeAspectFill
        layer.addSublayer(fill)
        veil.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        addSubview(blur)
        addSubview(veil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = bounds
        CATransaction.commit()
        still.frame = bounds
        blur.frame = bounds
        veil.frame = bounds
    }
}

/// The viewers' way back (photo and video alike): the system's back control at the top left, a
/// chevron on Liquid Glass (a blurred capsule before iOS 26).
enum ViewerBackButton {
    static func make(target: Any, action: Selector, id: String) -> UIButton {
        var c: UIButton.Configuration
        if #available(iOS 26.0, *) {
            c = .glass()
        } else {
            c = .gray()
            c.background.visualEffect = UIBlurEffect(style: .systemChromeMaterialDark)
            c.baseForegroundColor = .white
        }
        c.image = UIImage(systemName: "chevron.backward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        c.cornerStyle = .capsule
        c.contentInsets = .init(top: 11, leading: 11, bottom: 11, trailing: 11)
        let b = UIButton(configuration: c)
        b.addTarget(target, action: action, for: .touchUpInside)
        b.accessibilityLabel = L("viewer.close")
        b.accessibilityIdentifier = id
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }
}
