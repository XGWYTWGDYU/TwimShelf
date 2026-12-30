import XCTest

/// Synthetic pinches over many start states, finger positions and gesture shapes.
///
/// The engine follows Photos, which does not always keep the photo under the fingers: a layer
/// puts the anchor in the column nearest the finger, and a layer whose first row would show is
/// top-aligned. These tests check the photo stays under the finger wherever Photos' rules keep
/// it there, that the layout never shows a partial first row at rest, and that a gesture that
/// comes back to where it started restores the original layout.
final class FingerTests: XCTestCase {

    // MARK: - Gesture driver

    struct Script {
        var name: String
        /// (duration in s, cumulative recognizer scale at the end), log-linear in between.
        var steps: [(Double, CGFloat)]
        var releaseVelocity: CGFloat = 0
        /// Finger drift per second while pinching (a pan during the pinch).
        var drift: CGPoint = .zero
    }

    static let scripts: [Script] = [
        Script(name: "in small", steps: [(0.4, 1.3)]),
        Script(name: "in one step", steps: [(0.5, 1.9)]),
        Script(name: "in two steps", steps: [(0.8, 6)]),
        Script(name: "in to cap", steps: [(0.8, 9)]),
        Script(name: "out small", steps: [(0.4, 0.8)]),
        Script(name: "out one step", steps: [(0.5, 0.55)]),
        Script(name: "out two steps", steps: [(0.8, 0.18)]),
        Script(name: "out into rubber", steps: [(0.8, 0.06)]),
        Script(name: "in-out", steps: [(0.4, 2.2), (0.4, 1)]),
        Script(name: "out-in", steps: [(0.4, 0.45), (0.4, 1)]),
        Script(name: "in-out-in", steps: [(0.3, 2.5), (0.3, 0.6), (0.3, 1.8)]),
        Script(name: "hold then in", steps: [(0.3, 1), (0.5, 2.4)]),
        Script(name: "fling in", steps: [(0.15, 1.25)], releaseVelocity: 6),
        Script(name: "fling out", steps: [(0.15, 0.85)], releaseVelocity: -6),
        Script(name: "slow in", steps: [(2.5, 3)]),
        Script(name: "in with pan", steps: [(0.6, 2.2)], drift: CGPoint(x: 0, y: 60)),
    ]

    struct Frame {
        var time: Double
        var side: CGFloat
        var finger: CGPoint
        var tiles: [Tile]
    }

    /// Runs one gesture to rest, handing every frame to `check`.
    @discardableResult
    static func run(_ engine: ZoomEngine, finger f0: CGPoint, _ script: Script, start: Double = 0,
                    check: (Frame) -> Void) -> RestState {
        let dt = 1.0 / 120
        var t = start
        var finger = f0
        engine.beginPinch(at: finger, time: t)
        var tiles: [Tile] = []
        func frame() {
            tiles.removeAll(keepingCapacity: true)
            engine.zoomTiles(into: &tiles)
            check(Frame(time: t, side: engine.info().side, finger: finger, tiles: tiles))
        }
        var scale: CGFloat = 1
        for (dur, target) in script.steps {
            let s0 = scale
            let n = max(1, Int(dur / dt))
            for k in 1...n {
                t += dt
                scale = s0 * pow(target / s0, CGFloat(k) / CGFloat(n))
                finger.x += script.drift.x * CGFloat(dt)
                finger.y += script.drift.y * CGFloat(dt)
                engine.pinchChanged(scale: scale, finger: finger)
                if let r = engine.tick(time: t) { return r }
                frame()
            }
        }
        engine.release(velocity: script.releaseVelocity, scale: scale)
        for _ in 0..<1200 {
            t += dt
            if let r = engine.tick(time: t) { return r }
            frame()
        }
        XCTFail("\(script.name): zoom did not come to rest")
        return engine.finishNow() ?? engine.rest
    }

