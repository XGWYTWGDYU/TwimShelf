import AppKit
import AVFoundation

/// Moving between the pages: the buttons and keys, and two-finger swipes.
extension MacPhotoView {
    @objc func goPrev() { step(-1) }

    @objc func goNext() { step(1) }

    /// One page on, sliding (a step while the strip still moves finishes that move first).
    private func step(_ d: Int) {
        guard ViewerRules.canTurnPages(tagsOpen: tags != nil) else { return }
        finishMotion()
        guard items.indices.contains(index + d) else { return bounce(d) }
        animate(to: -CGFloat(d) * stride, duration: 0.3) { [weak self] in self?.commit(d) }
        window?.makeFirstResponder(self)
    }

    /// At the first or last page: the strip gives a little and comes back.
    private func bounce(_ d: Int) {
        animate(to: -CGFloat(d) * 30, duration: 0.12) { [weak self] in self?.animate(to: 0, duration: 0.22) {} }
    }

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

    func stopLink() { link?.invalidate(); link = nil }

    /// Ends a move at once, where it was going.
    func finishMotion() {
        guard let m = motion else { return }
        motion = nil
        stopLink()
        offset = m.to
        layoutPages()
        m.done()
    }

    /// Two-finger scrolling over the viewer. An unzoomed photo or a video has nothing to scroll,
    /// so the viewer takes every such event: a sideways gesture moves the strip with the fingers,
    /// one downwards takes the picture along (`pull`), anything else (and the momentum after it) is swallowed rather than bouncing the page's
    /// scroll view — which would otherwise start an elastic scroll of its own under the swipe and
    /// never see it end. A zoomed photo keeps its own scrolling (to pan). A mouse wheel (no
    /// precise deltas) is left alone: its clicks are not a swipe. Returns whether it was used.
    func swipe(_ e: NSEvent) -> Bool {
        guard e.hasPreciseScrollingDeltas, (page?.magnification ?? 1) <= 1.001 else { return false }
        // the tags are open: the media stays (nor is it pulled away from beside them)
        guard ViewerRules.canTurnPages(tagsOpen: tags != nil) else { return true }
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
}
