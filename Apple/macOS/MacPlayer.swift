import AppKit
import AVFoundation
import AVKit
import CoreImage
import SwiftUI

/// Custom MP4 player shown inside the main window (no extra window, no AVPlayerView).
/// Double-click = play/pause · Space / ←→ / ↑↓ / Esc / F keys. The controls (play · progress ·
/// time · speed · share · close · picture in picture) sit right on the video, without a bar behind them.
/// A viewer whose controls and caption can fade in after it opened (instead of appearing at once).
protocol MacViewerChrome: NSView {
    func prepareChromeFadeIn()
    func fadeInChrome()
}

/// The viewers' bottom bars: a black veil over a live blur of whatever lies under them (the video
/// where it reaches the bar, else the black around it). Put behind the bar's other subviews.
func addLiveBlurBackground(to bar: NSView) {
    let blur = NSVisualEffectView()
    blur.material = .underWindowBackground
    blur.blendingMode = .withinWindow
    blur.state = .active
    blur.appearance = NSAppearance(named: .darkAqua)
    let veil = NSView()
    veil.wantsLayer = true
    veil.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
    for v in [veil, blur] {
        v.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(v, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: bar.topAnchor), v.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
                                     v.leadingAnchor.constraint(equalTo: bar.leadingAnchor), v.trailingAnchor.constraint(equalTo: bar.trailingAnchor)])
    }
}

final class MacPlayerView: NSView, MacViewerChrome {
    /// Called when the user closes the player (close button or Esc).
    var onClose: (() -> Void)?
    /// Called when the user toggles the favorite button next to share.
    var onToggleFavorite: (() -> Void)?
    var isFavorited = false { didSet { updateFavoriteButton() } }
    /// Notifies the parent viewer when the bottom control bar shows or hides (so the caption follows).
    var onControlsVisible: ((Bool) -> Void)?
    /// Picture in picture started (the host hides the player but keeps it) / ended.
    static let barHeight: CGFloat = 52
    static let starGold = NSColor(red: 0.96, green: 0.72, blue: 0.0, alpha: 1)
    private let player: AVPlayer
    private var initialSeekTime: CMTime?
    private let playerLayer = AVPlayerLayer()
    var onMediaGeometryChanged: (() -> Void)?
    private let hudBox = NSView()
    private let hud = NSTextField(labelWithString: "")
    private let scrubBar = MacTopEdgeScrubBar()
    private let time = NSTextField(labelWithString: "0:00 / 0:00")
    private let playButton = NSButton()
    private let favoriteButton = NSButton()
    private let shareButton = NSButton()
    private var fileURL: URL
    /// Its original is on other devices (Optimize Storage): the preview shows under the same
    /// controls until `attachOriginal` (the page never turns into another kind of page).
    private(set) var isPending = false
    /// The preview, while pending.
    private let previewLayer = CALayer()
    /// Back, at the top left (a Liquid Glass button).
    private let backButton = NSButton()
    private var controlsLeading: NSLayoutConstraint!
    private var controlsTrailing: NSLayoutConstraint!
    private var backHeight: NSLayoutConstraint!
    /// Where the way back is, from the top; nil: below the title bar.
    var backTop: CGFloat? { didSet { if backTop != oldValue { placeBack() } } }
    private func placeBack() { backHeight?.constant = backTop ?? safeAreaInsets.top + 12 }

    /// While the viewer's pages slide: the controls stay where they are on the screen, `dx`
    /// against the page's movement, so only the video moves (hidden past halfway).
    func pinControls(dx: CGFloat, shown: Bool) {
        guard controlsLeading != nil else { return }
        if controlsLeading.constant != dx { controlsLeading.constant = dx; controlsTrailing.constant = dx }
        controls.isHidden = !shown
    }
    /// The bottom dock with the progress track flush along its top edge: a dark veil over a live
    /// blur of what is under it (the video where it reaches the dock, else the black around it).
    private let controls = NSView()
    private let dockSurface = NSView()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var readiness: NSKeyValueObservation?
    private var hideTimer: Timer?
    private var scrubbing = false
    private let dockRow = NSStackView()
    private let scrubTimeLabel: NSTextField = {
        let l = NSTextField(labelWithString: "")
        l.font = .monospacedDigitSystemFont(ofSize: 22, weight: .medium)
        l.textColor = .white
        l.alignment = .center
        l.alphaValue = 0
        l.wantsLayer = true
        l.shadow = {
            let s = NSShadow()
            s.shadowColor = NSColor.black.withAlphaComponent(0.65)
            s.shadowBlurRadius = 6
            s.shadowOffset = NSSize(width: 0, height: -1)
            return s
        }()
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }()
    /// Shown as a page of the media viewer: the viewer handles the keys, and its backdrop stays
    /// clear so the page's poster image shows seamlessly until the first video frame is ready.
    var embedded = false { didSet { applyBackdropColor() } }

    private var duration: Double { let d = player.currentItem?.duration.seconds ?? 0; return d.isFinite ? d : 0 }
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

    /// Share menu for the video file (other apps, AirDrop, Messages…).
    @objc private func shareTapped() { guard !isPending else { return }; NSSharingServicePicker(items: [fileURL]).show(relativeTo: shareButton.bounds, of: shareButton, preferredEdge: .minY) }

    /// The player went back to its feed card: this view no longer pauses it.
    private(set) var handedBack = false
    /// It plays the feed card's own player (given back when it closes).
    let isLent: Bool

    /// `player`: the feed card's own player, playing this video now (it goes on here: nothing is
    /// loaded or sought), given back with `handBack`.
    /// A video with only its preview here: `preview` under the controls, nothing plays yet.
    convenience init(pendingPreview preview: NSImage?) {
        self.init(url: URL(fileURLWithPath: "/dev/null"), startAt: .zero, pending: true)
        previewLayer.contents = preview
    }


    /// The original arrived: it plays here, in place of the preview.
    func attachOriginal(_ url: URL) {
        guard isPending else { return }
        isPending = false
        fileURL = url
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        item.preferredForwardBufferDuration = 2
        player.replaceCurrentItem(with: item)
        observeEnd()
        player.playImmediately(atRate: speed)
        scheduleHide()
    }