    /// The photo whose colour dominates at the finger: the topmost tile there with alpha ≥ ½.
    static func photoUnder(_ p: CGPoint, _ tiles: [Tile]) -> Int? {
        var photo: Int?
        for t in tiles where t.alpha >= 0.5 && p.x >= t.x && p.x < t.x + t.side && p.y >= t.y && p.y < t.y + t.side {
            photo = t.photo
        }
        return photo
    }

    // MARK: - Letting go

    /// Which level a gesture ends on, from the middle one.
    private func ends(_ steps: [(Double, CGFloat)], velocity: CGFloat = 0, from level: Int = 1, smooth: Bool = false) -> Int {
        let e = Self.engine(level: level, offset: 900)
        e.smooths = smooth
        return Self.run(e, finger: CGPoint(x: 200, y: 400), Script(name: "release", steps: steps, releaseVelocity: velocity)) { _ in }.level
    }
    func testReleaseGoesWhereTheFingersMeant() {
        for smooth in [false, true] {
            XCTAssertEqual(ends([(0.3, 1.12)], smooth: smooth), 2, "over a tenth larger, resting: a step in")
            XCTAssertEqual(ends([(0.3, 0.88)], smooth: smooth), 0, "over a tenth smaller, resting: a step out")
            XCTAssertEqual(ends([(0.3, 1.06)], smooth: smooth), 1, "hardly moved, resting: back")
            XCTAssertEqual(ends([(0.1, 1.05)], velocity: 0.6, smooth: smooth), 2, "a flick in")
            XCTAssertEqual(ends([(0.1, 0.95)], velocity: -0.6, smooth: smooth), 0, "a flick out")
            XCTAssertEqual(ends([(0.3, 1.4)], velocity: -0.6, smooth: smooth), 1, "going back while lifting: nothing")
            XCTAssertEqual(ends([(0.1, 1.05)], velocity: 0.6, from: 2, smooth: smooth), 2, "no level beyond the last")
        }
    }

    /// The gap is two points of whole pixels, and a phone still has 10 / 5 / 3 / 1 to a row.
    func testTheGapAndTheColumnsOfAPhone() {
        for (scale, pixels) in [(CGFloat(1), CGFloat(2)), (2, 4), (3, 6)] {
            let c = GridConfig(width: 402, height: 874, scale: scale, insetTop: 0, insetBottom: 0, count: 10)
            XCTAssertEqual(c.gap * scale, pixels, accuracy: 1e-9)
        }
        var c = GridConfig(width: 402, height: 874, scale: 3, insetTop: 0, insetBottom: 0, count: 10)
        c.columns = GridConfig.columns(forWidth: 402)
        XCTAssertEqual(c.columns, [10, 5, 3, 1])
        for l in 0..<c.levels {
            let n = CGFloat(c.columns[l]), used = c.side(l) * n + c.gap * (n - 1)
            XCTAssertLessThanOrEqual(used, 402)
            XCTAssertGreaterThan(used, 402 - n / 3, "less than a pixel for each column is left over")
        }
    }

    // MARK: - Start states

    static let count = 206

    static func engine(level: Int, offset: CGFloat, count: Int = count) -> ZoomEngine {
        let cfg = photosConfig(count: count)
        // Resting states as the app produces them: the first row is full when it can be seen.
        var phase = cfg.bottomPhase(level)
        var o = min(offset, cfg.maxOffset(level: level, phase: phase))
        if o < cfg.insetTop + cfg.side(level) { phase = 0; o = min(offset, cfg.maxOffset(level: level, phase: 0)) }
        let e = ZoomEngine(cfg: cfg, rest: RestState(level: level, phase: phase, offset: max(0, o)))
        e.items = (0..<count).map { $0 }
        return e
    }

    /// Offsets from the very top to the very bottom.
    static func offsets(level: Int) -> [CGFloat] {
        let cfg = photosConfig(count: count)
        let m = cfg.maxOffset(level: level, phase: 0)
        return [0, 40, cfg.insetTop + cfg.side(level) + 1, 300, m * 0.5, m - 300, m - 30, m]
    }

