import CoreGraphics
import QuartzCore

/// One drawn tile, in screen points.
struct Tile {
    var x: CGFloat
    var y: CGFloat
    var side: CGFloat
    var alpha: CGFloat
    var index: Int                 // position in the item list (layout)
    var photo: Int = 0             // photo identity (appearance)
    /// top-left, top-right, bottom-right, bottom-left
    var radii: (CGFloat, CGFloat, CGFloat, CGFloat)
}

/// The pinch-zoom state machine reverse-engineered from Photos (FINDINGS.md §2–§7).
///
/// One lattice of cells (pitch = side + gap, gap fixed in screen space) anchored at the
/// photo that was under the fingers. Every column count is a *layer* that only decides which
/// photo sits in which cell; layers cross-fade over each other.
final class ZoomEngine {
    var cfg: GridConfig
    var rest: RestState
    private(set) var zoom: Zoom?
    /// Photo identities in display order; index i of the grid shows photo items[i].
    var items: [Int] { didSet { cfg.count = items.count } }
    /// Photos not drawn by the grid (they are lifted out by the context menu).
    var hidden: Set<Int> = []
    var isZooming: Bool { zoom != nil }
    /// The side trails the fingers by about two frames (off when recorded frames are replayed).
    var smooths = false
    /// Something stands above the pictures (an album's cover). As in Photos it does not go with them
    /// while they zoom: it stays where it is until the fingers let go, then takes the place it will rest at.
    var hasHeader = false

    struct Zoom {
        var anchor: Int
        var rel: CGPoint              // finger position inside the anchor cell (side units)
        var cols: [Int]               // column of the anchor cell in every layer
        var anchors: [Int]            // photo in the anchor cell of every layer
        var phases: [Int]             // resting phase of every layer
        var finger: CGPoint           // effective finger position (incl. regrab offset)
        var fingerOffset: CGPoint
        var lnBase: CGFloat           // ln(raw side) when the current pinch began
        var lnRaw: CGFloat            // ln(raw side) now
        var lnFinger: CGFloat         // ln(raw side) the fingers ask for
        var lnStart: CGFloat          // ln(raw side) when these fingers went down
        var lnVel: CGFloat = 0        // settle spring velocity
        var level: CGFloat            // cross-fade progress L (0 = densest layer)
        var target: Int               // latched layer T
        var pinching = true
        var prevLnRaw: CGFloat
        var prevLnSide: CGFloat
        var sideRate: CGFloat = 0     // |d ln side / dt|
        var lastTime: CFTimeInterval = 0
        /// How far the page is scrolled for the header: before the fingers lift, and where it goes then.
        var headFrom: CGFloat = 0, headTo: CGFloat = 0
        var headTime: CGFloat = 0     // since they lifted
    }

    init(cfg: GridConfig, rest: RestState) {
        self.cfg = cfg
        self.rest = rest
        self.items = Array(0..<cfg.count)
    }

    // MARK: - Gesture

    func beginPinch(at finger: CGPoint, time: CFTimeInterval) {
        if var z = zoom {
            // A pinch during the settle continues from the current state; keep the picture still.
            z.fingerOffset = CGPoint(x: z.finger.x - finger.x, y: z.finger.y - finger.y)
            z.lnBase = z.lnRaw
            z.lnFinger = z.lnRaw
            z.lnStart = z.lnRaw
            z.lnVel = 0
            z.pinching = true
            z.headFrom = headerOffset(z)
            z.headTo = z.headFrom
            z.lastTime = time
            zoom = z
            return
        }
        let lv = rest.level
        let n = cfg.columns[lv]
        let side = cfg.side(lv), pitch = cfg.pitch(lv)
        let cy = finger.y - cfg.insetTop + rest.offset
        let col = min(max(Int(floor(finger.x / pitch)), 0), n - 1)
        let row = max(0, Int(floor(cy / pitch)))
        let index = min(max(row * n + col - rest.phase, 0), max(cfg.count - 1, 0))
        let c = cfg.cell(of: index, level: lv, phase: rest.phase)
        let rel = CGPoint(x: (finger.x - CGFloat(c.col) * pitch) / side,
                          y: (cy - CGFloat(c.row) * pitch) / side)

        var cols = [Int](repeating: 0, count: cfg.levels)
        var phases = [Int](repeating: 0, count: cfg.levels)
        var anchors = [Int](repeating: index, count: cfg.levels)
        for l in 0..<cfg.levels where l != lv {
            (cols[l], phases[l], anchors[l]) = chooseColumn(level: l, anchor: index, rel: rel, finger: finger)
            // A layer that fits the screen as a whole rests at the top. From a page whose top shows too, the
            // two keep one top edge all the way: the same row is under the fingers in both (there may be
            // no picture in it). By the photo's own row, one would reach above the other's first row.
            if cfg.maxOffset(level: l, phase: 0) <= 0, rest.phase == 0, rest.offset < cfg.insetTop + side {
                phases[l] = 0
                anchors[l] = c.row * cfg.columns[l] + cols[l]
            }
        }
        cols[lv] = c.col; phases[lv] = rest.phase
        let ln0 = log(side)
        zoom = Zoom(anchor: index, rel: rel, cols: cols, anchors: anchors, phases: phases,
                    finger: finger, fingerOffset: .zero,
                    lnBase: ln0, lnRaw: ln0, lnFinger: ln0, lnStart: ln0, level: CGFloat(lv), target: lv,
                    prevLnRaw: ln0, prevLnSide: ln0, lastTime: time, headFrom: rest.offset, headTo: rest.offset)
    }