    private func observeEnd() {
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
            self?.player.seek(to: .zero); self?.player.play()
        }
    }

    init(url: URL, startAt: CMTime, player lent: AVPlayer? = nil, pending: Bool = false) {
        fileURL = url
        isLent = lent != nil
        isPending = pending
        if let lent {
            player = lent
        } else if pending {
            player = AVPlayer()
        } else {
            let item = AVPlayerItem(asset: AVURLAsset(url: url))
            item.preferredForwardBufferDuration = 2
            player = AVPlayer(playerItem: item)
        }
        player.automaticallyWaitsToMinimizeStalling = false
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        applyBackdropColor()
        previewLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(previewLayer)
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        if !isLent {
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
        hudBox.appearance = NSAppearance(named: .darkAqua)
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
        NSLayoutConstraint.activate([
            hudBg.topAnchor.constraint(equalTo: hudBox.topAnchor), hudBg.bottomAnchor.constraint(equalTo: hudBox.bottomAnchor),
            hudBg.leadingAnchor.constraint(equalTo: hudBox.leadingAnchor), hudBg.trailingAnchor.constraint(equalTo: hudBox.trailingAnchor),
            hud.topAnchor.constraint(equalTo: hudBox.topAnchor, constant: 10), hud.bottomAnchor.constraint(equalTo: hudBox.bottomAnchor, constant: -10),
            hud.leadingAnchor.constraint(equalTo: hudBox.leadingAnchor, constant: 16), hud.trailingAnchor.constraint(equalTo: hudBox.trailingAnchor, constant: -16),
        ])

        // the bottom dock: a live blur of what lies under it, darkened by a black veil
        controls.wantsLayer = true
        dockSurface.wantsLayer = true
        dockSurface.translatesAutoresizingMaskIntoConstraints = false
        controls.addSubview(dockSurface)
        addLiveBlurBackground(to: dockSurface)

        playButton.isBordered = false
        // an icon from the start (sync() switches play/pause later): never NSButton's "Button"
        playButton.title = ""
        playButton.imagePosition = .imageOnly
        playButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)
        playButton.setAccessibilityLabel(L("viewer.play"))
        playButton.contentTintColor = .white
        playButton.target = self
        playButton.action = #selector(togglePlay)
        playButton.widthAnchor.constraint(equalToConstant: 28).isActive = true

        scrubBar.onScrub = { [weak self] frac, ended in
            guard let self else { return }
            let active = !ended
            self.scrubbing = active
            let t = frac * self.duration
            self.player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            let label = "\(Self.fmt(t)) / \(Self.fmt(self.duration))"
            self.time.stringValue = label
            self.scrubTimeLabel.stringValue = label
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                self.scrubTimeLabel.animator().alphaValue = active ? 1 : 0
                self.dockRow.animator().alphaValue = active ? 0.25 : 1
            }
            if ended { self.scheduleHide() } else { self.hideTimer?.invalidate() }
        }
        scrubBar.translatesAutoresizingMaskIntoConstraints = false

        time.textColor = NSColor.white.withAlphaComponent(0.75)
        time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        for (b, sym, label, id, sel) in [(favoriteButton, "star", L("common.favorite"), "playerFavorite", #selector(favoriteTapped)),
                                         (shareButton, "square.and.arrow.up", L("viewer.share"), "playerShare", #selector(shareTapped))] {
            b.isBordered = false
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: label)
            b.symbolConfiguration = .init(pointSize: 14, weight: .semibold)
            b.contentTintColor = .white
            b.toolTip = label
            b.setAccessibilityIdentifier(id)
            b.target = self; b.action = sel
            b.widthAnchor.constraint(equalToConstant: 28).isActive = true
        }
        updateFavoriteButton()
        // the speed: a Mac without a touch screen has no finger to hold for 2.5×
        speedButton.isBordered = false
        speedButton.toolTip = L("player.speed")
        speedButton.setAccessibilityIdentifier("playerSpeed")
        speedButton.target = self
        speedButton.action = #selector(speedTapped)
        updateSpeedTitle()
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for v in [playButton, time, spacer, speedButton, favoriteButton, shareButton] { dockRow.addArrangedSubview(v) }
        // back, at the top left (whatever else is shown), as a system glass button
        Self.styleBack(backButton, target: self, action: #selector(closeTapped), id: "playerClose")
        controls.addSubview(backButton)
        dockRow.spacing = 12
        dockRow.alignment = .centerY
        dockRow.translatesAutoresizingMaskIntoConstraints = false
        dockSurface.addSubview(dockRow)
        controls.addSubview(scrubBar)
        [hudBox, scrubTimeLabel, controls].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        controlsLeading = controls.leadingAnchor.constraint(equalTo: leadingAnchor)
        controlsTrailing = controls.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            { backHeight = backButton.topAnchor.constraint(equalTo: topAnchor, constant: 12); return backHeight }(),
            backButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            controls.topAnchor.constraint(lessThanOrEqualTo: backButton.topAnchor),
            hudBox.centerXAnchor.constraint(equalTo: centerXAnchor), hudBox.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 16),
            scrubTimeLabel.centerXAnchor.constraint(equalTo: centerXAnchor), scrubTimeLabel.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -24),
            controlsLeading, controlsTrailing,
            controls.bottomAnchor.constraint(equalTo: bottomAnchor), controls.topAnchor.constraint(equalTo: topAnchor),
            dockSurface.leadingAnchor.constraint(equalTo: controls.leadingAnchor), dockSurface.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            dockSurface.bottomAnchor.constraint(equalTo: controls.bottomAnchor), dockSurface.heightAnchor.constraint(equalToConstant: Self.barHeight),
            scrubBar.leadingAnchor.constraint(equalTo: controls.leadingAnchor), scrubBar.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            scrubBar.centerYAnchor.constraint(equalTo: dockSurface.topAnchor), scrubBar.heightAnchor.constraint(equalToConstant: 24),
            dockRow.leadingAnchor.constraint(equalTo: dockSurface.leadingAnchor, constant: 18), dockRow.trailingAnchor.constraint(equalTo: dockSurface.trailingAnchor, constant: -18),
            dockRow.centerYAnchor.constraint(equalTo: dockSurface.centerYAnchor),
        ])

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] _ in self?.sync() }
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
        if !pending { player.playImmediately(atRate: 1) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        scheduleHide()
    }

    // MARK: Close

    @objc private func closeTapped() { onClose?() }
    @objc private func favoriteTapped() { onToggleFavorite?() }
    private func updateFavoriteButton() {
        let label = isFavorited ? L("common.unfavorite") : L("common.favorite")
        favoriteButton.image = NSImage(systemSymbolName: isFavorited ? "star.fill" : "star", accessibilityDescription: label)
        favoriteButton.contentTintColor = isFavorited ? Self.starGold : .white
        favoriteButton.toolTip = label
    }

    private let speedButton = NSButton(title: "1×", target: nil, action: nil)
    /// The chosen speed (a hold boosts from it to 2.5× and comes back to it).
    private var speed: Float = 1
    private static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3]
    private static func speedText(_ r: Float) -> String { (r == r.rounded() ? String(Int(r)) : String(r)) + "×" }
    private func updateSpeedTitle() {
        speedButton.attributedTitle = NSAttributedString(string: Self.speedText(speed), attributes: [.foregroundColor: NSColor.white, .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)])
    }
    @objc private func speedTapped() {
        let menu = NSMenu()
        for r in Self.speeds {
            let item = NSMenuItem(title: Self.speedText(r), action: #selector(speedChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = r
            item.state = r == speed ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: speedButton.bounds.height + 4), in: speedButton)
    }
    @objc private func speedChosen(_ item: NSMenuItem) {
        guard let r = item.representedObject as? Float else { return }
        speed = r
        updateSpeedTitle()
        if player.rate != 0 { player.rate = r }
        scheduleHide()
    }

    required init?(coder: NSCoder) { fatalError() }

    func teardown() {
        // gone from the screen: no timer of this view hides the pointer afterwards
        hideTimer?.invalidate()
        if !handedBack { player.pause() }
        if let t = timeObserver { player.removeTimeObserver(t); timeObserver = nil }
        if let e = endObserver { NotificationCenter.default.removeObserver(e); endObserver = nil }
    }

    /// Gives the feed card its player back (playing on): this view lets go of it.
    func handBack() -> AVPlayer {
        handedBack = true
        teardown()
        readiness = nil
        playerLayer.player = nil
        return player
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBackdropColor()
    }

    private func applyBackdropColor() {
        layer?.backgroundColor = embedded ? NSColor.clear.cgColor : NSColor.black.cgColor
    }

    override func layout() {
        placeBack()
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        previewLayer.frame = bounds
        CATransaction.commit()
    }

    /// The viewers' way back (photo and video): a chevron on a Liquid Glass button.
    static func styleBack(_ b: NSButton, target: AnyObject, action: Selector, id: String) {
        b.bezelStyle = .glass
        b.controlSize = .large
        b.image = NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: L("viewer.close.mac"))
        b.imagePosition = .imageOnly
        b.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        b.toolTip = L("viewer.close.mac")
        b.setAccessibilityIdentifier(id)
        b.target = target
        b.action = action
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 40).isActive = true
        b.heightAnchor.constraint(equalToConstant: 40).isActive = true
    }

    private func sync() {
        onMediaGeometryChanged?()
        let t = player.currentTime().seconds
        if !scrubbing, duration > 0 { scrubBar.progress = t / duration }
        time.stringValue = "\(Self.fmt(t)) / \(Self.fmt(duration))"
        playButton.image = NSImage(systemSymbolName: player.timeControlStatus == .paused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
    }

    static func fmt(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let i = Int(s); return i >= 3600 ? String(format: "%d:%02d:%02d", i / 3600, i / 60 % 60, i % 60) : String(format: "%d:%02d", i / 60, i % 60)
    }

    private func flash(_ text: String, sticky: Bool = false) {
        hud.stringValue = text
        NSAnimationContext.runAnimationGroup { $0.duration = 0.1; $0.timingFunction = .springy; hudBox.animator().alphaValue = 1 }
        if !sticky { DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in if self?.hud.stringValue == text { self?.hideHUD() } } }
    }
    private func hideHUD() { NSAnimationContext.runAnimationGroup { $0.duration = 0.2; $0.timingFunction = .springy; hudBox.animator().alphaValue = 0 } }

    func prepareChromeFadeIn() { controls.alphaValue = 0 }
    func fadeInChrome() {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.22; controls.animator().alphaValue = 1 }
    }

    private func scheduleHide() {
        hideTimer?.invalidate()
        controls.animator().alphaValue = 1
        onControlsVisible?(true)
        NSCursor.unhide()
    }

    @objc func togglePlay() {
        guard !isPending else { return }      // nothing to play until the original is here
        if player.timeControlStatus == .paused { player.playImmediately(atRate: speed); flash("▶︎") } else { player.pause(); flash("❚❚") }
        sync(); scheduleHide()
    }

    func seek(by seconds: Double) {
        let t = min(max(player.currentTime().seconds + seconds, 0), duration)
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        flash("\(Self.fmt(t)) / \(Self.fmt(duration))")
    }

    // MARK: Mouse

    override func mouseMoved(with event: NSEvent) { scheduleHide() }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { togglePlay() }
    }

    // MARK: Keyboard

    /// Space, ↑ ↓ (volume) and F, for the viewer that shows this player as a page.
    func handleViewerKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 49: togglePlay()
        case 126: player.volume = min(player.volume + 0.1, 1); flash("🔊 \(Int(player.volume * 100))%")
        case 125: player.volume = max(player.volume - 0.1, 0); flash("🔊 \(Int(player.volume * 100))%")
        case 3: window?.toggleFullScreen(nil)
        default: return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: togglePlay()                 // space
        case 126: player.volume = min(player.volume + 0.1, 1); flash("🔊 \(Int(player.volume * 100))%")
        case 125: player.volume = max(player.volume - 0.1, 0); flash("🔊 \(Int(player.volume * 100))%")
        case 53: onClose?()                   // esc
        case 3: window?.toggleFullScreen(nil) // f
        default: super.keyDown(with: event)
        }
    }
}