    static let fingers: [CGPoint] = stride(from: CGFloat(8), through: 394, by: 29).flatMap { x in
        stride(from: CGFloat(150), through: 770, by: 88).map { y in CGPoint(x: x, y: y) }
    }

    // MARK: - A few pictures on a large screen

    /// An 11-inch iPad on its side with ten pictures: Photos, measured from a screen recording.
    static func pad(_ columns: [Int], level: Int = 0, count: Int = 10, offset: CGFloat = 0) -> ZoomEngine {
        let cfg = GridConfig(width: 1373, height: 954, scale: 2, insetTop: 107, insetBottom: 64, count: count, columns: columns, gapPoints: photosGap)
        let e = ZoomEngine(cfg: cfg, rest: RestState(level: level, phase: 0, offset: min(offset, cfg.maxOffset(level: level, phase: 0))))
        e.items = Array(0..<count)
        return e
    }

    /// The tiles that can be seen, by the top of their row.
    private static func rows(_ f: Frame, _ cfg: GridConfig, over alpha: CGFloat) -> [(y: CGFloat, photos: [Int])] {
        let seen = f.tiles.filter { $0.alpha > alpha && $0.x < cfg.width - 1 && $0.x + $0.side > 1 && $0.y < cfg.height - 1 && $0.y + $0.side > 1 }
        return Dictionary(grouping: seen) { ($0.y * 2).rounded() / 2 }.sorted { $0.key < $1.key }
            .map { (y: $0.key, photos: $0.value.sorted { $0.x < $1.x }.map(\.photo)) }
    }

    /// Fingers in the empty part of the page, below the pictures: in Photos the bottom of the last row
    /// stays where it was, whatever the size, and every layout has its own last row there.
    func testZoomFromTheEmptyPartKeepsTheLastRow() {
        let e = Self.pad([9, 7, 5, 3]), cfg = e.cfg
        let bottom = cfg.insetTop + cfg.contentHeight(level: 0, phase: 0)
        var last: [Int: [Int]] = [:]
        let finger = CGPoint(x: 1190, y: 655)
        Self.run(e, finger: finger, Script(name: "in and hold", steps: [(0.4, 2.7), (0.6, 2.7)])) { f in
            guard let z = e.zoom, z.pinching else { return }
            guard let low = Self.rows(f, cfg, over: 0.02).last else { return XCTFail("nothing on screen") }
            XCTAssertEqual(low.y + f.side, bottom, accuracy: 2, "side \(f.side)")
            for l in 0..<cfg.levels where abs(z.level - CGFloat(l)) < 0.01 { last[l] = low.photos }
        }
        // (three of them do not fill the width yet: beside them is the ninth, of the layout with five)
        XCTAssertEqual(last[3], [9, 8], "three to a row: the tenth picture alone")
    }

    /// Fingers on the first row, zooming in: where the row under them is at every size (points, from the recording).
    func testRowUnderTheFingersGoesAsInPhotos() {
        let recorded: [(side: CGFloat, bottom: CGFloat)] = [(164, 296), (181, 360), (187, 382), (212, 409), (232, 409), (261, 409),
            (284, 406), (299, 401), (315, 396), (331, 391), (358, 382), (382, 376), (400, 370), (424, 364)]
        let e = Self.pad([9, 7, 5, 3])
        var frames: [(CGFloat, CGFloat)] = []
        Self.run(e, finger: CGPoint(x: 1150, y: 212), Script(name: "in", steps: [(1.2, 2.9)])) { f in
            guard let z = e.zoom, z.pinching else { return }
            frames.append((f.side, e.anchorCorner(side: f.side, z: z).y + f.side))
        }
        for r in recorded {
            let near = frames.min { abs($0.0 - r.side) < abs($1.0 - r.side) }!
            XCTAssertEqual(near.1, r.bottom, accuracy: 8, "side \(r.side)")
        }
    }

