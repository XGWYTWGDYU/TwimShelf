import MetalKit
import XCTest

/// Media in filmstrips: where they lie, how they zoom, what is drawn.
final class FilmstripTests: XCTestCase {
    private struct Random { var g: SplitMix; mutating func pick(_ r: ClosedRange<Int>) -> Int { r.lowerBound + Int(g.next() % UInt64(r.count)) } }

    static func tiles(_ posts: [Int]) -> [ZoomGridTile] {
        posts.enumerated().flatMap { p, n in (0..<n).map { ZoomGridTile(item: FeedItem(mediaId: "\(p)-\($0)", postId: "p\(p)", ordinal: $0, kind: .photo), count: 1, post: ("p\(p)", $0, n)) } }
    }

    static func scene(_ posts: [Int], level: Int = 2, width: CGFloat = 402, scale: CGFloat = 3) -> GridScene {
        var cfg = GridConfig(width: width, height: 874, scale: scale, insetTop: 100, insetBottom: 90, count: 0, columns: [10, 5, 3, 1])
        cfg.strips = true
        let s = GridScene(cfg: cfg, level: level)
        s.setTiles(tiles(posts))
        return s
    }

    private static func posts(_ r: inout Random, _ n: Int) -> [Int] { (0..<n).map { _ in r.pick(0...1) == 0 ? 1 : r.pick(2...9) } }

    /// The rows of the drawing the layout was made from: six to a row, whatever posts begin and end there.
    func testRowsAreFullAndTheirMediaAsLargeAsTheRoomAllows() {
        var r = Random(g: SplitMix(seed: 7))
        for round in 0..<60 {
            let posts = Self.posts(&r, 40), starts = posts.flatMap { n in (0..<n).map { $0 == 0 } }
            let n = [1, 3, 5, 10][round % 4], phase = r.pick(0...n - 1), cell = CGFloat(r.pick(38...400)), s = FilmstripSizes(cell: cell)
            let l = FilmstripLayout(begun: FilmstripLayout.count(starts), columns: n, phase: phase)
            var y: CGFloat = 0
            for row in 0..<l.rows {
                let on = l.items(row: row), f = on.map { l.frame($0, cell: cell, s) }
                XCTAssertEqual(l.top(row: row, cell: cell, s), y, accuracy: 0.001, "rows follow each other")
                for (k, i) in on.enumerated() {
                    XCTAssertEqual(l.place(of: i).row, row)
                    XCTAssertEqual(f[k].minY, y + s.edge, accuracy: 0.001)
                    XCTAssertEqual(f[k].width, f[0].width, accuracy: 0.001)
                    if k > 0 { XCTAssertEqual(f[k].minX - f[k - 1].maxX, starts[i] ? 2 * s.edge + s.between : s.inside, accuracy: 0.001) }
                }
                if on.lowerBound + phase == row * n { XCTAssertEqual(f[0].minX, starts[on.lowerBound] ? s.margin + s.edge : 0, accuracy: 0.001) }
                if on.upperBound + phase == row * n + n - 1 {
                    let ends = on.upperBound == starts.count - 1 || starts[on.upperBound + 1]
                    XCTAssertEqual(f.last!.maxX, CGFloat(n) * cell - (ends ? s.margin + s.edge : 0), accuracy: 0.001, "to the right edge")
                }
                y += f[0].height + 2 * s.edge + s.rows
            }
            XCTAssertEqual(l.height(cell: cell, s), y - s.rows, accuracy: 0.001)
            for _ in 0..<20 {
                let i = r.pick(0...starts.count - 1), f = l.frame(i, cell: cell, s)
                XCTAssertEqual(l.nearest(CGPoint(x: f.midX, y: f.midY), cell: cell, s), i)
            }
        }
    }