/// Media viewer for a post inside the main window: ← → (or the arrow buttons, or a sideways
/// two-finger swipe) go through every photo and video of the list it was opened from; double-click
/// or pinch zooms; Esc or ✕ closes; the share button and ⌘C hand the current file to other apps.
///
/// The pages lie side by side in a strip (the current one and both neighbours, loaded ahead): a
/// swipe moves the strip with the fingers, so the next photo comes in beside this one, and on
/// release the strip settles on the nearest page, carried on by the swipe's speed. The motion is
/// driven frame by frame (a display link), so a new swipe can catch a page mid-way. Over the
/// bottom, the post's author and text (`PostCaptionView`); a click on a photo hides or shows it
/// with the buttons.
final class MacPhotoView: NSView, MacViewerChrome {
    var onClose: (() -> Void)?
    private var items: [FeedItem]
    private var videoPositions: [Int: CMTime] = [:]
    private let videoPosition: ((FeedItem) -> CMTime)?
    private let saveVideoPosition: ((FeedItem, CMTime) -> Void)?
    private(set) var index: Int
    private let strip = NSView()
    private var pages: [Int: MacViewerPage] = [:]
    /// How far the strip is moved from the current page (pt; negative = towards the next).
    private var offset: CGFloat = 0
    private static let gap: CGFloat = 40
    /// Landscape photo controls: Favorite and Share housed together in one Liquid Glass capsule.
    private let photoPill = NSView()
    private let favorite = NSButton()
    private let share = NSButton()
    /// Portrait photo controls: solid black bottom dock (matching Twitter).
    private let photoDock = NSView()
    private let dockFavorite = NSButton()
    private let dockShare = NSButton()
    private let prev = ViewerRoundButton(diameter: 40)
    private let next = ViewerRoundButton(diameter: 40)
    /// Back, at the top left (a video page has its own).
    private let back = NSButton()
    /// Where the media is among its post's: dots, below the media (over the caption's text when
    /// the caption is over the media).
    private let dots = NSHostingView(rootView: MacPostDots(count: 0, current: 0, onSelect: { _ in }))
    private var dotsBottom: NSLayoutConstraint!
    /// Opened from 浏览: the post beside the media (the grids keep the caption over it).
    var showsPostPanel = false { didSet { updateChrome() } }
    private let offloadBanner = NSVisualEffectView()
    private let offloadIcon = NSImageView()
    private let offloadLabel = NSTextField(labelWithString: "")
    private let offloadProgress = NSProgressIndicator()
    private let offloadRetry = NSButton(title: L("offload.retry"), target: nil, action: nil)
    private var offloadRetryAction: (() -> Void)?
    private let caption = CaptionHostView(rootView: PostCaptionView(item: nil))
    private var captionBottom: NSLayoutConstraint!
    /// The post beside the media (as X on the web): author, text, date, then its tags. Wide
    /// windows only; a narrow one keeps the caption over the media.
    private let panel = NSHostingView(rootView: MacPostPanel(item: nil))
    /// It stands on the app's own colour, there from the first frame (the SwiftUI panel draws a
    /// moment later: the black of the viewer showed through until then).
    private let panelSurface = MacOpaqueView(color: .windowBackgroundColor)
    private var mediaEdge: NSLayoutConstraint!
    private static let panelSide: CGFloat = 340
    /// What the panel takes of the viewer's width.
    private var panelRoom: CGFloat = 0
    /// What the window's sidebar takes: it stays while a media of a grid is open, and one that is near
    /// goes on under it. (From 浏览 the viewer covers it: nothing.)
    private var sideRoom: CGFloat = 0
    private var backHeight: NSLayoutConstraint!
    /// The way back: beside the sidebar it is level with the window's buttons, where a page's bar has
    /// it; without one those buttons are there, and it stands below the title bar.
    private var backTop: CGFloat { let bar = safeAreaInsets.top; return sideRoom > 0 && bar >= 40 ? ((bar - 40) / 2).rounded() : bar + 12 }
    private var clear: NSEdgeInsets { NSEdgeInsets(top: 0, left: sideRoom, bottom: 0, right: 0) }
    /// The pages' width: all but the post's panel.
    private var pageWidth: CGFloat { max(0, bounds.width - panelRoom) }
    /// Behind it all: black where the media is, the window's own colour under the sidebar (its glass
    /// would be grey over black).
    private let backdrop = NSView()
    private let ground = MacOpaqueView(color: .windowBackgroundColor), dark = MacOpaqueView(color: .black)
    /// The black part, in the viewer (the panel's place too while a picture is pulled: the panel is away then).
    var darkRect: NSRect { NSRect(x: sideRoom, y: 0, width: max(0, bounds.width - sideRoom - (hero == nil ? panelRoom : 0)), height: bounds.height) }
    /// Where the media and its controls are: the viewer less the post's panel.
    private let mediaGuide = NSLayoutGuide()
    private var appearanceObservation: NSKeyValueObservation?
    private var videoControlsVisible = true
    private var isPortraitLayout: Bool { pageWidth > 0 && bounds.height >= pageWidth }
    private var lastPortraitLayout: Bool?

    /// The feed card's player of the opened video (one player for both), and where it goes back.
    private var lentPlayer: AVPlayer?
    private let lentIndex: Int
    private let giveBack: ((AVPlayer) -> Void)?