    /// Zoomed in from anywhere on a page with few pictures, no empty rows stand above them: neither while
    /// the fingers rest nor after they let go. (On the way a row may be up to one small tile lower.)
    func testNoEmptyRowsAboveAFewPictures() {
        for columns in [[16, 8, 5, 3], [10, 5, 3, 2], [10, 5, 3, 1]] {
            for count in [1, 3, 7, 10, 18, 26, 40] {
                for level in 0..<columns.count - 1 {
                    for finger in [CGPoint(x: 60, y: 150), CGPoint(x: 700, y: 600), CGPoint(x: 1300, y: 300), CGPoint(x: 400, y: 900)] {
                        for to: CGFloat in [1.6, 3, 5.4] {
                            let e = Self.pad(columns, level: level, count: count), cfg = e.cfg
                            let what = "\(columns) count \(count) level \(level) finger \(finger) to \(to)"
                            var t = 0.0
                            Self.run(e, finger: finger, Script(name: "in and hold", steps: [(0.3, to), (0.7, to)])) { f in
                                t += 1.0 / 120
                                guard let top = Self.rows(f, cfg, over: 0.3).first?.y else { return XCTFail("nothing on screen: \(what)") }
                                let gap = top - cfg.insetTop
                                XCTAssertLessThan(gap, cfg.pitch(level) + 1, "t \(t): \(what)")
                                if t > 0.6 { XCTAssertLessThan(gap, 1, "t \(t): \(what)") }
                            }
                        }
                    }
                }
            }
        }
    }

    /// A fast zoom out: the larger layouts are gone with their size. As in Photos nothing of them is
    /// left above the first row or beside the page once the tiles are small.
    func testFastZoomOutLeavesNothingBehind() {
        for finger in [CGPoint(x: 700, y: 600), CGPoint(x: 1100, y: 200), CGPoint(x: 200, y: 800)] {
            for start in 1...3 {
                let e = Self.pad([16, 8, 5, 3], level: start, offset: 5000), cfg = e.cfg
                let to = cfg.side(0) / cfg.side(start) * 0.95
                var small = 0
                Self.run(e, finger: finger, Script(name: "fast out", steps: [(0.15, to)])) { f in
                    guard f.side < cfg.side(0) * 1.03 else { return }
                    small += 1
                    guard small > 8 else { return }       // (in Photos one or two frames of 60)
                    let r = Self.rows(f, cfg, over: 0.1)
                    XCTAssertEqual(r.count, 1, "rows at \(r.map(\.y)), from \(start), finger \(finger), frame \(small)")
                    XCTAssertEqual(r.first?.photos, Array(0..<10), "from \(start), finger \(finger), frame \(small)")
                }
                XCTAssertGreaterThan(small, 8)
            }
        }
    }

    /// While the fingers rest the cross-fade only goes forward: nothing flickers.
    func testCrossFadeGoesOneWay() {
        for to: CGFloat in [1.6, 2.7, 3, 5.4] {
            let e = Self.pad([16, 8, 5, 3])
            var t = 0.0, level: CGFloat = 0
            Self.run(e, finger: CGPoint(x: 700, y: 600), Script(name: "in and hold", steps: [(0.3, to), (0.7, to)])) { _ in
                t += 1.0 / 120
                guard let z = e.zoom, z.pinching, t > 0.35 else { return }
                XCTAssertGreaterThanOrEqual(z.level, level, "t \(t) to \(to)")
                level = z.level
            }
        }
    }

