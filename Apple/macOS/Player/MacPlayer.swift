import AppKit
import AVFoundation
import Combine

/// A video being played in the viewer: what its bar shows and does.
@MainActor
final class MacPlayback: ObservableObject {
    let player: AVPlayer
    @Published private(set) var playing = false
    @Published private(set) var time: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var scrubbing = false
    @Published private(set) var silent = false
    /// Its original is not here yet: there is nothing to play.
    @Published fileprivate(set) var pending = false
    /// The chosen speed.
    @Published var speed: Float = 1 { didSet { if player.rate != 0 { player.rate = speed } } }
    static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3]
    static func speedText(_ r: Float) -> String { (r == r.rounded() ? String(Int(r)) : String(r)) + "×" }

    /// Where the drag is, when the player is still on its way to an earlier place.
    private var wanted: Double?
    private var seeking = false
    private var resumes = false

    init(player: AVPlayer) { self.player = player }

    /// What the player is at now.
    func sync() {
        let d = player.currentItem?.duration.seconds ?? 0
        if d.isFinite, d != duration { duration = d }
        let on = player.timeControlStatus != .paused
        if on != playing, !scrubbing { playing = on }
        let quiet = player.isMuted || player.volume < 0.001
        if quiet != silent { silent = quiet }
        let t = player.currentTime().seconds
        if !scrubbing, !seeking, t.isFinite, t != time { time = max(0, t) }
    }

    func play() { player.playImmediately(atRate: speed); sync() }
    func pause() { player.pause(); sync() }

    func toggleSound() {
        if silent { player.isMuted = false; if player.volume < 0.001 { player.volume = 1 } } else { player.isMuted = true }
        sync()
    }
    /// Louder or quieter by a tenth; returns the volume in percent.
    func turn(up: Bool) -> Int {
        if up { player.isMuted = false }
        player.volume = min(max(player.volume + (up ? 0.1 : -0.1), 0), 1)
        sync()
        return Int((player.volume * 100).rounded())
    }

    // MARK: Dragging

    func beginScrub() {
        guard !scrubbing, duration > 0, !pending else { return }
        resumes = playing
        scrubbing = true
        player.pause()
    }
    func scrub(to t: Double) {
        guard scrubbing else { return }
        time = min(max(0, t), duration)
        seek(time)
    }
    func endScrub() {
        guard scrubbing else { return }
        scrubbing = false
        if resumes { player.playImmediately(atRate: speed) }
        sync()
    }

    /// To this very frame; while one seek is under way the next only remembers where to go last.
    private func seek(_ t: Double) {
        wanted = t
        guard !seeking else { return }
        chase()
    }
    private func chase() {
        guard let t = wanted else { seeking = false; return }
        wanted = nil
        seeking = true
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.chase() } }
        }
    }
}

/// The video of a page of the viewer. A double-click plays and pauses it; its bar and all the
/// buttons are the viewer's (`MacPhotoView`).
final class MacPlayerView: NSView {
    static let starGold = NSColor(red: 0.96, green: 0.72, blue: 0.0, alpha: 1)
    let playback: MacPlayback
    /// It was started or stopped by hand, or got something new to show.
    var onTouched: (() -> Void)?
    private var player: AVPlayer { playback.player }
    private var initialSeekTime: CMTime?
    private let playerLayer = AVPlayerLayer()
    private let hudBox = NSView()
    private let hud = NSTextField(labelWithString: "")
    /// Its original is on other devices (Optimize Storage): the preview shows under the same
    /// controls until `attachOriginal` (the page never turns into another kind of page).
    var isPending: Bool { playback.pending }
    /// The preview, while pending.
    private let previewLayer = CALayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var readiness: NSKeyValueObservation?
    private var status: NSKeyValueObservation?

    var playbackPosition: CMTime { initialSeekTime ?? player.currentTime() }

    /// A second layer on this player for a viewer transition's morph: the video goes on playing in
    /// it (the same player as the card's and the viewer's) instead of a still, which for a video
    /// is its first frame. Opening, only a player taken over from its card has a picture already.
    func transitionVideoLayer(opening: Bool) -> AVPlayerLayer? {
        guard !handedBack, player.currentItem?.status == .readyToPlay,
              opening ? isLent : playerLayer.isReadyForDisplay else { return nil }
        let l = AVPlayerLayer(player: player)
        l.videoGravity = .resizeAspectFill
        return l
    }

    func mediaFrame(size: CGSize) -> CGRect {
        let frame = playerLayer.videoRect
        return frame.isEmpty ? AVMakeRect(aspectRatio: size, insideRect: bounds) : frame
    }

    /// The player went back to its feed card: this view no longer pauses it.
    private(set) var handedBack = false
    /// It plays the feed card's own player (given back when it closes).
    let isLent: Bool

    /// A video with only its preview here: `preview` under the controls, nothing plays yet.
    convenience init(pendingPreview preview: NSImage?) {
        self.init(url: URL(fileURLWithPath: "/dev/null"), startAt: .zero, pending: true)
        previewLayer.contents = preview
    }

    /// The original arrived: it plays here, in place of the preview.
    func attachOriginal(_ url: URL) {
        guard isPending else { return }
        playback.pending = false
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        item.preferredForwardBufferDuration = 2
        player.replaceCurrentItem(with: item)
        observeEnd()
        playback.play()
        onTouched?()
    }