    init(items: [FeedItem], index: Int, player: AVPlayer? = nil, giveBack: ((AVPlayer) -> Void)? = nil,
         videoPosition: ((FeedItem) -> CMTime)? = nil, saveVideoPosition: ((FeedItem, CMTime) -> Void)? = nil) {
        lentPlayer = player
        lentIndex = index
        self.giveBack = giveBack
        self.videoPosition = videoPosition
        self.saveVideoPosition = saveVideoPosition
        self.items = items
        self.index = max(0, min(index, items.count - 1))
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        applyAppearance()
        setAccessibilityIdentifier("photoViewer")
        strip.wantsLayer = true
        strip.layer?.masksToBounds = true
        backdrop.wantsLayer = true
        for v in [ground, dark] { backdrop.addSubview(v) }
        addSubview(backdrop)
        addSubview(strip)
        func style(_ b: NSButton, _ sym: String, _ label: String, _ id: String, _ sel: Selector, size: CGFloat = 14) {
            b.isBordered = false
            b.imagePosition = .imageOnly
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: label)
            b.symbolConfiguration = .init(pointSize: size, weight: .semibold)
            b.toolTip = label
            b.target = self
            b.action = sel
            b.setAccessibilityIdentifier(id)
        }
        MacPlayerView.styleBack(back, target: self, action: #selector(closeTapped), id: "photoClose")
        style(favorite, "star", L("common.favorite"), "photoFavorite", #selector(toggleFavorite))
        style(share, "square.and.arrow.up", L("viewer.share.mac"), "photoShare", #selector(shareTapped))
        style(dockFavorite, "star", L("common.favorite"), "photoDockFavorite", #selector(toggleFavorite))
        style(dockShare, "square.and.arrow.up", L("viewer.share.mac"), "photoDockShare", #selector(shareTapped))
        style(prev, "chevron.left", L("viewer.previous.mac"), "photoPrev", #selector(goPrev), size: 16)
        style(next, "chevron.right", L("viewer.next.mac"), "photoNext", #selector(goNext), size: 16)

        // Landscape Liquid Glass pill holding Favorite + Share + Close
        photoPill.wantsLayer = true
        let pillBg = NSGlassEffectView()
        pillBg.cornerRadius = 20
        pillBg.translatesAutoresizingMaskIntoConstraints = false
        photoPill.addSubview(pillBg)
        let pillRow = NSStackView(views: [favorite, share])
        pillRow.spacing = 6
        pillRow.alignment = .centerY
        pillRow.translatesAutoresizingMaskIntoConstraints = false
        photoPill.addSubview(pillRow)
        for b in [favorite, share] {
            b.widthAnchor.constraint(equalToConstant: 32).isActive = true
            b.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        NSLayoutConstraint.activate([
            pillBg.topAnchor.constraint(equalTo: photoPill.topAnchor), pillBg.bottomAnchor.constraint(equalTo: photoPill.bottomAnchor),
            pillBg.leadingAnchor.constraint(equalTo: photoPill.leadingAnchor), pillBg.trailingAnchor.constraint(equalTo: photoPill.trailingAnchor),
            pillRow.leadingAnchor.constraint(equalTo: photoPill.leadingAnchor, constant: 8),
            pillRow.trailingAnchor.constraint(equalTo: photoPill.trailingAnchor, constant: -8),
            pillRow.topAnchor.constraint(equalTo: photoPill.topAnchor, constant: 4),
            pillRow.bottomAnchor.constraint(equalTo: photoPill.bottomAnchor, constant: -4),
        ])

        // the portrait dock (counter, Favorite, Share): the video's bar, a dark veil over a live blur
        photoDock.wantsLayer = true
        addLiveBlurBackground(to: photoDock)
        for b in [dockFavorite, dockShare] {
            b.contentTintColor = .white
            b.widthAnchor.constraint(equalToConstant: 32).isActive = true
            b.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        let dockSpacer = NSView()
        dockSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let dockRow = NSStackView(views: [dockSpacer, dockFavorite, dockShare])
        dockRow.spacing = 12
        dockRow.alignment = .centerY
        dockRow.translatesAutoresizingMaskIntoConstraints = false
        photoDock.addSubview(dockRow)
        NSLayoutConstraint.activate([
            dockRow.leadingAnchor.constraint(equalTo: photoDock.leadingAnchor, constant: 18),
            dockRow.trailingAnchor.constraint(equalTo: photoDock.trailingAnchor, constant: -18),
            dockRow.centerYAnchor.constraint(equalTo: photoDock.centerYAnchor),
        ])

        dots.sizingOptions = [.intrinsicContentSize]
        dots.setAccessibilityIdentifier("photoCounter")

        offloadBanner.material = .hudWindow
        offloadBanner.blendingMode = .withinWindow
        offloadBanner.state = .active
        offloadBanner.wantsLayer = true
        offloadBanner.layer?.cornerRadius = 16
        offloadBanner.layer?.masksToBounds = true
        offloadBanner.isHidden = true
        offloadIcon.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: nil)
        offloadIcon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        offloadIcon.contentTintColor = .white
        offloadLabel.font = .systemFont(ofSize: 13, weight: .medium)
        offloadLabel.textColor = .white
        offloadLabel.maximumNumberOfLines = 2
        // in a narrow window the words wrap (two lines) rather than push the banner wider
        offloadLabel.cell?.wraps = true
        offloadLabel.lineBreakMode = .byWordWrapping
        offloadLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        offloadProgress.style = .bar
        offloadProgress.isIndeterminate = false
        offloadProgress.minValue = 0
        offloadProgress.maxValue = 1
        offloadProgress.isHidden = true
        offloadProgress.translatesAutoresizingMaskIntoConstraints = false
        offloadRetry.bezelStyle = .rounded
        offloadRetry.controlSize = .small
        offloadRetry.target = self
        offloadRetry.action = #selector(offloadRetryTapped)
        offloadRetry.isHidden = true
        let offloadRow = NSStackView(views: [offloadIcon, offloadLabel, offloadProgress, offloadRetry])
        offloadRow.orientation = .horizontal
        offloadRow.alignment = .centerY
        offloadRow.spacing = 8
        offloadRow.translatesAutoresizingMaskIntoConstraints = false
        offloadBanner.addSubview(offloadRow)

        caption.setAccessibilityIdentifier("postCaptionHost")
        // Sized by its constraints only (it fills the viewer). With the default options the
        // SwiftUI content's size becomes required constraints: a loose media shows no caption,
        // its content is then 0 wide at most, and AppKit shrank the whole window to 0 to obey.
        caption.sizingOptions = []
        panel.sizingOptions = []
        panel.setAccessibilityIdentifier("postPanel")
        panel.translatesAutoresizingMaskIntoConstraints = false
        panelSurface.addSubview(panel)
        panelSurface.isHidden = true
        [caption, photoPill, photoDock, prev, next, back, dots, offloadBanner, panelSurface].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        addLayoutGuide(mediaGuide)
        captionBottom = caption.bottomAnchor.constraint(equalTo: bottomAnchor)
        mediaEdge = mediaGuide.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            panelSurface.topAnchor.constraint(equalTo: topAnchor), panelSurface.bottomAnchor.constraint(equalTo: bottomAnchor),
            panelSurface.trailingAnchor.constraint(equalTo: trailingAnchor), panelSurface.widthAnchor.constraint(equalToConstant: Self.panelSide),
            panel.topAnchor.constraint(equalTo: panelSurface.topAnchor), panel.bottomAnchor.constraint(equalTo: panelSurface.bottomAnchor),
            panel.leadingAnchor.constraint(equalTo: panelSurface.leadingAnchor), panel.trailingAnchor.constraint(equalTo: panelSurface.trailingAnchor),
            mediaGuide.topAnchor.constraint(equalTo: topAnchor), mediaGuide.bottomAnchor.constraint(equalTo: bottomAnchor),
            mediaGuide.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor), mediaEdge,
            caption.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor), caption.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor), captionBottom,
            caption.topAnchor.constraint(equalTo: topAnchor),
            photoPill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20), photoPill.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor, constant: -20),
            photoDock.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor), photoDock.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor),
            photoDock.bottomAnchor.constraint(equalTo: bottomAnchor), photoDock.heightAnchor.constraint(equalToConstant: MacPlayerView.barHeight),
            // (see `backTop`)
            { backHeight = back.topAnchor.constraint(equalTo: topAnchor, constant: 12); return backHeight }(), back.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor, constant: 20),
            dots.centerXAnchor.constraint(equalTo: mediaGuide.centerXAnchor),
            { dotsBottom = dots.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -30); return dotsBottom }(),
            // centred, but clear of the page counter and of the right edge when the window is narrow
            { let c = offloadBanner.centerXAnchor.constraint(equalTo: mediaGuide.centerXAnchor); c.priority = .defaultHigh; return c }(),
            offloadBanner.leadingAnchor.constraint(greaterThanOrEqualTo: back.trailingAnchor, constant: 12),
            offloadBanner.trailingAnchor.constraint(lessThanOrEqualTo: mediaGuide.trailingAnchor, constant: -20),
            offloadBanner.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 14),
            offloadRow.topAnchor.constraint(equalTo: offloadBanner.topAnchor, constant: 8),
            offloadRow.bottomAnchor.constraint(equalTo: offloadBanner.bottomAnchor, constant: -8),
            offloadRow.leadingAnchor.constraint(equalTo: offloadBanner.leadingAnchor, constant: 14),
            offloadRow.trailingAnchor.constraint(equalTo: offloadBanner.trailingAnchor, constant: -14),
            offloadProgress.widthAnchor.constraint(equalToConstant: 96),
            prev.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor, constant: 20), prev.centerYAnchor.constraint(equalTo: centerYAnchor),
            next.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor, constant: -20), next.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        // the panel is the app's (light or dark as the app is), not the viewer's black
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.initial]) { [weak self] app, _ in
            DispatchQueue.main.async { self?.panelSurface.appearance = app.effectiveAppearance; self?.ground.appearance = app.effectiveAppearance }
        }
        appearance = NSAppearance(named: .darkAqua)
        applyAppearance()
        preparePages()
        activatePage()
        updateChrome()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        paint()
        share.contentTintColor = .white
        updateFavoriteButtons()
    }

    private func updateFavoriteButtons() {
        let fav = current.isFavorite
        let label = fav ? L("common.unfavorite") : L("common.favorite")
        let img = NSImage(systemSymbolName: fav ? "star.fill" : "star", accessibilityDescription: label)
        let tint: NSColor = fav ? MacPlayerView.starGold : .white
        for b in [favorite, dockFavorite] {
            b.image = img
            b.contentTintColor = tint
            b.toolTip = label
        }
        page?.player?.isFavorited = fav
    }

    private var chromeViews: [NSView] { [caption, photoPill, photoDock, prev, next, back, dots, offloadBanner] }
    func prepareChromeFadeIn() {
        chromeViews.forEach { $0.alphaValue = 0 }
        page?.player?.prepareChromeFadeIn()
    }
    func fadeInChrome() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            chromeViews.forEach { $0.animator().alphaValue = 1 }
        }
        page?.player?.fadeInChrome()
    }

    @objc private func offloadRetryTapped() {
        offloadRetryAction?()
    }

    private func updateOffloadBanner(for pageIndex: Int, state: MacOffloadBannerState?) {
        guard pageIndex == index else { return }
        guard let state, let text = state.text, !text.isEmpty else {
            offloadRetryAction = nil
            offloadBanner.isHidden = true
            return
        }
        offloadLabel.stringValue = text
        if let p = state.progress {
            offloadProgress.doubleValue = max(0.05, p)
            offloadProgress.isHidden = false
        } else {
            offloadProgress.isHidden = true
        }
        offloadRetryAction = state.retry
        offloadRetry.isHidden = state.retry == nil
        offloadBanner.isHidden = false
    }

    var current: FeedItem { items[index] }
    private var page: MacViewerPage? { pages[index] }
    private var stride: CGFloat { pageWidth + Self.gap }
    /// The media's part of the viewer (the sidebar and the post's panel take the rest).
    private var mediaWidth: CGFloat { max(0, pageWidth - sideRoom) }

    var mediaFrame: CGRect {
        guard let page else { return bounds }
        let item = current
        let size = item.width > 0 && item.height > 0 ? CGSize(width: item.width, height: item.height) : bounds.size
        return page.mediaFrame(in: self, size: size)
    }

    var currentPhotoImage: NSImage? {
        guard page?.player == nil else { return nil }
        return page?.currentImage
    }

    func showTransitionPoster(_ image: NSImage) {
        page?.showTransitionPoster(image)
    }

    func transitionVideoLayer(opening: Bool) -> AVPlayerLayer? {
        page?.player?.transitionVideoLayer(opening: opening)
    }

    /// `turnedTo`: reached by moving between pages. Only the media the viewer opened on goes on
    /// from where its card was; one turned to starts from its beginning (seeking a new player
    /// would show its first frame before jumping to the remembered place).
    private func activatePage(turnedTo: Bool = false) {
        let time = turnedTo ? .zero : (videoPositions[index] ?? videoPosition?(current) ?? .zero)
        if turnedTo, index == lentIndex { lentPlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) }
        videoControlsVisible = true
        page?.activate(videoStart: time, isFavorited: current.isFavorite,
                       onClose: { [weak self] in self?.onClose?() },
                       onToggleFavorite: { [weak self] in self?.toggleFavorite() },
                       onControlsVisible: { [weak self] on in
            guard let self else { return }
            self.videoControlsVisible = on
            self.updateChrome()
        },
                       player: index == lentIndex ? lentPlayer : nil)
    }

    private func rememberCurrentVideo() {
        guard let player = page?.player else { return }
        let time = player.playbackPosition
        videoPositions[index] = time
        if !player.isLent { saveVideoPosition?(current, time) }
    }

    // MARK: Pages

    /// The current page and its neighbours exist (made ahead, so a swipe shows them loaded);
    /// pages further away go.
    private func preparePages() {
        let want = Set((index - 1)...(index + 1)).filter { items.indices.contains($0) }
        for (i, p) in pages where !want.contains(i) { p.teardown(); p.removeFromSuperview(); pages[i] = nil }
        for i in want.sorted() where pages[i] == nil {
            let p = MacViewerPage(item: items[i])
            p.onSwipe = { [weak self] e in self?.swipe(e) ?? false }
            p.onOffloadStatus = { [weak self] st in self?.updateOffloadBanner(for: i, state: st) }
            strip.addSubview(p)
            pages[i] = p
        }
        layoutPages()
    }

    private func layoutPages() {
        let b = NSRect(x: 0, y: 0, width: pageWidth, height: bounds.height)
        if strip.frame != b { strip.frame = b }
        backdrop.frame = bounds
        ground.frame = bounds
        dark.frame = darkRect
        for (i, p) in pages {
            let f = NSRect(x: CGFloat(i - index) * stride + offset, y: 0, width: b.width, height: b.height)
            p.clear = clear
            p.backTop = backTop
            if p.frame != f { p.frame = f }
            // a video's controls stay put while its video slides
            p.player?.pinControls(dx: -f.minX, shown: abs(f.minX) < b.width / 2)
        }
        // the caption belongs to the post: while the strip moves towards another post's media
        // it fades with the fingers (and the new one fades in once that page settles)
        let towards = index + (offset < 0 ? 1 : -1)
        let leaving = offset != 0 && items.indices.contains(towards) && items[towards].postId != current.postId
        caption.alphaValue = hero != nil ? 0 : leaving ? max(0, 1 - abs(offset) / max(1, stride * 0.4)) : 1
    }

    override func layout() {
        updatePanel()
        super.layout()
        layoutPages()
        captionMaxHeight = bounds.height * 0.5
        let portrait = isPortraitLayout
        if lastPortraitLayout != portrait {
            lastPortraitLayout = portrait
            updateChrome()
        }
    }

    /// The strip settled one page further (or back): that page is the current one now.
    private func commit(_ delta: Int) {
        guard delta != 0, items.indices.contains(index + delta) else { offset = 0; layoutPages(); return }
        rememberCurrentVideo()
        page?.deactivate()
        index += delta
        updateOffloadBanner(for: index, state: nil)
        offset += CGFloat(delta) * stride
        preparePages()
        activatePage(turnedTo: true)
        updateChrome()
        window?.makeFirstResponder(self)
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
    deinit {
        if let prev = heldMediaId { Core.mediaHold(prev, held: false) }
    }

    /// Counter, arrows, buttons and caption for the current page.
    private func updateChrome() {
        let it = current
        holdMedia(it.mediaId)
        // a video still being fetched (or that could not be) has no player and its controls yet:
        // the photo's buttons (close, share, favorite) until it plays
        let isVideo = it.kind == .video && page?.player != nil
        let hidden = isVideo && !videoControlsVisible
        let portrait = isPortraitLayout
        let multi = items.count > 1
        prev.isHidden = !multi || index == 0 || hidden
        next.isHidden = !multi || index == items.count - 1 || hidden
        // the position within the current post
        let post = it.postId
        var lo = index, hi = index
        while lo > 0, items[lo - 1].postId == post, !post.isEmpty { lo -= 1 }
        while hi < items.count - 1, items[hi + 1].postId == post, !post.isEmpty { hi += 1 }
        postRange = multi && hi > lo ? lo...hi : nil
        // Landscape photo: Liquid Glass pill with Favorite & Share; Portrait photo: solid black dock
        photoPill.isHidden = isVideo || portrait
        photoDock.isHidden = isVideo || !portrait
        back.isHidden = isVideo
        // the dots: below the media beside the post's panel; over the caption's text otherwise
        let dotsView = stripDots()
        dots.isHidden = hidden || dotsView == nil || !panelShown
        if let dotsView { dots.rootView = dotsView }
        dotsBottom.constant = isVideo || portrait ? -(MacPlayerView.barHeight + 18) : -32
        // Caption always sits in the media region right above the bottom dock (video or portrait photo)
        captionBottom.constant = isVideo || portrait ? -MacPlayerView.barHeight : 0
        updateFavoriteButtons()
        updatePanel()
        setCaption()
    }

    /// The post's panel: opened from 浏览, in a window wide enough for it beside the media (a
    /// post with no text shows it too, with only its tags, or nothing).
    private var panelShown: Bool { showsPostPanel && bounds.width - sideRoom >= 760 }

    /// The media of the current post around it, when there are more than one.
    private var postRange: ClosedRange<Int>?
    private func stripDots() -> MacPostDots? {
        guard let r = postRange else { return nil }
        let lo = r.lowerBound
        return MacPostDots(count: r.count, current: index - lo, onSelect: { [weak self] j in self?.jump(to: lo + j) })
    }

    /// To another media of the post at once (the dots): no sliding.
    private func jump(to i: Int) {
        finishMotion()
        guard items.indices.contains(i), i != index else { return }
        rememberCurrentVideo()
        page?.deactivate()
        index = i
        offset = 0
        updateOffloadBanner(for: index, state: nil)
        preparePages()
        activatePage(turnedTo: true)
        updateChrome()
        window?.makeFirstResponder(self)
    }

    private func updatePanel() {
        let side = safeAreaInsets.left, moved = side != sideRoom
        sideRoom = side
        if backHeight.constant != backTop { backHeight.constant = backTop; layoutPages() }
        let shown = panelShown
        let w: CGFloat = shown ? Self.panelSide : 0
        panelSurface.isHidden = !shown
        if shown { panel.rootView = MacPostPanel(item: current) }
        guard panelRoom != w || moved else { return }
        panelRoom = w
        mediaEdge.constant = -w
        needsLayout = true
        layoutPages()
        setCaption()
    }

    private var captionMaxHeight: CGFloat = 320 { didSet { if abs(captionMaxHeight - oldValue) > 1 { setCaption() } } }
    private var captionStartsExpanded = false
    #if DEBUG
    func debugExpandCaption() { captionStartsExpanded = true; setCaption(); captionStartsExpanded = false }
    #endif
    private func setCaption() {
        let it = current
        let isVideo = it.kind == .video
        let hidden = isVideo && !videoControlsVisible
        let trailing: CGFloat = (isVideo || isPortraitLayout) ? 16 : 160
        // a photo's text lines up with the buttons' bubble at the bottom right (20 pt from the
        // bottom, as the bubble); where the scrim starts stays the same
        let lift: CGFloat = (isVideo || isPortraitLayout) ? 0 : 8
        // over the media, the dots sit above the caption's text (as on iOS)
        let header = panelShown ? nil : stripDots().map { AnyView($0) }
        caption.rootView = PostCaptionView(item: hidden ? nil : it, maxExpandedHeight: captionMaxHeight, trailingInset: trailing, textLift: lift,
                                           onHeight: { [weak self] h in self?.caption.contentHeight = h }, startsExpanded: captionStartsExpanded,
                                           header: header)
        // beside the media, the panel has the post: no caption over it then
        caption.isHidden = hidden || (!PostCaptionView.shows(it) && header == nil) || panelShown
    }

    // MARK: Moving between pages

    @objc func goPrev() { step(-1) }
    @objc func goNext() { step(1) }

    /// One page on, sliding (a step while the strip still moves finishes that move first).
    private func step(_ d: Int) {
        finishMotion()
        guard items.indices.contains(index + d) else { return bounce(d) }
        animate(to: -CGFloat(d) * stride, duration: 0.3) { [weak self] in self?.commit(d) }
        window?.makeFirstResponder(self)
    }

    /// At the first or last page: the strip gives a little and comes back.
    private func bounce(_ d: Int) {
        animate(to: -CGFloat(d) * 30, duration: 0.12) { [weak self] in self?.animate(to: 0, duration: 0.22) {} }
    }

    private var motion: (from: CGFloat, to: CGFloat, start: CFTimeInterval, duration: Double, done: () -> Void)?
    private var link: CADisplayLink?

    private func animate(to target: CGFloat, duration: Double, done: @escaping () -> Void) {
        motion = (offset, target, CACurrentMediaTime(), duration, done)
        if link == nil {
            let l = displayLink(target: self, selector: #selector(tick(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        }
    }

    @objc private func tick(_ l: CADisplayLink) {
        guard let m = motion else { stopLink(); return }
        let t = min(1, (CACurrentMediaTime() - m.start) / m.duration)
        let e = 1 - pow(1 - t, 3)        // ease out
        offset = m.from + (m.to - m.from) * CGFloat(e)
        layoutPages()
        if t >= 1 {
            motion = nil
            stopLink()
            m.done()
        }
    }

    private func stopLink() { link?.invalidate(); link = nil }

    /// Ends a move at once, where it was going.
    func finishMotion() {
        guard let m = motion else { return }
        motion = nil
        stopLink()
        offset = m.to
        layoutPages()
        m.done()
    }

    // MARK: Swipes

    private var swiping = false
    /// What the fingers moved before the gesture was known to be sideways.
    private var pending = CGSize.zero
    /// The last moments of the fingers' movement (time, sideways distance), for their speed.
    private var samples: [(t: TimeInterval, dx: CGFloat)] = []

    /// Two-finger scrolling over the viewer. An unzoomed photo or a video has nothing to scroll,
    /// so the viewer takes every such event: a sideways gesture moves the strip with the fingers,
    /// one downwards takes the picture along (`pull`), anything else (and the momentum after it) is swallowed rather than bouncing the page's
    /// scroll view — which would otherwise start an elastic scroll of its own under the swipe and
    /// never see it end. A zoomed photo keeps its own scrolling (to pan). A mouse wheel (no
    /// precise deltas) is left alone: its clicks are not a swipe. Returns whether it was used.
    private func swipe(_ e: NSEvent) -> Bool {
        guard e.hasPreciseScrollingDeltas, (page?.magnification ?? 1) <= 1.001 else { return false }
        // the trackpad's momentum after the fingers left: the strip already settles on its own
        if !e.momentumPhase.isEmpty { return true }
        if e.phase == .mayBegin || flight != nil { return true }
        if e.phase == .began {
            swiping = false
            pulling = false
            pending = .zero
            samples.removeAll()
        }
        // with the fingers: natural scrolling's deltas already follow them
        let dx = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX
        let dy = e.isDirectionInvertedFromDevice ? e.scrollingDeltaY : -e.scrollingDeltaY
        if pulling {
            pull(by: CGSize(width: dx, height: dy), at: e.timestamp)
            if e.phase == .ended || e.phase == .cancelled { letGo(cancelled: e.phase == .cancelled) }
            return true
        }
        if !swiping {
            pending.width += dx; pending.height += dy
            if e.phase == .ended || e.phase == .cancelled { return true }
            // decided on what the fingers did so far, not on the first (often tiny) event
            if onPulledShut != nil, motion == nil, offset == 0, pending.height > 6, pending.height > abs(pending.width) * 1.2 {
                beginPull()
                pull(by: pending, at: e.timestamp)
                return true
            }
            guard items.count > 1, abs(pending.width) > 4, abs(pending.width) > abs(pending.height) * 1.2 else { return true }
            // caught mid-way: the strip goes on from where it is (that move is given up)
            motion = nil
            stopLink()
            swiping = true
            move(by: pending.width, at: e.timestamp)
        } else if dx != 0 {
            move(by: dx, at: e.timestamp)
        }
        if e.phase == .ended || e.phase == .cancelled {
            swiping = false
            settle(velocity: e.phase == .cancelled ? 0 : fingerVelocity())
        }
        return true
    }

    private func move(by dx: CGFloat, at t: TimeInterval) {
        samples.append((t, dx))
        samples.removeAll { t - $0.t > 0.1 }
        // resistance past the first and last page
        let atEnd = (offset + dx > 0 && index == 0) || (offset + dx < 0 && index == items.count - 1)
        offset = max(-stride, min(stride, offset + (atEnd ? dx * 0.3 : dx)))
        layoutPages()
    }

    /// Points per second over the last tenth of a second (the release itself moves nothing).
    private func fingerVelocity() -> CGFloat {
        guard let first = samples.first, let last = samples.last else { return 0 }
        let span = max(1.0 / 60, last.t - first.t)
        return samples.reduce(0) { $0 + $1.dx } / CGFloat(span)
    }

    /// The fingers let go: a flick goes on to the next page in its direction, a slow release
    /// settles on the nearest one. The strip carries on at about the fingers' speed.
    private func settle(velocity v: CGFloat = 0) {
        var d: Int
        if abs(v) > 350, (v < 0) == (offset <= 0) || abs(offset) < stride * 0.1 {
            d = v < 0 ? 1 : -1
        } else {
            d = Int((-(offset + v * 0.1) / stride).rounded())
        }
        d = max(-1, min(1, d))
        if !items.indices.contains(index + d) { d = 0 }
        let target = -CGFloat(d) * stride
        let distance = abs(target - offset)
        // an ease-out starts at three times its average speed: match the fingers' speed
        let matched = abs(v) > 1 ? Double(3 * distance / abs(v)) : 0.3
        animate(to: target, duration: min(0.38, max(0.16, matched))) { [weak self] in self?.commit(d) }
    }

    // MARK: Pulling it shut
    //
    // Two fingers pulling down take the picture along, smaller by as much as it moved, while what is
    // behind the viewer comes through; letting go sends it back into its tile, as in Photos.

    /// Where the picture on screen belongs (nil: that is not in view, and it fades where it is).
    var home: ((FeedItem) -> MacGridTileTransitionInfo?)?
    /// The tile's own picture is away while this one is in the air.
    var hideAtHome: ((String?) -> Void)?
    /// Let go far enough down: it closes, from where the picture is now. (None: it cannot be pulled.)
    var onPulledShut: (() -> Void)?
    /// How much of what is behind is covered.
    private var cover: CGFloat = 1 { didSet { paint() } }
    private func paint() { backdrop.alphaValue = cover }
    private var hero: ViewerHero? { didSet { dark.frame = darkRect } }
    private var flight: (from: NSRect, to: NSRect, cover: (CGFloat, CGFloat), alpha: (CGFloat, CGFloat), radius: (CGFloat, CGFloat), start: CFTimeInterval, done: () -> Void)?
    private var flightLink: CADisplayLink?
    private var leaving = false
    private static let flightTime = 0.25
    override func hitTest(_ p: NSPoint) -> NSView? { leaving ? nil : super.hitTest(p) }

    private var pulling = false
    private var pulled = CGSize.zero
    private var pullSamples: [(t: TimeInterval, dy: CGFloat)] = []
    private var restRect = NSRect.zero

    private func beginPull() {
        pulling = true
        pulled = .zero
        pullSamples = []
        guard hero == nil else { return }
        restRect = mediaFrame
        let h = ViewerHero(frame: restRect)
        h.shape = restRect.size
        h.picture = page?.shownImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        h.film = page?.player?.transitionVideoLayer(opening: false)
        addSubview(h, positioned: .above, relativeTo: strip)
        hero = h
        _ = home?(current)
        hideAtHome?(current.mediaId)
        strip.isHidden = true
        dress(false)
    }
    private func pull(by d: CGSize, at t: TimeInterval) {
        pullSamples.append((t, d.height))
        pullSamples.removeAll { t - $0.t > 0.1 }
        pulled.width += d.width; pulled.height += d.height
        let down = max(0, pulled.height), k = max(0.35, 1 - down / max(1, bounds.height))
        let w = restRect.width * k, h = restRect.height * k
        hero?.frame = NSRect(x: restRect.midX + pulled.width - w / 2, y: restRect.midY - down - h / 2, width: w, height: h)
        cover = k
    }
    private func letGo(cancelled: Bool) {
        pulling = false
        let span = max(1.0 / 60, (pullSamples.last?.t ?? 0) - (pullSamples.first?.t ?? 0))
        let speed = pullSamples.reduce(0) { $0 + $1.dy } / CGFloat(span)
        if !cancelled, speed > -100, pulled.height > bounds.height * 0.08 || speed > 250 { onPulledShut?(); return }
        fly(to: restRect, cover: 1, alpha: 1, radius: 0) { [weak self] in
            guard let self else { return }
            hideAtHome?(nil)
            strip.isHidden = false
            hero?.removeFromSuperview()
            hero = nil
            dress(true)
        }
    }
    /// The buttons, the caption and the post beside the media.
    private func dress(_ on: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            for v in chromeViews + [panelSurface] { v.animator().alphaValue = on ? 1 : 0 }
        }
    }
    /// On from where the fingers left it, back to where it belongs.
    func depart(_ done: @escaping () -> Void) {
        leaving = true
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard let hero else { return done() }
        let info = still ? nil : home?(current)
        hero.corners = info?.corners ?? []
        let to = info.map { convert($0.frameInWindow, from: nil) } ?? hero.frame.insetBy(dx: hero.frame.width * 0.06, dy: hero.frame.height * 0.06)
        fly(to: to, cover: 0, alpha: info == nil ? 0 : 1, radius: info?.cornerRadius ?? 0, done)
    }
    private func fly(to r: NSRect, cover c: CGFloat, alpha: CGFloat, radius: CGFloat, _ done: @escaping () -> Void) {
        guard let hero else { return done() }
        let start = CACurrentMediaTime()
        flight = (hero.frame, r, (cover, c), (hero.alphaValue, alpha), (hero.radius, radius), start, done)
        if flightLink == nil {
            let l = displayLink(target: self, selector: #selector(flightTick))
            l.add(to: .main, forMode: .common)
            flightLink = l
        }
        // (a window nobody sees gets no display frames)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flightTime + 0.25) { [weak self] in if self?.flight?.start == start { self?.flightTick() } }
    }
    @objc private func flightTick() {
        guard let f = flight, let hero else { stopFlight(); return }
        let t = CGFloat(min(1, (CACurrentMediaTime() - f.start) / Self.flightTime))
        // slow at the end, and moving from the first frame, as the fingers were
        let e = t * t * (3 - 2 * t) + 1.2 * t * (1 - t) * (1 - t)
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * e }
        hero.radius = max(0, mix(f.radius.0, f.radius.1))
        hero.frame = NSRect(x: mix(f.from.minX, f.to.minX), y: mix(f.from.minY, f.to.minY), width: mix(f.from.width, f.to.width), height: mix(f.from.height, f.to.height))
        hero.alphaValue = mix(f.alpha.0, f.alpha.1)
        cover = min(1, max(0, mix(f.cover.0, f.cover.1)))
        guard t >= 1 else { return }
        stopFlight()
        f.done()
    }
    private func stopFlight() { flight = nil; flightLink?.invalidate(); flightLink = nil }

    /// Two-finger scrolling that reaches the viewer (a video page passes its own on).
    override func scrollWheel(with e: NSEvent) { if !swipe(e) { super.scrollWheel(with: e) } }

    #if DEBUG
    /// A sideways swipe as the trackpad sends it (phases, then the momentum after release), for the tour.
    func debugSwipe(dx: CGFloat, dy: CGFloat = 0, steps: Int = 8, end: Bool = true, momentum: Int = 0) -> [CGFloat] {
        var seen: [CGFloat] = []
        // delivered as AppKit would: to the view under the pointer (a page's scroll view, a player)
        let target: (NSEvent) -> Void = { [weak self] e in
            guard let self else { return }
            let hit = self.hitTest(NSPoint(x: self.bounds.midX, y: self.bounds.midY)) ?? self
            hit.scrollWheel(with: e)
        }
        func send(_ x: CGFloat, _ y: CGFloat, phase: Int64, momentumPhase: Int64) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0) else { return }
            cg.setIntegerValueField(CGEventField(rawValue: 88)!, value: 1)
            cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: phase)
            cg.setIntegerValueField(CGEventField(rawValue: 123)!, value: momentumPhase)
            cg.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)      // (or every event would be of the same moment)
            if let e = NSEvent(cgEvent: cg) { target(e) }
            seen.append(offset)
        }
        for i in 0..<steps {
            // phases: began, changed…, ended (or, with `end` off, still changing; a lone `end` step is the release)
            let phase: Int64 = steps == 1 && end ? 4 : i == 0 ? 1 : (i == steps - 1 && end ? 4 : 2)
            send(dx / CGFloat(steps), dy / CGFloat(steps), phase: phase, momentumPhase: 0)
        }
        // the trackpad's momentum after the release: began, changed…, ended, slowing down
        for i in 0..<momentum {
            let f = CGFloat(momentum - i) / CGFloat(max(1, momentum))
            send(dx / CGFloat(steps) * f, dy / CGFloat(steps) * f, phase: 0, momentumPhase: i == 0 ? 1 : (i == momentum - 1 ? 3 : 2))
        }
        return seen
    }
    var debugOffset: CGFloat { offset }
    /// What the tours look at: the picture on screen, the one in the air, and how much is covered.
    var debugPull: (hero: NSRect?, cover: CGFloat, media: NSRect, panel: NSRect) { (hero?.frame, cover, mediaFrame, panelSurface.isHidden ? .zero : panelSurface.frame) }
    /// Zooms the photo by `k` into the middle, and pushes it as far as it goes to its left.
    func debugZoom(_ k: CGFloat) -> NSRect {
        guard let p = page else { return .zero }
        p.scroll.setMagnification(k, centeredAt: NSPoint(x: sideRoom + mediaWidth / 2, y: bounds.height / 2))
        return p.pictureFrame
    }
    var debugPageCount: Int { pages.count }
    #endif

    // MARK: Buttons, keys, clicks

    /// Stops the video on screen (the viewer is closing).
    func teardown() {
        holdMedia(nil)
        finishMotion()
        stopLink()
        stopFlight()
        rememberCurrentVideo()
        // closing: the card's player goes back to it (playing on, or paused where it was left)
        if let p = lentPlayer {
            lentPlayer = nil
            pages[lentIndex]?.handBack()
            giveBack?(p)
        }
        pages.values.forEach { $0.teardown() }
    }

    override var acceptsFirstResponder: Bool { true }
    @objc private func closeTapped() { onClose?() }
    @objc private func toggleFavorite() {
        let next = !current.isFavorite
        guard (try? Core.action(next ? .favorite : .unfavorite, media: [current.mediaId])) != nil else { return }
        items[index].favorite = next
        updateFavoriteButtons()
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
    }
    @objc private func shareTapped() {
        let anchor = isPortraitLayout ? dockShare : share
        let item = current
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            NSSharingServicePicker(items: [vp.url]).show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            return
        }
        Task { [weak self] in
            let outcome = await OffloadSupport.ensureOriginal(item.mediaId) { _ in }
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                case .done(let url):
                    // (the media it fetched: the page may have been turned meanwhile)
                    if let i = self.items.firstIndex(where: { $0.mediaId == item.mediaId }) { self.items[i].offloaded = false }
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                    // turned to another media meanwhile: its menu would share the wrong one
                    guard self.current.mediaId == item.mediaId else { return }
                    NSSharingServicePicker(items: [url]).show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
                case .unavailable, .failed:
                    macAlert(self.window, L("common.notDone"), L("offload.share.unavailable"))
                case .cancelled:
                    break
                }
            }
        }
    }
    /// ⌘C: the file (and, for a photo, the image) on the clipboard.
    @objc func copy(_ sender: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        // the original when it is here (an offloaded one: only the picture shown, for a photo)
        var objs: [NSPasteboardWriting] = []
        if let vp = Core.mediaViewPath(current.mediaId), vp.original { objs.append(vp.url as NSURL) }
        if current.kind == .photo, let img = page?.image.image { objs.append(img) }
        guard !objs.isEmpty else { NSSound.beep(); return }
        pb.writeObjects(objs)
    }
    override func keyDown(with event: NSEvent) {
        // ← → turn the page, on a video too (they never seek); space, ↑ ↓ and F go to the video
        if let p = page?.player, p.handleViewerKey(event) { return }
        switch event.keyCode {
        case 53: onClose?()
        case 123: goPrev()
        case 124: goNext()
        default:
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "c" { copy(nil) } else { super.keyDown(with: event) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard current.kind == .photo, let p = page else { return }
        // (a click in the post's panel is the panel's)
        if !panelSurface.isHidden, panelSurface.frame.contains(convert(event.locationInWindow, from: nil)) { return }
        // a double click zooms; one click does nothing on the Mac (the buttons stay)
        if event.clickCount == 2 { p.toggleZoom(at: event.locationInWindow) }
    }
}

/// The post beside the media in a wide viewer opened from 浏览, as X on the web: the author, all
/// of the text (selectable, links work), the link to the post, then its tags (a post with no
/// text may show only its tags).
struct MacPostPanel: View {
    let item: FeedItem?


    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let item {
                PanelSplit {
                    ScrollView { post(item) }
                    if !item.tags.isEmpty { ScrollView { tags(item) }.scrollBounceBehavior(.basedOnSize) }
                }
                // from the very top (the viewer's title bar has nothing on this side)
                .ignoresSafeArea(edges: .top)
                .id(item.postId)
            }
        }
        .overlay(alignment: .leading) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1).ignoresSafeArea() }
    }

    private func post(_ item: FeedItem) -> some View {
        // the sizes of X's post on the web (a 15 pt name and handle, 17 pt text)
        VStack(alignment: .leading, spacing: 14) {
            if item.authorName != nil || item.screenName != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let name = item.authorName { Text(name).font(.system(size: 16, weight: .bold)) }
                    if let sn = item.screenName { Text("@" + sn).font(.system(size: 15)).foregroundStyle(.secondary) }
                }
            }
            if let text = item.text, !text.isEmpty {
                Text(PostCaptionView.linked(text))
                    .font(.system(size: 17))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let s = item.url, let url = URL(string: s) {
                Link(destination: url) {
                    Text(s).font(.system(size: 15)).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .help(s)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private func tags(_ item: FeedItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // a line between the post and its tags (none when the tags are all there is)
            if item.authorName != nil || item.screenName != nil || !(item.text ?? "").isEmpty || item.url != nil { Divider() }
            PanelTagFlow(spacing: 8) {
                ForEach(item.tags, id: \.label) { t in
                    HStack(spacing: 6) {
                        Circle().fill(Color(nsColor: NSColor.tagColor(t))).frame(width: 7, height: 7)
                        Text(t.label).font(.system(size: 14, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(EdgeInsets(top: 0, leading: 20, bottom: 20, trailing: 20))
    }
}

/// The post fills the panel and scrolls; its tags stand at the bottom, with half the panel at most.
private struct PanelSplit: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var top = bounds.height
        if subviews.count > 1 {
            let tags = min(subviews[1].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height, bounds.height / 2)
            top -= tags
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + top), proposal: ProposedViewSize(width: bounds.width, height: tags))
        }
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: top))
    }
}

/// Tags in rows, wrapping to the panel's width.
private struct PanelTagFlow: Layout {
    var spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { y += row + spacing; x = 0; row = 0 }
            x += s.width + spacing
            row = max(row, s.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            row = max(row, s.height)
        }
    }
}