    func testStripsAndTabs() {
        let s = Self.scene([2, 5, 1, 3])
        var t: [Tile] = []
        s.frame(at: 0, into: &t)
        let p = s.picture
        XCTAssertEqual(p.layers.count, 1)
        // 0 0 1 | 1 1 1 | 1 2 3 | 3 3
        XCTAssertEqual(p.frames.map(\.openLeft), [false, false, true, true, false, false, true])
        XCTAssertEqual(p.frames.map(\.openRight), [false, true, true, false, false, true, false])
        XCTAssertEqual(p.tabs.map(\.count), [2, 5, 3], "none for a post of one")
        XCTAssertEqual(p.tabs.map(\.index), [0, 2, 8])
        XCTAssertEqual(Set(p.frames[1...3].map(\.color)).count, 1, "one colour for a post")
        XCTAssertEqual(p.frames[2].rect.minX, 0); XCTAssertEqual(p.frames[2].rect.maxX, 402, accuracy: 0.001)
        for (a, b) in zip(p.frames, p.frames.dropFirst()) where a.rect.minY == b.rect.minY { XCTAssertNotEqual(a.color, b.color) }
        // a tap on a tab is one on its post's first media
        let tab = p.tabs[2].rect
        XCTAssertEqual(s.engine.restIndex(at: CGPoint(x: tab.midX, y: tab.minY + 1)), 8)
        XCTAssertNil(s.engine.restIndex(at: CGPoint(x: p.frames[0].rect.maxX + 5, y: p.frames[0].rect.midY)), "between two strips")
    }

    /// In a zoom every layout holds the media under the fingers at the same point of it, and frames,
    /// tabs and media keep together.
    func testZoomingKeepsStripsTogetherAndMovesSmoothly() {
        var r = Random(g: SplitMix(seed: 11))
        for round in 0..<40 {
            let s = Self.scene(Self.posts(&r, 160), level: r.pick(0...3)), e = s.engine
            e.rest.offset = CGFloat(r.pick(0...1000)) / 1000 * e.maxOffset(level: e.rest.level, phase: 0)
            e.smooths = true
            let finger = CGPoint(x: CGFloat(r.pick(10...390)), y: CGFloat(r.pick(120...760)))
            var t: [Tile] = [], time = 0.0
            s.frame(at: time, into: &t)
            // where the media under the fingers is, in each layout
            func places() -> [Int: Tile] {
                Dictionary(uniqueKeysWithValues: s.picture.layers.compactMap { l in t[l.tiles].first { $0.photo == under }.map { (Int(((l.x1 - l.x0) / s.picture.sizes.cell).rounded()), $0) } })
            }
            let under = e.items[e.strips!.layout(columns: e.cfg.columns[e.rest.level], phase: 0).nearest(CGPoint(x: finger.x, y: finger.y - e.cfg.insetTop + e.rest.offset), cell: e.cfg.side(e.rest.level), FilmstripSizes(cell: e.cfg.side(e.rest.level)))]
            var last = places()
            e.beginPinch(at: finger, time: time)
            let step = round % 2 == 0 ? 1.02 : 0.98
            var frames = 0
            while s.isAnimating, frames < 400 {
                frames += 1; time += 1.0 / 120
                if frames < 60 { e.pinchChanged(scale: pow(step, CGFloat(frames)), finger: finger) }
                if frames == 60 { e.release(velocity: 0, scale: pow(step, 60)) }
                s.frame(at: time, into: &t)
                let p = s.picture
                XCTAssertLessThanOrEqual(p.layers.dropFirst().count { $0.alpha < 1 }, 1, "one layout fades at a time")
                XCTAssertEqual(p.layers.first?.alpha, 1, "there is always a whole one under it")
                XCTAssertGreaterThanOrEqual(p.layers.map(\.x1).max()!, min(402, 10 * e.info().side) - 0.5)
                for l in p.layers {
                    // each media in exactly one frame, clear of its line
                    for tile in t[l.tiles] {
                        let on = p.frames[l.frames].filter { $0.rect.insetBy(dx: -0.01, dy: 0).contains(CGRect(x: tile.x, y: tile.y, width: tile.side, height: tile.side)) }
                        XCTAssertEqual(on.count, 1)
                    }
                    for tab in p.tabs[l.tabs] { XCTAssertTrue(p.frames[l.frames].contains { !$0.openLeft && $0.color == tab.color && $0.rect.intersects(tab.rect) }) }
                }
                // the media under the fingers does not jump, from one frame to the next, also at the end
                let here = places()
                for (n, b) in here { guard let a = last[n] else { continue }
                    let was = CGPoint(x: a.x + a.side / 2, y: a.y + a.side / 2), now = CGPoint(x: b.x + b.side / 2, y: b.y + b.side / 2)
                    XCTAssertLessThan(hypot(was.x - now.x, was.y - now.y), 40, "round \(round), frame \(frames)")
                }
                last = here
            }
            XCTAssertFalse(e.isZooming, "it comes to rest")
            XCTAssertLessThanOrEqual(e.rest.offset, e.maxOffset(level: e.rest.level, phase: e.rest.phase) + 0.01)
        }
    }