    func pinchChanged(scale: CGFloat, finger: CGPoint) {
        guard var z = zoom, z.pinching else { return }
        z.finger = CGPoint(x: finger.x + z.fingerOffset.x, y: finger.y + z.fingerOffset.y)
        z.lnFinger = z.lnBase + log(max(scale, 1e-3))
        if !smooths { z.lnRaw = z.lnFinger }
        zoom = z
    }

    /// `velocity` is the recognizer's scale velocity (scale/s).
    func release(velocity: CGFloat, scale: CGFloat) {
        guard var z = zoom, z.pinching else { return }
        var v = clampf(velocity / max(scale, 1e-3), -8, 8)
        if abs(v) < 0.05 { v = 0 }
        // The layer nearest to where the movement would run out …
        let began = nearestLevel(z.lnStart), moved = z.lnFinger - z.lnStart
        var to = nearestLevel(z.lnFinger + v * GridConfig.releaseProjection)
        // … and if that is where it began: one step the way the fingers went, unless they were
        // going back as they lifted.
        if to == began {
            let meant = v == 0 ? abs(exp(moved) - 1) > GridConfig.stepIntent : v * moved > 0
            if meant { to = min(max(began + (moved > 0 ? 1 : -1), 0), cfg.levels - 1) }
        }
        z.target = to
        z.pinching = false
        z.lnVel = v
        z.headTo = restState(z).offset
        z.headTime = 0
        zoom = z
    }

    // MARK: - Per frame

    /// Advances the zoom. Returns the new resting state when the zoom has finished.
    func tick(time: CFTimeInterval) -> RestState? {
        guard var z = zoom else { return nil }
        let dt = CGFloat(min(max(time - z.lastTime, 0), 1.0 / 30))
        z.lastTime = time

        if z.pinching {
            z.lnRaw += (z.lnFinger - z.lnRaw) * (smooths ? 1 - exp(-3 * dt / GridConfig.pinchSmoothing) : 1)
        } else {
            z.headTime += dt
            let goal = log(cfg.side(z.target))
            let w = GridConfig.springOmega
            var t = dt
            while t > 1e-6 {
                let h = min(t, 1.0 / 480)
                let a = -w * w * (z.lnRaw - goal) - 2 * w * z.lnVel
                z.lnVel += a * h
                z.lnRaw += z.lnVel * h
                t -= h
            }
        }

        let s = cfg.displaySide(lnRaw: z.lnRaw)
        let lnS = log(s)
        if dt > 0 {
            let inst = abs(lnS - z.prevLnSide) / dt
            z.sideRate += (inst - z.sideRate) * min(1, dt * 30)
        }
        if z.pinching {
            z.target = latch(target: z.target, side: s, direction: z.lnRaw - z.prevLnRaw)
        }
        z.prevLnRaw = z.lnRaw
        z.prevLnSide = lnS

        // Cross-fade progress: time plus gesture motion, toward the latched layer.
        let rate = GridConfig.fadeBase + GridConfig.fadeGain * z.sideRate
        let diff = CGFloat(z.target) - z.level
        z.level += (diff > 0 ? 1 : -1) * min(abs(diff), rate * dt)
        zoom = z

        // Done once the remaining motion is below a third of a pixel and the fade has landed.
        let remaining = abs(z.lnRaw - log(cfg.side(z.target))) * cfg.side(z.target)
        if !z.pinching, remaining < 0.33 / cfg.scale, abs(z.lnVel) < 0.02,
           abs(z.level - CGFloat(z.target)) < 0.02, !hasHeader || z.headTime >= GridConfig.headerGlide {
            return finish()
        }
        return nil
    }