/// The caption's host: as tall as the viewer (the caption sits at its bottom and may grow), but
/// only the caption itself takes clicks; above it they reach the media.
final class CaptionHostView: NSHostingView<PostCaptionView> {
    var contentHeight: CGFloat = 0
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        // not flipped: y runs up from the bottom edge
        return p.y <= contentHeight ? super.hitTest(point) : nil
    }
}

/// Status reported by `MacViewerPage` to `MacMediaViewer`'s global top banner.
fileprivate struct MacOffloadBannerState {
    var text: String?
    var progress: Double?
    var retry: (() -> Void)?
}

/// One page of the viewer: a zoomable photo, or a video (its poster until it is the current page,
/// then the player).
final class MacViewerPage: NSView {
    let item: FeedItem
    let scroll = PagingScrollView()
    let image = NSImageView()
    /// What the scroll view moves: as large as the page, with the photo where nothing covers it.
    private let canvas = NSView()
    private let clip = PictureClipView()
    /// What lies over the page at its edges.
    var clear = NSEdgeInsets() { didSet { if !NSEdgeInsetsEqual(clear, oldValue) { needsLayout = true } } }
    /// Where a video's way back is.
    var backTop: CGFloat = 12 { didSet { player?.backTop = backTop } }
    private var clearRect: NSRect { NSRect(x: clear.left, y: clear.bottom, width: max(0, bounds.width - clear.left - clear.right), height: max(0, bounds.height - clear.top - clear.bottom)) }
    /// The photo in its view.
    private var shownRect: NSRect {
        let size = image.image?.size ?? NSSize(width: max(1, item.width), height: max(1, item.height))
        guard size.width > 0, size.height > 0, image.bounds.width > 0, image.bounds.height > 0 else { return image.bounds }
        return AVMakeRect(aspectRatio: size, insideRect: image.bounds)
    }
    /// Where it is on the page, however near.
    var pictureFrame: NSRect { convert(shownRect, from: image) }
    /// The photo, or the still a video is shown over.
    var shownImage: NSImage? { image.image }
    private(set) var player: MacPlayerView?
    var onMediaGeometryChanged: (() -> Void)?
    var onSwipe: ((NSEvent) -> Bool)? { didSet { scroll.onSwipe = onSwipe } }
    fileprivate var onOffloadStatus: ((MacOffloadBannerState?) -> Void)?
    private var imageToken: MacMediaLoader.Token?
    private var ensureTask: Task<Void, Never>?