    func testTheEndOfAZoomIsWhereItRests() {
        let s = Self.scene([3, 1, 1, 4, 2, 7, 1, 1, 1, 12, 2, 2, 5, 1, 9, 1, 30, 2]), e = s.engine
        e.rest.offset = 700
        e.beginPinch(at: CGPoint(x: 200, y: 400), time: 0)
        var t: [Tile] = [], before: [Tile] = [], time = 0.0
        for k in 1...30 { time += 1.0 / 120; e.pinchChanged(scale: pow(0.985, CGFloat(k)), finger: CGPoint(x: 200, y: 400)); s.frame(at: time, into: &t) }
        e.release(velocity: 0, scale: 0.6)
        while e.isZooming { before = s.picture.layers.last.map { Array(t[$0.tiles]) } ?? []; time += 1.0 / 120; s.frame(at: time, into: &t) }
        let now = Dictionary(uniqueKeysWithValues: s.picture.layers.last.map { t[$0.tiles].map { ($0.photo, $0) } } ?? [])
        XCTAssertGreaterThan(before.count, 10)
        for a in before { if let b = now[a.photo] { XCTAssertEqual(a.x, b.x, accuracy: 1); XCTAssertEqual(a.y, b.y, accuracy: 2); XCTAssertEqual(a.side, b.side, accuracy: 1) } }
    }

    /// The media on screen stay where they are when others go, and a post keeps its colour.
    func testRemoving() {
        let posts = [3, 1, 1, 4, 2, 7, 1, 1, 1, 12, 2, 2, 5, 1, 9, 1, 30, 2], s = Self.scene(posts), e = s.engine
        e.rest.offset = 700
        var t: [Tile] = []
        s.frame(at: 0, into: &t)
        let color = s.picture.frames.last!.color, id = s.tile(key: t.last!.photo)!.post!.id
        let first = t.first { $0.y + $0.side > 100 }!, second = s.tile(key: t[4].photo)!.item.mediaId
        let gone: Set = ["0-0", "4-1", second]
        s.setTiles(Self.tiles(posts).filter { !gone.contains($0.item.mediaId) })
        XCTAssertTrue(s.isAnimating)
        let start = CACurrentMediaTime()
        s.frame(at: start + 0.1, into: &t)
        XCTAssertEqual(s.picture.layers.count, 2, "the old one goes on under the new one")
        s.frame(at: start + 1, into: &t)
        XCTAssertFalse(s.isAnimating)
        XCTAssertEqual(s.picture.layers.count, 1)
        XCTAssertEqual(t.first { $0.photo == first.photo }!.y, first.y, accuracy: 0.01)
        let i = t.first { s.tile(key: $0.photo)!.post!.id == id }!.index
        XCTAssertEqual(e.strips!.colors[i], color)
        XCTAssertFalse(t.contains { s.tile(key: $0.photo)?.item.mediaId == second && s.tiles.contains { $0.item.mediaId == second } })
    }