    private func observeEnd() {
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.playback.scrubbing else { return }
                self.player.seek(to: .zero)
                self.playback.play()
            }
        }
    }

    /// `player`: the feed card's own player, playing this video now (it goes on here: nothing is
    /// loaded or sought), given back with `handBack`.
    init(url: URL, startAt: CMTime, player lent: AVPlayer? = nil, pending: Bool = false) {
        isLent = lent != nil
        if let lent {
            playback = MacPlayback(player: lent)
        } else if pending {
            playback = MacPlayback(player: AVPlayer())
        } else {
            let item = AVPlayerItem(asset: AVURLAsset(url: url))
            item.preferredForwardBufferDuration = 2
            playback = MacPlayback(player: AVPlayer(playerItem: item))
        }
        playback.pending = pending
        super.init(frame: .zero)
        player.automaticallyWaitsToMinimizeStalling = false
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        previewLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(previewLayer)
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        if !isLent {
            // the page's poster shows until the first frame is there
            playerLayer.opacity = 0
            readiness = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async {
                    guard let self, self.playerLayer.isReadyForDisplay else { return }
                    CATransaction.begin(); CATransaction.setDisableActions(true)
                    self.playerLayer.opacity = 1
                    self.previewLayer.isHidden = true
                    CATransaction.commit()
                    self.readiness = nil
                }
            }
        }
        layer?.addSublayer(playerLayer)

        hudBox.wantsLayer = true
        hudBox.alphaValue = 0
        let hudBg = NSGlassEffectView()
        hudBg.cornerRadius = 14
        hudBg.translatesAutoresizingMaskIntoConstraints = false
        hudBox.addSubview(hudBg)
        hud.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        hud.textColor = .white
        hud.alignment = .center
        hud.translatesAutoresizingMaskIntoConstraints = false
        hudBox.addSubview(hud)
        hudBox.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hudBox)
        NSLayoutConstraint.activate([
            hudBg.topAnchor.constraint(equalTo: hudBox.topAnchor), hudBg.bottomAnchor.constraint(equalTo: hudBox.bottomAnchor),
            hudBg.leadingAnchor.constraint(equalTo: hudBox.leadingAnchor), hudBg.trailingAnchor.constraint(equalTo: hudBox.trailingAnchor),
            hud.topAnchor.constraint(equalTo: hudBox.topAnchor, constant: 10), hud.bottomAnchor.constraint(equalTo: hudBox.bottomAnchor, constant: -10),
            hud.leadingAnchor.constraint(equalTo: hudBox.leadingAnchor, constant: 16), hud.trailingAnchor.constraint(equalTo: hudBox.trailingAnchor, constant: -16),
            hudBox.centerXAnchor.constraint(equalTo: centerXAnchor), hudBox.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 16),
        ])

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.playback.sync() }
        }
        status = player.observe(\.timeControlStatus) { [weak self] _, _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.playback.sync() } }
        }
        // (a pending player has no item yet: nil would hear every item's end)
        if !pending { observeEnd() }
        // the card's own player is at its moment already (and with sound now: the viewer's)
        if startAt > .zero, !isLent {
            initialSeekTime = startAt
            player.seek(to: startAt, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                DispatchQueue.main.async { if finished { self?.initialSeekTime = nil } }
            }
        }
        if isLent { player.isMuted = false }
        if !pending { playback.play() }
    }
    required init?(coder: NSCoder) { fatalError() }

    func teardown() {
        if !handedBack { player.pause() }
        status = nil
        if let t = timeObserver { player.removeTimeObserver(t); timeObserver = nil }
        if let e = endObserver { NotificationCenter.default.removeObserver(e); endObserver = nil }
    }

    /// Gives the feed card its player back (playing on): this view lets go of it.
    func handBack() {
        handedBack = true
        teardown()
        readiness = nil
        playerLayer.player = nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        previewLayer.frame = bounds
        CATransaction.commit()
    }

    private func flash(_ text: String) {
        hud.stringValue = text
        NSAnimationContext.runAnimationGroup { $0.duration = 0.1; $0.timingFunction = .springy; hudBox.animator().alphaValue = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, self.hud.stringValue == text else { return }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; $0.timingFunction = .springy; self.hudBox.animator().alphaValue = 0 }
        }
    }

    func togglePlay() {
        guard !isPending else { return }      // nothing to play until the original is here
        if player.timeControlStatus == .paused { playback.play(); flash("▶︎") } else { playback.pause(); flash("❚❚") }
        onTouched?()
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2 { togglePlay() }
    }

    /// Space, ↑ and ↓ (volume), for the viewer that shows this player as a page.
    func handleViewerKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 49: togglePlay()
        case 126: flash("🔊 \(playback.turn(up: true))%")
        case 125: flash("🔊 \(playback.turn(up: false))%")
        default: return false
        }
        return true
    }
}

/// A viewer control: adaptive frosted circle (light glass in Light mode, dark glass in Dark mode),
/// slightly stronger while hovered and pressed.
final class ViewerRoundButton: NSButton {
    private let diameter: CGFloat
    private var hovering = false { didSet { restyle() } }

    init(diameter: CGFloat) {
        self.diameter = diameter
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        wantsLayer = true
        layer?.cornerRadius = diameter / 2
        layer?.borderWidth = 0.5
        restyle()
        widthAnchor.constraint(equalToConstant: diameter).isActive = true
        heightAnchor.constraint(equalToConstant: diameter).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }
    // a symbol image gives the button alignment insets, which would stretch the circle
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override var isHighlighted: Bool { didSet { restyle() } }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle()
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private func restyle() {
        contentTintColor = .white
        let a: CGFloat = isHighlighted ? 0.7 : hovering ? 0.55 : 0.4
        layer?.backgroundColor = NSColor.black.withAlphaComponent(a).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
    }
}