    private func ensurePhotoIfOffloaded() {
        guard item.kind == .photo else { return }
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            onOffloadStatus?(nil)
            // back already (fetched for something else): its card does not know yet
            if item.isOffloaded { NotificationCenter.default.post(name: .libraryChanged, object: nil) }
            return
        }
        ensureTask?.cancel()
        onOffloadStatus?(MacOffloadBannerState(text: L("offload.fetching"), progress: 0.05, retry: nil))
        let mediaId = item.mediaId
        ensureTask = Task { [weak self] in
            let outcome = await OffloadSupport.ensureOriginal(mediaId) { [weak self] st in
                if let p = st.progress {
                    self?.onOffloadStatus?(MacOffloadBannerState(
                        text: L("offload.fetchingProgress", "\(Int((p * 100).rounded()))%"),
                        progress: max(0.05, p),
                        retry: nil
                    ))
                }
            }
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                case .done(let url):
                    self.onOffloadStatus?(nil)
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                    self.loadedPixels = 0
                    MacMediaLoader.shared.cancel(self.imageToken)
                    self.imageToken = MacMediaLoader.shared.load(path: url.path, isVideo: false, maxPixel: 2048) { [weak self] img in
                        guard let self, let img else { return }
                        self.image.image = img
                        self.onMediaGeometryChanged?()
                    }
                case .unavailable:
                    self.onOffloadStatus?(MacOffloadBannerState(text: L("offload.unavailable"), progress: nil, retry: { [weak self] in self?.ensurePhotoIfOffloaded() }))
                case .failed:
                    self.onOffloadStatus?(MacOffloadBannerState(text: L("offload.failed"), progress: nil, retry: { [weak self] in self?.ensurePhotoIfOffloaded() }))
                case .cancelled:
                    self.onOffloadStatus?(nil)
                }
            }
        }
    }
    private var loadedPixels: CGFloat = 0

    init(item: FeedItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        scroll.allowsMagnification = item.kind == .photo
        scroll.minMagnification = 1
        scroll.maxMagnification = 6
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        clip.drawsBackground = false
        scroll.contentView = clip
        image.imageScaling = .scaleProportionallyUpOrDown
        canvas.addSubview(image)
        scroll.documentView = canvas
        clip.picture = { [weak self] in self.map { $0.canvas.convert($0.shownRect, from: $0.image) } ?? .zero }
        addSubview(scroll)
        NotificationCenter.default.addObserver(self, selector: #selector(zoomed), name: NSScrollView.didEndLiveMagnifyNotification, object: scroll)
        load(pixels: 2048)
    }
    required init?(coder: NSCoder) { fatalError() }

    var magnification: CGFloat { scroll.magnification }
    var currentImage: NSImage? { image.image }
    func showTransitionPoster(_ poster: NSImage) {
        if image.image == nil { image.image = poster }
    }

    func mediaFrame(in view: NSView, size: CGSize) -> CGRect {
        if let player { return player.convert(player.mediaFrame(size: size), to: view) }
        let frame = AVMakeRect(aspectRatio: image.image?.size ?? size, insideRect: image.bounds)
        return image.convert(frame, to: view).intersection(scroll.convert(scroll.bounds, to: view))
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        clip.clear = clear
        canvas.frame = NSRect(origin: .zero, size: bounds.size)
        image.frame = clearRect
        player?.frame = clearRect
        clip.scroll(to: clip.constrainBoundsRect(clip.bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    /// It became the page on screen: a video starts playing.
    func activate(videoStart: CMTime, isFavorited: Bool = false, onClose: @escaping () -> Void,
                  onToggleFavorite: (() -> Void)? = nil, onControlsVisible: ((Bool) -> Void)? = nil,
                  player lent: AVPlayer? = nil) {
        if item.kind == .photo {
            ensurePhotoIfOffloaded()
            return
        }
        guard player == nil else { return }
        let startPlayer: (URL?) -> Void = { [weak self] url in
            guard let self else { return }
            if let url, let pending = self.player, pending.isPending {
                // the original arrived: it plays in the same player
                self.onOffloadStatus?(nil)
                pending.attachOriginal(url)
                return
            }
            guard self.player == nil else { return }
            if url != nil { self.onOffloadStatus?(nil) }
            // without the original: the same player over the preview, until it is here
            let p = url.map { MacPlayerView(url: $0, startAt: videoStart, player: lent) } ?? MacPlayerView(pendingPreview: self.image.image)
            p.embedded = true
            p.isFavorited = isFavorited
            p.onMediaGeometryChanged = { [weak self] in self?.onMediaGeometryChanged?() }
            p.onClose = onClose
            p.onToggleFavorite = onToggleFavorite
            p.onControlsVisible = onControlsVisible
            p.frame = self.clearRect
            p.backTop = self.backTop
            self.addSubview(p)
            self.player = p
            // the window shows the video's controls now instead of the photo's buttons
            onControlsVisible?(true)
        }
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            if item.isOffloaded { NotificationCenter.default.post(name: .libraryChanged, object: nil) }
            startPlayer(vp.url)
            return
        }
        startPlayer(nil)
        func beginFetch() {
            ensureTask?.cancel()
            onOffloadStatus?(MacOffloadBannerState(text: L("offload.fetching"), progress: 0.05, retry: nil))
            let mediaId = item.mediaId
            ensureTask = Task { [weak self] in
                let outcome = await OffloadSupport.ensureOriginal(mediaId) { [weak self] st in
                    if let p = st.progress {
                        self?.onOffloadStatus?(MacOffloadBannerState(
                            text: L("offload.fetchingProgress", "\(Int((p * 100).rounded()))%"),
                            progress: max(0.05, p),
                            retry: nil
                        ))
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    switch outcome {
                    case .done(let url):
                        NotificationCenter.default.post(name: .libraryChanged, object: nil)
                        startPlayer(url)
                    case .unavailable:
                        self.onOffloadStatus?(MacOffloadBannerState(text: L("offload.unavailable"), progress: nil, retry: { beginFetch() }))
                    case .failed:
                        self.onOffloadStatus?(MacOffloadBannerState(text: L("offload.failed"), progress: nil, retry: { beginFetch() }))
                    case .cancelled:
                        self.onOffloadStatus?(nil)
                    }
                }
            }
        }
        beginFetch()
    }

    /// The viewer closes on the feed card's player: let go of it, playing.
    func handBack() {
        guard let p = player, p.isLent else { return }
        _ = p.handBack()
    }

    /// Another page is current now: a video stops (its poster shows again), a zoom resets.
    func deactivate() {
        ensureTask?.cancel(); ensureTask = nil
        onOffloadStatus?(nil)
        player?.teardown()
        player?.removeFromSuperview()
        player = nil
        if scroll.magnification > 1.001 { scroll.magnification = 1 }
    }

    func teardown() {
        deactivate()
        MacMediaLoader.shared.cancel(imageToken); imageToken = nil
        image.image = nil
        loadedPixels = 0
    }

    func toggleZoom(at windowPoint: NSPoint) {
        guard item.kind == .photo else { return }
        let p = scroll.contentView.convert(windowPoint, from: nil)
        if scroll.magnification > 1.01 { scroll.animator().magnification = 1 } else { scroll.animator().setMagnification(2.5, centeredAt: p) }
    }

    private func load(pixels: CGFloat) {
        guard pixels > loadedPixels else { return }
        loadedPixels = pixels
        MacMediaLoader.shared.cancel(imageToken)
        let id = item.mediaId
        imageToken = MacMediaLoader.shared.load(item, maxPixel: pixels) { [weak self] img in
            guard let self, self.item.mediaId == id else { return }
            if let img { self.image.image = img } else { self.loadedPixels = 0 }
            self.onMediaGeometryChanged?()
        }
    }
    @objc private func zoomed() { if scroll.magnification > 1.2, item.kind == .photo { load(pixels: 4096) } }
}

/// Where a zoomed photo may be: it fills the page, under all that lies over it, and each of its
/// edges can be brought out from there, but no further. As long as it is smaller than what is free,
/// it stays in the middle of that.
private final class PictureClipView: NSClipView {
    /// The photo, in the document.
    var picture: (() -> NSRect)?
    var clear = NSEdgeInsets()

    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        guard let p = picture?(), p.width > 0, p.height > 0, proposed.width > 0, frame.width > 0 else { return super.constrainBoundsRect(proposed) }
        let near = frame.width / proposed.width
        func place(_ at: CGFloat, _ length: CGFloat, _ before: CGFloat, _ after: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            let free = length - before - after
            if to - from <= free { return (from + to) / 2 - before - free / 2 }
            return min(max(at, from - before), to + after - length)
        }
        var r = proposed
        r.origin.x = place(r.minX, r.width, clear.left / near, clear.right / near, p.minX, p.maxX)
        r.origin.y = place(r.minY, r.height, clear.bottom / near, clear.top / near, p.minY, p.maxY)
        return r
    }
}

/// The photo (or the video) on its way between the viewer and its tile: it fills its frame,
/// so that a square tile's crop closes in as the frame takes the tile's shape.
private final class ViewerHero: NSView {
    private let content = CALayer()
    /// The whole picture's shape.
    var shape = NSSize(width: 1, height: 1)
    var picture: CGImage? { didSet { content.contents = picture; place() } }
    /// It goes on playing in the air.
    var film: AVPlayerLayer? { didSet { if let film { content.addSublayer(film); place() } } }
    var radius: CGFloat = 0 { didSet { layer?.cornerRadius = radius } }
    var corners: CACornerMask = [] { didSet { layer?.maskedCorners = corners } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        layer?.addSublayer(content)
        content.contentsGravity = .resizeAspectFill
    }
    required init?(coder: NSCoder) { fatalError() }
    override var frame: NSRect { didSet { place() } }
    override func layout() { super.layout(); place() }
    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // the whole picture over the frame, from its middle
        let k = max(bounds.width / max(1, shape.width), bounds.height / max(1, shape.height))
        let size = NSSize(width: shape.width * k, height: shape.height * k)
        content.frame = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        film?.frame = content.bounds
        CATransaction.commit()
    }
}

/// The viewer's zoomable image: sideways two-finger swipes go to the viewer (to page) unless it
/// is zoomed in; everything else scrolls and zooms as usual.
final class PagingScrollView: NSScrollView {
    var onSwipe: ((NSEvent) -> Bool)?
    override func scrollWheel(with e: NSEvent) {
        if onSwipe?(e) == true { return }
        super.scrollWheel(with: e)
    }
}

/// Full-width hairline progress bar sitting flush on the top edge of the Twitter-style black video bar.
final class MacTopEdgeScrubBar: NSView {
    var progress: Double = 0 { didSet { needsDisplay = true } }
    var onScrub: ((Double, Bool) -> Void)?
    private var hovering = false { didSet { needsDisplay = true } }
    private var dragging = false { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private func fraction(for event: NSEvent) -> Double {
        let x = convert(event.locationInWindow, from: nil).x
        return bounds.width > 0 ? min(1, max(0, Double(x / bounds.width))) : 0
    }
    override func mouseDown(with event: NSEvent) {
        dragging = true
        let f = fraction(for: event)
        progress = f
        onScrub?(f, false)
    }
    override func mouseDragged(with event: NSEvent) {
        guard dragging else { return }
        let f = fraction(for: event)
        progress = f
        onScrub?(f, false)
    }
    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        dragging = false
        let f = fraction(for: event)
        progress = f
        onScrub?(f, true)
    }

    override func draw(_ dirtyRect: NSRect) {
        let trackH: CGFloat = dragging ? 11.0 : (hovering ? 4.5 : 2.5)
        let radius: CGFloat = dragging ? trackH / 2 : 0
        let y = (bounds.height - trackH) / 2
        let w = bounds.width
        NSColor.white.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: y, width: w, height: trackH), xRadius: radius, yRadius: radius).fill()
        let fillW = max(0, min(w, w * CGFloat(progress)))
        if fillW > 0 {
            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: 0, y: y, width: fillW, height: trackH), xRadius: radius, yRadius: radius).fill()
        }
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


/// Where the media on screen is among its post's: a dot for each, the current one bright. A
/// click on a dot goes to that media.
struct MacPostDots: View {
    let count: Int
    let current: Int
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<count, id: \.self) { i in
                Circle()
                    .fill(Color.white.opacity(i == current ? 1 : 0.4))
                    .frame(width: 7, height: 7)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle().inset(by: -4))
                    .onTapGesture { if i != current { onSelect(i) } }
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 2, x: 0, y: 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(current + 1) / \(count)")
    }
}