    /// Jumps a settling zoom to its end state (used when the user starts scrolling mid-settle).
    func finishNow() -> RestState? {
        guard var z = zoom, !z.pinching else { return nil }
        z.lnRaw = log(cfg.side(z.target))
        z.lnVel = 0
        z.level = CGFloat(z.target)
        zoom = z
        return finish()
    }

    private func nearestLevel(_ ln: CGFloat) -> Int {
        let s = exp(ln)
        return (0..<cfg.levels).min { abs(cfg.side($0) - s) < abs(cfg.side($1) - s) } ?? 0
    }

    private func latch(target: Int, side s: CGFloat, direction: CGFloat) -> Int {
        var t = target
        if direction > 0 {
            while t < cfg.levels - 1 && s > cfg.up(t) { t += 1 }
        } else if direction < 0 {
            while t > 0 && s < cfg.down(t - 1) { t -= 1 }
        }
        return t
    }

    private func finish() -> RestState? {
        guard let z = zoom else { return nil }
        rest = restState(z)
        zoom = nil
        return rest
    }

    /// Where the grid comes to rest from here.
    private func restState(_ z: Zoom) -> RestState {
        let l = z.target
        let r = restAnchorPoint(level: l, z: z)
        let n = cfg.columns[l]
        let row = (z.anchors[l] + z.phases[l]) / n
        let contentY = CGFloat(row) * cfg.pitch(l) + z.rel.y * cfg.side(l)
        let offset = clampf(cfg.insetTop + contentY - r.y, 0, cfg.maxOffset(level: l, phase: z.phases[l]))
        return RestState(level: l, phase: z.phases[l], offset: offset)
    }

    // MARK: - Anchor geometry

    /// Anchor cell of a layer, as Photos does it: the column whose resting x is nearest the
    /// finger (experiment J), holding the anchor photo. If the first row would be on screen in
    /// that resting layout, the layer is top-aligned instead so the first row is full, and the
    /// anchor cell keeps its column but holds the photo that sits there in the top-aligned
    /// layout, on the anchor's row (experiment TOP).
    private func chooseColumn(level l: Int, anchor: Int, rel: CGPoint, finger: CGPoint) -> (col: Int, phase: Int, photo: Int) {
        let n = cfg.columns[l]
        let side = cfg.side(l), pitch = cfg.pitch(l)
        let col = min(max(Int(((finger.x - rel.x * side) / pitch).rounded()), 0), n - 1)
        let phase = posmod(col - anchor, n)
        let row = (anchor + phase) / n
        let o = clampf(cfg.insetTop + CGFloat(row) * pitch + rel.y * side - finger.y,
                       0, cfg.maxOffset(level: l, phase: phase))
        if o < cfg.insetTop + side {
            let photo = min((anchor / n) * n + col, max(cfg.count - 1, 0))
            return (photo % n, 0, photo)
        }
        return (col, phase, anchor)
    }

    /// Where the anchor point would be on screen if the grid came to rest in layer `l`.
    private func restAnchorPoint(level l: Int, z: Zoom) -> CGPoint {
        let n = cfg.columns[l]
        let side = cfg.side(l), pitch = cfg.pitch(l)
        let row = (z.anchors[l] + z.phases[l]) / n
        let x = CGFloat(z.cols[l]) * pitch + z.rel.x * side
        let contentY = CGFloat(row) * pitch + z.rel.y * side
        let o = clampf(cfg.insetTop + contentY - z.finger.y, 0, cfg.maxOffset(level: l, phase: z.phases[l]))
        return CGPoint(x: x, y: cfg.insetTop + contentY - o)
    }

    /// The header's place while it glides (within its own height: from far off it comes in from the edge).
    private func headerOffset(_ z: Zoom) -> CGFloat {
        let left = pow(1 - min(1, z.headTime / GridConfig.headerGlide), 3)
        if z.pinching || left == 1 { return z.headFrom }
        if left == 0 { return z.headTo }
        let a = min(z.headFrom, cfg.insetTop), b = min(z.headTo, cfg.insetTop)
        return b + (a - b) * left
    }

