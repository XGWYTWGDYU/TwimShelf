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