    /// Opened on the first media of a post, turned to the third, closed: it goes to the third's own place.
    func testEveryMediaHasItsOwnPlace() {
        let s = Self.scene([1, 3, 1]), r = s.engine.rest
        let frames = (0..<5).map { s.engine.restFrame($0, r) }
        XCTAssertEqual(Set(frames.map { "\($0)" }).count, 5)
        XCTAssertEqual(s.tiles[3].item.mediaId, "1-2")
        XCTAssertEqual(s.engine.restIndex(at: CGPoint(x: frames[3].midX, y: frames[3].midY)), 3)
        s.engine.hidden = [s.engine.items[3]]
        var t: [Tile] = []
        s.frame(at: 0, into: &t)
        XCTAssertEqual(t.map(\.index), [0, 1, 2, 4])
        XCTAssertEqual(s.picture.frames.count, 4, "its frame stays")
    }

    /// Tabs are there or not, never half, on the pages of the devices at rest.
    func testTabsAreNotFaintAtRest() {
        for (width, columns) in [(375, [10, 5, 3, 1]), (402, [10, 5, 3, 1]), (440, [10, 5, 3, 1]), (834, [16, 8, 5, 3]), (1024, [16, 8, 5, 3])] as [(CGFloat, [Int])] {
            for n in columns { let a = FilmstripSizes(cell: width / CGFloat(n)).tabAlpha; XCTAssertTrue(a == 0 || a == 1, "\(width) / \(n)") }
        }
    }

    func testTheTopRowIsFull() {
        let s = Self.scene(Array(repeating: 2, count: 200)), e = s.engine
        e.rest.phase = 2; e.rest.offset = 900
        s.realignBeforeTopShows()
        XCTAssertEqual(e.rest.phase, 2)
        e.rest.offset = 200
        s.realignBeforeTopShows()
        XCTAssertEqual(e.rest.phase, 0)
        var t: [Tile] = []
        s.frame(at: CACurrentMediaTime() + 1, into: &t)
        XCTAssertEqual(e.contentFrame(0, level: 2, phase: 0).minX, FilmstripSizes(cell: 134).margin + FilmstripSizes(cell: 134).edge)
    }

    func testManyMedia() {
        let s = Self.scene(Array(repeating: 3, count: 20_000)), e = s.engine
        e.rest.offset = e.maxOffset(level: 2, phase: 0) / 2
        let a = CACurrentMediaTime()
        e.beginPinch(at: CGPoint(x: 200, y: 400), time: 0)
        var t: [Tile] = []
        for k in 1...120 { e.pinchChanged(scale: pow(0.99, CGFloat(k)), finger: CGPoint(x: 200, y: 400)); s.frame(at: Double(k) / 120, into: &t) }
        XCTAssertLessThan((CACurrentMediaTime() - a) / 120, 0.002, "a frame of 60 000 media")
    }

    // MARK: What is drawn