    /// Letting go never makes the picture jump: not at that moment, and not as it comes to rest.
    func testLettingGoMovesWithoutAJump() {
        for count in [3, 10, 40] {
            for finger in [CGPoint(x: 700, y: 600), CGPoint(x: 200, y: 180)] {
                for to: CGFloat in [1.3, 2.4, 5.4] {
                    let e = Self.pad([16, 8, 5, 3], count: count), cfg = e.cfg
                    var last: CGFloat?, step: CGFloat = 0, row = 0
                    let end = Self.run(e, finger: finger, Script(name: "in", steps: [(0.3, to), (0.2, to)])) { f in
                        guard let z = e.zoom, !z.pinching else { return }
                        let y = e.anchorCorner(side: f.side, z: z).y
                        if let last { step = max(step, abs(y - last)) }
                        last = y
                        row = (z.anchors[z.target] + z.phases[z.target]) / cfg.columns[z.target]
                    }
                    XCTAssertLessThan(step, 45, "count \(count) finger \(finger) to \(to)")
                    let y = cfg.insetTop + CGFloat(row) * cfg.pitch(end.level) - end.offset
                    XCTAssertEqual(last ?? y, y, accuracy: 1.5, "count \(count) finger \(finger) to \(to)")
                }
            }
        }
    }

    /// The fingers going down show the page as it was, and nothing more (but for the points at the right
    /// that whole-pixel tiles leave).
    func testFingersDownShowThePage() {
        for count in [3, 4, 7, 18, 26, 61] {
            for level in 0..<4 {
                for finger in [CGPoint(x: 60, y: 160), CGPoint(x: 700, y: 440), CGPoint(x: 1360, y: 900)] {
                    let e = Self.pad([16, 8, 5, 3], level: level, count: count), cfg = e.cfg
                    var rest: [Tile] = [], touched: [Tile] = []
                    e.restTiles(e.rest, into: &rest)
                    e.beginPinch(at: finger, time: 0)
                    e.zoomTiles(into: &touched)
                    let seen = touched.filter { $0.x < cfg.width - 5 && $0.x + $0.side > 0.5 && $0.y < cfg.height - 0.5 && $0.y + $0.side > 0.5 }
                    XCTAssert(seen.allSatisfy { t in rest.contains { $0.photo == t.photo && abs($0.x - t.x) < 0.5 && abs($0.y - t.y) < 0.5 } },
                              "count \(count) level \(level) finger \(finger)")
                }
            }
        }
    }

    /// What the app does when a zoom ends with a partial first row on screen (possible only
    /// when the fingers panned the starting layout down): it re-aligns to a full first row.
    static func appRealign(_ r: RestState, _ cfg: GridConfig) -> RestState {
        guard r.phase != 0, r.offset < cfg.insetTop + cfg.side(r.level) else { return r }
        return RestState(level: r.level, phase: 0, offset: min(r.offset, cfg.maxOffset(level: r.level, phase: 0)))
    }

    // MARK: - Where Photos keeps the photo under the finger

    /// In the resting layout of a level, is the anchor photo still under the finger? Photos
    /// keeps it there between two such levels: the anchor moves linearly between them.
    /// `margin` allows for the rubber band shrinking the tile around a fixed point.
    static func anchorStays(_ e: ZoomEngine, _ z: ZoomEngine.Zoom, level l: Int, margin: CGFloat) -> Bool {
        let cfg = e.cfg
        guard z.anchors[l] == z.anchor else { return false }          // top-aligned layer
        let n = cfg.columns[l], side = cfg.side(l), pitch = cfg.pitch(l)
        let row = (z.anchor + z.phases[l]) / n
        let o = cfg.insetTop + CGFloat(row) * pitch + z.rel.y * side - z.finger.y
        guard o >= 0, o <= cfg.maxOffset(level: l, phase: z.phases[l]) else { return false }   // clamped
        let x0 = CGFloat(z.cols[l]) * pitch
        // A finger exactly on a tile edge is in neither tile.
        let inY = z.rel.y * side >= 0.01 && z.rel.y * side <= side - 0.01
        return inY && z.finger.x >= x0 + margin && z.finger.x <= x0 + side - margin
    }