    /// How far the page is scrolled at this moment, also while it zooms: as the header goes, or
    /// without one as the first row of the layer that shows does.
    var offsetNow: CGFloat {
        guard let z = zoom else { return rest.offset }
        if hasHeader { return headerOffset(z) }
        let s = cfg.displaySide(lnRaw: z.lnRaw), pitch = s + cfg.gap
        let top = anchorPoint(side: s, z: z).y - z.rel.y * s
        func at(_ l: Int) -> CGFloat { max(0, cfg.insetTop - top + CGFloat((z.anchors[l] + z.phases[l]) / cfg.columns[l]) * pitch) }
        let l = min(max(Int(z.level), 0), cfg.levels - 1), up = min(l + 1, cfg.levels - 1)
        let v = z.level - CGFloat(l), w = v * v, a = at(l), b = at(up)
        let apart = min(1, abs(b - a) / 60), near = a + (b - a) * w
        return near + ((w < 0.5 ? a : b) - near) * apart
    }

    /// Anchor position: linear in side between the resting positions of the bracketing layers.
    private func anchorPoint(side s: CGFloat, z: Zoom) -> CGPoint {
        if s <= cfg.side(0) { return restAnchorPoint(level: 0, z: z) }
        for l in 0..<(cfg.levels - 1) where s <= cfg.side(l + 1) {
            let a = restAnchorPoint(level: l, z: z), b = restAnchorPoint(level: l + 1, z: z)
            let t = (s - cfg.side(l)) / (cfg.side(l + 1) - cfg.side(l))
            return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        return restAnchorPoint(level: cfg.levels - 1, z: z)
    }

    /// The top left of the cell under the fingers, which every layer shares.
    func anchorCorner(side s: CGFloat, z: Zoom) -> CGPoint {
        let a = anchorPoint(side: s, z: z)
        return CGPoint(x: a.x - z.rel.x * s, y: a.y - z.rel.y * s)
    }

    // MARK: - Frame

    struct FrameInfo {
        var side: CGFloat
        var level: CGFloat
        var target: Int
        var columns: Int
    }

    func info() -> FrameInfo {
        if let z = zoom {
            return FrameInfo(side: cfg.displaySide(lnRaw: z.lnRaw), level: z.level, target: z.target,
                             columns: cfg.columns[Int(z.level.rounded())])
        }
        return FrameInfo(side: cfg.side(rest.level), level: CGFloat(rest.level), target: rest.level,
                         columns: cfg.columns[rest.level])
    }

    private static func smooth(_ x: CGFloat) -> CGFloat { let t = clampf(x, 0, 1); return t * t * (3 - 2 * t) }

    /// Tiles for the current zoom frame, back to front.
    func zoomTiles(into out: inout [Tile]) {
        guard let z = zoom else { return }
        let s = cfg.displaySide(lnRaw: z.lnRaw)
        let p = s + cfg.gap
        let corner = anchorCorner(side: s, z: z), ax = corner.x, ay = corner.y

        var alpha = [CGFloat](repeating: 1, count: cfg.levels)
        for j in 1..<cfg.levels {
            let v = clampf(z.level - CGFloat(j - 1), 0, 1)
            alpha[j] = v * v
        }
        let drMin = Int(floor(-ay / p)), drMax = Int(floor((cfg.height - ay) / p))
        let dcScreenMin = Int(floor(-ax / p)), dcScreenMax = Int(floor((cfg.width - ax) / p))

        // The layer that is the page now, and the one fading in over it. Where only one of them has a
        // picture (above the other's first row, past its last picture) there is nothing to fade with, and
        // it would show as a ghost outside the grid: the page's go early, the other's come late. The denser
        // layers under them only fill in at the sides, along the page's own rows.
        let page = min(max(Int(z.level), 0), cfg.levels - 1), coming = page + 1
        let v = coming < cfg.levels ? clampf(z.level - CGFloat(page), 0, 1) : 0
        let from = GridConfig.beyondFrom
        let enters = Self.smooth((v - from) / (1 - from)), stays = 1 - Self.smooth(v / from)
        /// Whether the layer has a picture in that cell, or (beside its columns) at the end of that row.
        func reaches(_ l: Int, _ dr: Int, _ dc: Int) -> Bool {
            let n = cfg.columns[l], c = z.cols[l]
            let i = z.anchors[l] + dr * n + min(max(dc, -c), n - 1 - c)
            return i >= 0 && i < cfg.count
        }

        for l in 0..<cfg.levels {
            if l > 0 && alpha[l] <= 0.001 { continue }
            let n = cfg.columns[l]
            let c = z.cols[l]
            // Cells covered by an opaque sparser layer above need not be drawn.
            let opaqueAbove = ((l + 1)..<cfg.levels).filter { alpha[$0] >= 0.999 }
            let lo = max(-c, dcScreenMin), hi = min(n - 1 - c, dcScreenMax)
            if lo > hi { continue }
            for dr in drMin...drMax {
                for dc in lo...hi {
                    if opaqueAbove.contains(where: { m in
                        let cm = z.cols[m], nm = cfg.columns[m]
                        let im = z.anchors[m] + dr * nm + dc
                        return dc >= -cm && dc <= nm - 1 - cm && im >= 0 && im < cfg.count
                    }) { continue }
                    let idx = z.anchors[l] + dr * n + dc
                    if idx < 0 || idx >= cfg.count { continue }
                    let x = ax + CGFloat(dc) * p, y = ay + CGFloat(dr) * p
                    if hidden.contains(items[idx]) { continue }
                    var a = alpha[l]
                    if l == coming {
                        if !reaches(page, dr, dc) { a *= enters }
                    } else if !reaches(page, dr, dc) {
                        a = 0
                    } else if v > 0, !reaches(coming, dr, dc) {
                        a *= stays
                    }
                    if a <= 0.001 { continue }
                    out.append(Tile(x: x, y: y, side: s, alpha: a, index: idx, photo: items[idx],
                                    radii: radii(x: x, side: s, leftEdge: dc == -c, rightEdge: dc == n - 1 - c)))
                }
            }
        }
    }

    /// Tiles of a resting layout (optionally offset in y).
    func restTiles(_ r: RestState, into out: inout [Tile], alpha: CGFloat = 1) {
        let l = r.level, n = cfg.columns[l]
        let s = cfg.side(l), p = cfg.pitch(l)
        let rowMin = max(0, Int(floor((r.offset - cfg.insetTop) / p)))
        let rowMax = Int(floor((r.offset - cfg.insetTop + cfg.height) / p))
        guard rowMin <= rowMax else { return }
        for row in rowMin...rowMax {
            for col in 0..<n {
                let idx = row * n + col - r.phase
                if idx < 0 || idx >= cfg.count { continue }
                let x = CGFloat(col) * p, y = cfg.insetTop + CGFloat(row) * p - r.offset
                if hidden.contains(items[idx]) { continue }
                out.append(Tile(x: x, y: y, side: s, alpha: alpha, index: idx, photo: items[idx],
                                radii: radii(x: x, side: s, leftEdge: col == 0, rightEdge: col == n - 1)))
            }
        }
    }

    /// Screen frame of a photo in a resting layout.
    func restFrame(_ index: Int, _ r: RestState) -> CGRect {
        let c = cfg.cell(of: index, level: r.level, phase: r.phase)
        let p = cfg.pitch(r.level), s = cfg.side(r.level)
        return CGRect(x: CGFloat(c.col) * p, y: cfg.insetTop + CGFloat(c.row) * p - r.offset, width: s, height: s)
    }

    /// Index of the photo whose tile contains a screen point in the resting layout.
    func restIndex(at pt: CGPoint) -> Int? {
        let l = rest.level, n = cfg.columns[l], p = cfg.pitch(l), side = cfg.side(l)
        let cy = pt.y - cfg.insetTop + rest.offset
        guard pt.x >= 0, cy >= 0 else { return nil }
        let col = Int(pt.x / p), row = Int(cy / p)
        guard col < n, pt.x - CGFloat(col) * p <= side, cy - CGFloat(row) * p <= side else { return nil }
        let i = row * n + col - rest.phase
        return i >= 0 && i < cfg.count ? i : nil
    }

    /// Inner corners are rounded; a layer's outer corners square off as they reach the screen edge.
    func radii(x: CGFloat, side: CGFloat, leftEdge: Bool, rightEdge: Bool) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        let r = GridConfig.cornerRadius
        let l = leftEdge ? r * clampf(x / r, 0, 1) : r
        let rr = rightEdge ? r * clampf((cfg.width - x - side) / r, 0, 1) : r
        return (l, rr, rr, l)
    }
}