    @MainActor func testPictures() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no graphics chip") }
        let v = MTKView(frame: CGRect(x: 0, y: 0, width: 10, height: 10), device: device)
        v.colorPixelFormat = .bgra8Unorm
        let g = try XCTUnwrap(GridRenderer(view: v, budgetMB: 10))
        let colours = ["#9fb6c9", "#d9b99b", "#a8bf9c", "#bfa8bd", "#ddd2b2", "#8d9ba3", "#c99a92"]
        func picture(_ s: GridScene, _ t: [Tile], _ name: String) throws -> (Int, Int) -> [Int] {
            let i = try XCTUnwrap(g.snapshot(t, picture: s.picture, size: CGSize(width: 402, height: 874), scale: 3, background: MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1)) { (FeedItem(mediaId: colours[$0 * 3 % 7], kind: .photo), 1, false, false) })
            if let dir = ProcessInfo.processInfo.environment["TL_PICTURES"] {
                let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(dir)/\(name).png") as CFURL, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(d, i, nil); CGImageDestinationFinalize(d)
            }
            let bytes = [UInt8](i.dataProvider!.data! as Data), w = i.width
            return { x, y in let o = (y * w + x) * 4; return [Int(bytes[o + 2]), Int(bytes[o + 1]), Int(bytes[o])] }
        }
        let s = Self.scene([2, 4, 1, 3, 1, 2, 1, 4, 1, 1, 3, 2, 1, 2, 1, 6, 14, 1, 3, 2, 2, 5, 1, 1, 9, 2, 1, 4, 4, 1, 1, 8, 2, 3, 6, 1, 2, 11])
        var t: [Tile] = []
        s.frame(at: 0, into: &t)
        let at = try picture(s, t, "rest-3"), z = s.picture.sizes
        func dot(_ x: CGFloat, _ y: CGFloat) -> [Int] { at(Int(x * 3), Int(y * 3)) }
        for f in s.picture.frames where f.rect.maxY < 870 && f.rect.minY > 0 {
            let c = FilmstripRenderer.colors[f.color] * 255, want = [Int(c.x.rounded()), Int(c.y.rounded()), Int(c.z.rounded())]
            XCTAssertEqual(dot(f.rect.midX, f.rect.maxY - 1), want, "below the media")
            XCTAssertEqual(dot(f.rect.midX, f.rect.maxY - z.edge + 1), want, "up to them")
            if f.rect.maxX < 400 { XCTAssertEqual(dot(f.rect.maxX - 1, f.rect.midY), want, "beside them") }
            if f.openRight { XCTAssertNotEqual(dot(f.rect.maxX - 1, f.rect.midY), want, "open on the right") }
            if f.openLeft { XCTAssertNotEqual(dot(f.rect.minX + 1, f.rect.midY), want, "open on the left") }
            // between two media of the strip
            let on = t.filter { f.rect.contains(CGPoint(x: $0.x + $0.side / 2, y: $0.y + $0.side / 2)) }
            for a in on where a.x + a.side + z.inside < f.rect.maxX - z.edge { XCTAssertEqual(dot(a.x + a.side + z.inside / 2, a.y + a.side / 2), want, "between them") }
            // nothing on a tray is of the page's colour (white, lighter than each media here)
            var light = 0
            for y in Int(f.rect.minY * 3) + 2..<Int(f.rect.maxY * 3) - 2 {
                for x in Int(f.rect.minX * 3) + 2..<Int(f.rect.maxX * 3) - 2 {
                    let p = CGPoint(x: CGFloat(x) / 3, y: CGFloat(y) / 3), r = z.frameRadius
                    let corner = min(p.x - f.rect.minX, f.rect.maxX - p.x) < r && min(p.y - f.rect.minY, f.rect.maxY - p.y) < r
                    if corner || s.picture.tabs.contains(where: { $0.rect.insetBy(dx: -1, dy: -1).contains(p) }) { continue }
                    let c = at(x, y)
                    if (0..<3).contains(where: { c[$0] > max(want[$0], [221, 210, 201][$0]) + 2 }) { light += 1 }
                }
            }
            XCTAssertEqual(light, 0, "the page shows through a tray")
        }
        for (level, name) in [(0, "rest-10"), (1, "rest-5"), (3, "rest-1")] {
            let s = Self.scene(s.tiles.reduce(into: [String: Int]()) { $0[$1.post!.id] = $1.post!.count }.sorted { Int($0.key.dropFirst())! < Int($1.key.dropFirst())! }.map(\.value), level: level)
            s.frame(at: 0, into: &t)
            _ = try picture(s, t, name)
        }
        // through all levels, large and back to small
        let e = s.engine
        e.beginPinch(at: CGPoint(x: 210, y: 420), time: 0)
        for k in 1...100 {
            e.pinchChanged(scale: pow(0.985, CGFloat(k)), finger: CGPoint(x: 210, y: 420))
            s.frame(at: Double(k) / 60, into: &t)
            if k % 8 == 0, s.picture.layers.count > 1 || k % 16 == 0 { _ = try picture(s, t, String(format: "zoom-%03d", k)) }
        }
    }
}