    /// Bracketing rest levels of a displayed side.
    static func bracket(_ s: CGFloat, _ cfg: GridConfig) -> (Int, Int) {
        if s <= cfg.side(0) { return (0, 0) }
        for l in 0..<(cfg.levels - 1) where s <= cfg.side(l + 1) { return (l, l + 1) }
        return (cfg.levels - 1, cfg.levels - 1)
    }

    /// Every level, offset, finger and gesture: wherever Photos keeps the anchor under the
    /// finger, the photo seen under the finger never changes, in any frame.
    func testPhotoUnderFingerStaysWherePhotosKeepsIt() {
        var checkedFrames = 0, gestures = 0, keptGestures = 0
        var failures: [String] = []
        for level in 0..<3 {
            for offset in Self.offsets(level: level) {
                for finger in Self.fingers {
                    for script in Self.scripts where script.drift == .zero {
                        let e = Self.engine(level: level, offset: offset)
                        guard let start = e.restIndex(at: finger) else { continue }   // finger in a gap
                        let before = e.rest
                        gestures += 1
                        var keep: [Bool] = []
                        var kept = true
                        Self.run(e, finger: finger, script) { f in
                            guard let z = e.zoom else { return }
                            if keep.isEmpty {
                                keep = (0..<e.cfg.levels).map {
                                    Self.anchorStays(e, z, level: $0, margin: $0 == 0 ? 4.5 : 0.01)
                                }
                            }
                            let (lo, hi) = Self.bracket(f.side, e.cfg)
                            guard keep[lo] && keep[hi] else { kept = false; return }
                            checkedFrames += 1
                            let under = Self.photoUnder(f.finger, f.tiles)
                            if under != start, failures.count < 20 {
                                failures.append("level \(level) offset \(before.offset) finger \(finger) "
                                    + "\(script.name) t=\(f.time) side=\(f.side): under \(String(describing: under)), "
                                    + "anchor \(start)")
                            }
                        }
                        if kept { keptGestures += 1 }
                    }
                }
            }
        }
        print("photo under finger: \(gestures) gestures, \(keptGestures) entirely in Photos' keep region, "
              + "\(checkedFrames) frames checked")
        XCTAssertGreaterThan(checkedFrames, 100_000)
        XCTAssert(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// 3 ↔ 1 columns: the anchor's column is fixed at 3 columns and fills the width at 1, so the
    /// photo under the finger never changes, wherever the finger is (away from top/bottom clamps).
    func testThreeAndOneColumnsAlwaysKeepThePhoto() {
        let cfg = photosConfig(count: Self.count)
        var checked = 0
        for offset: CGFloat in [1500, 3000, 5000] {
            for finger in Self.fingers {
                for script in Self.scripts where ["in one step", "in-out", "fling in", "in to cap", "slow in"].contains(script.name) {
                    let e = Self.engine(level: 1, offset: offset)
                    guard let start = e.restIndex(at: finger) else { continue }
                    Self.run(e, finger: finger, script) { f in
                        guard f.side >= cfg.side(1) else { return }
                        checked += 1
                        XCTAssertEqual(Self.photoUnder(f.finger, f.tiles), start,
                                       "finger \(finger) offset \(offset) \(script.name) side \(f.side)")
                    }
                }
            }
        }
        XCTAssertGreaterThan(checked, 10_000)
    }

    /// The anchor point stays at the finger's height in every frame unless a level is clamped
    /// at the top or bottom of the content, including when the fingers pan during the pinch.
    func testAnchorFollowsFingerVertically() {
        var checked = 0
        for level in 0..<3 {
            for offset in Self.offsets(level: level) {
                for finger in Self.fingers where Int(finger.x) % 3 == 0 {
                    for script in Self.scripts {
                        let e = Self.engine(level: level, offset: offset)
                        guard e.restIndex(at: finger) != nil else { continue }
                        Self.run(e, finger: finger, script) { f in
                            guard let z = e.zoom else { return }
                            let (lo, hi) = Self.bracket(f.side, e.cfg)
                            func free(_ l: Int) -> Bool {
                                let n = e.cfg.columns[l]
                                let row = (z.anchors[l] + z.phases[l]) / n
                                let o = e.cfg.insetTop + CGFloat(row) * e.cfg.pitch(l) + z.rel.y * e.cfg.side(l) - z.finger.y
                                return o >= 0 && o <= e.cfg.maxOffset(level: l, phase: z.phases[l])
                            }
                            guard free(lo), free(hi), z.anchors[lo] == z.anchor, z.anchors[hi] == z.anchor else { return }
                            guard let t = f.tiles.first(where: { $0.index == z.anchor && abs($0.y + z.rel.y * $0.side - z.finger.y) < 200 })
                            else { return XCTFail("anchor tile missing: \(script.name)") }
                            checked += 1
                            XCTAssertEqual(t.y + z.rel.y * t.side, z.finger.y, accuracy: 0.01,
                                           "level \(level) offset \(offset) finger \(finger) \(script.name)")
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(checked, 50_000)
    }

    /// A gesture that ends at the column count it started from restores the exact layout.
    func testRoundTripRestoresLayout() {
        let roundTrips = Self.scripts.filter { ["in-out", "out-in", "in small", "out small"].contains($0.name) }
        for level in 0..<3 {
            for offset in Self.offsets(level: level) {
                for finger in Self.fingers {
                    for script in roundTrips {
                        let e = Self.engine(level: level, offset: offset)
                        guard e.restIndex(at: finger) != nil else { continue }
                        let before = e.rest
                        let after = Self.run(e, finger: finger, script) { _ in }
                        guard after.level == before.level else { continue }   // "small" may latch at 1 col
                        XCTAssertEqual(after.phase, before.phase, "\(script.name) level \(level) finger \(finger)")
                        XCTAssertEqual(after.offset, before.offset, accuracy: 0.01,
                                       "\(script.name) level \(level) offset \(offset) finger \(finger)")
                    }
                }
            }
        }
    }

    // MARK: - First row

    static func assertFullFirstRow(_ r: RestState, _ cfg: GridConfig, _ what: @autoclosure () -> String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssert(r.offset >= -0.001 && r.offset <= cfg.maxOffset(level: r.level, phase: r.phase) + 0.001,
                  "offset out of range: \(r) \(what())", file: file, line: line)
        if r.offset < cfg.insetTop + cfg.side(r.level) {
            XCTAssertEqual(r.phase, 0, "partial first row on screen: \(r) \(what())", file: file, line: line)
        }
    }

    /// After any gesture from any start, a visible first row is a full row.
    func testNoPartialFirstRowAfterAnyZoom() {
        for level in 0..<3 {
            for offset in Self.offsets(level: level) {
                for finger in Self.fingers {
                    for script in Self.scripts {
                        let e = Self.engine(level: level, offset: offset)
                        var r = Self.run(e, finger: finger, script) { _ in }
                        if script.drift != .zero { r = Self.appRealign(r, e.cfg) }
                        Self.assertFullFirstRow(r, e.cfg, "level \(level) offset \(offset) finger \(finger) \(script.name)")
                    }
                }
            }
        }
    }

    /// Long random sequences of zooms near the top (the reported "empty slots in the top row"),
    /// with occasional scrolls, small libraries included.
    func testRepeatedZoomsNearTop() {
        var rng = SplitMix(seed: 0x5EED)
        for count in [206, 7, 13, 26, 40, 61] {
            let e = Self.engine(level: 1, offset: 0, count: count)
            var t = 0.0
            for k in 0..<1500 {
                let finger = CGPoint(x: CGFloat(rng.next(in: 2...400)), y: CGFloat(rng.next(in: 140...780)))
                let script = Self.scripts[Int(rng.next(in: 0...Double(Self.scripts.count) - 0.001))]
                var r = Self.run(e, finger: finger, script, start: t) { _ in }
                if script.drift != .zero { r = Self.appRealign(r, e.cfg); e.rest = r }
                t += 10
                Self.assertFullFirstRow(r, e.cfg, "count \(count) step \(k) finger \(finger) \(script.name)")
                if k % 7 == 3 {
                    // A scroll somewhere near the top; the app realigns before the top shows.
                    let cfg = e.cfg
                    var s = e.rest
                    s.offset = clampf(CGFloat(rng.next(in: 0...900)), 0, cfg.maxOffset(level: s.level, phase: s.phase))
                    if s.offset < cfg.insetTop + 3 * cfg.pitch(s.level) && s.phase != 0 {
                        s.offset = min(s.offset, cfg.maxOffset(level: s.level, phase: 0)); s.phase = 0
                    }
                    e.rest = s
                }
            }
        }
    }

    /// What stands above the pictures goes by `offsetNow`: it neither jumps when a zoom begins nor when it ends.
    func testHeaderMovesWithoutAJump() {
        for level in 0..<Self.engine(level: 0, offset: 0).cfg.levels {
            for offset in [CGFloat(0), 40, 300, 4000] {
                for to in [0.45, 0.7, 1.5, 2.4] {
                    let e = Self.engine(level: level, offset: offset), finger = CGPoint(x: 200, y: 420)
                    let before = e.rest.offset
                    e.hasHeader = true
                    var t = 0.0
                    e.beginPinch(at: finger, time: t)
                    XCTAssertEqual(e.offsetNow, before, accuracy: 0.5, "level \(level) offset \(offset)")
                    for k in 1...20 {
                        t += 1.0 / 120
                        e.pinchChanged(scale: 1 + (to - 1) * Double(k) / 20, finger: finger)
                        _ = e.tick(time: t)
                        XCTAssertEqual(e.offsetNow, before, "it stays while the fingers are down")
                    }
                    e.release(velocity: 0, scale: to)
                    var last = e.offsetNow, r: RestState?
                    for _ in 0..<1200 where r == nil { last = e.offsetNow; t += 1.0 / 120; r = e.tick(time: t) }
                    guard let end = r?.offset else { XCTFail("does not settle"); continue }
                    if min(end, last) < e.cfg.insetTop { XCTAssertEqual(end, last, accuracy: 2, "level \(level) offset \(offset) scale \(to)") }
                }
            }
        }
    }

    /// Several pinches started while the previous one is still settling (regrab).
    func testRegrabDuringSettle() {
        for finger in Self.fingers where Int(finger.y) % 2 == 0 {
            let e = Self.engine(level: 0, offset: 2000)
            guard let start = e.restIndex(at: finger) else { continue }
            var t = 0.0
            // Release mid-transition and grab again before it settles, three times.
            for k in 0..<3 {
                e.beginPinch(at: finger, time: t)
                for i in 1...20 {
                    t += 1.0 / 120
                    e.pinchChanged(scale: pow(k % 2 == 0 ? 1.6 : 0.7, CGFloat(i) / 20), finger: finger)
                    _ = e.tick(time: t)
                }
                e.release(velocity: 0, scale: 1)
                for _ in 0..<6 { t += 1.0 / 120; _ = e.tick(time: t) }
                XCTAssert(e.isZooming)
            }
            var r: RestState?
            for _ in 0..<1200 where r == nil { t += 1.0 / 120; r = e.tick(time: t) }
            XCTAssertNotNil(r)
            if let r { Self.assertFullFirstRow(r, e.cfg, "regrab finger \(finger)") }
            // The regrabs keep the picture still at the moment of the grab, so the anchor is unchanged.
            var tiles: [Tile] = []
            e.restTiles(e.rest, into: &tiles)
            XCTAssertTrue(tiles.contains { $0.photo == start }, "anchor scrolled away: finger \(finger)")
        }
    }
}

/// Small deterministic generator for the randomized tests.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func next(in r: ClosedRange<Double>) -> Double {
        r.lowerBound + Double(next() >> 11) / Double(1 << 53) * (r.upperBound - r.lowerBound)
    }
}
