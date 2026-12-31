import AppKit
import AVFoundation

/// Pulling the viewer shut: the picture goes along with the fingers, then back into its tile.
extension MacPhotoView {
    func beginPull() {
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

    func pull(by d: CGSize, at t: TimeInterval) {
        pullSamples.append((t, d.height))
        pullSamples.removeAll { t - $0.t > 0.1 }
        pulled.width += d.width; pulled.height += d.height
        let down = max(0, pulled.height), k = max(0.35, 1 - down / max(1, bounds.height))
        let w = restRect.width * k, h = restRect.height * k
        hero?.frame = NSRect(x: restRect.midX + pulled.width - w / 2, y: restRect.midY - down - h / 2, width: w, height: h)
        cover = k
    }

    func letGo(cancelled: Bool) {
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

    func stopFlight() { flight = nil; flightLink?.invalidate(); flightLink = nil }
}

/// The trackpad scrolls on for a while after the fingers have left it. What is left of a gesture made in the
/// viewer is not for the page under it, which would be pulled along once the viewer lets events through.
enum LeftoverMomentum {
    private static var monitor: Any?
    static var isSwallowing: Bool { monitor != nil }
    #if DEBUG
    static var swallowed = 0
    #endif

    /// From now until the momentum ends or the next gesture begins.
    static func swallow() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            if e.momentumPhase.isEmpty { stop(); return e }
            #if DEBUG
            swallowed += 1
            #endif
            if e.momentumPhase == .ended || e.momentumPhase == .cancelled { stop() }
            return nil
        }
    }
    private static func stop() {
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
    }
}

/// The photo (or the video) on its way between the viewer and its tile: it fills its frame,
/// so that a square tile's crop closes in as the frame takes the tile's shape.
final class ViewerHero: NSView {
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
