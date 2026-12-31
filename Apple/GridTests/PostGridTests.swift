import XCTest

/// The two layouts of a grid that keep posts together.
final class PostGridTests: XCTestCase {
    private func random(_ n: Int, seed: UInt64, singles: Bool = true) -> [Int] {
        var g = SplitMix(seed: seed)
        return (0..<n).map { _ in singles && g.next() % 2 == 0 ? 1 : Int(g.next() % 9) + (singles ? 1 : 2) }
    }

    /// The drawing the layout was made from: five in a row, a post of five with its first one large.
    func testTheDrawing() {
        let b = Bento.pack(counts: [5, 2, 1, 1, 3], columns: 5)
        XCTAssertEqual(b[0].span, .init(x: 0, y: 0, w: 3, h: 2))
        XCTAssertEqual(b[0].tiles, [.init(x: 0, y: 0, w: 2, h: 2), .init(x: 2, y: 0, w: 1, h: 1), .init(x: 2, y: 1, w: 1, h: 1)])
        XCTAssertEqual(b[1].span, .init(x: 3, y: 0, w: 2, h: 1))
        XCTAssertEqual([b[2].span, b[3].span], [.init(x: 3, y: 1, w: 1, h: 1), .init(x: 4, y: 1, w: 1, h: 1)])
        XCTAssertEqual(b[4].span, .init(x: 0, y: 2, w: 2, h: 2))
        XCTAssertEqual(b[4].tiles[0], .init(x: 0, y: 0, w: 1, h: 2))
        let g = PostGrid(.bento, counts: [5, 2, 1], width: 402)
        XCTAssertEqual(g.tiles.map(\.more), [0, 0, 2, 0, 0, 0], "three of the five, and two more")
        XCTAssertNil(g.blocks[2].tray, "none under a single media")
    }

    func testBlocksFillThePageWithoutOverlapping() {
        for seed in 0..<40 as Range<UInt64> {
            let columns = [5, 7, 8, 12][Int(seed % 4)], counts = random(200, seed: seed, singles: seed % 3 != 0)
            let b = Bento.pack(counts: counts, columns: columns)
            let rows = b.map { $0.span.y + $0.span.h }.max()!
            var on = Array(repeating: Array(repeating: 0, count: columns), count: rows)
            for (i, k) in b.enumerated() {
                XCTAssertEqual(k.tiles.count, counts[i] > 4 ? 3 : counts[i])
                XCTAssertEqual(k.tiles.reduce(0) { $0 + $1.w * $1.h }, k.span.w * k.span.h, "a block is full")
                for t in k.tiles { for y in 0..<t.h { for x in 0..<t.w { on[k.span.y + t.y + y][k.span.x + t.x + x] += 1 } } }
            }
            XCTAssertFalse(on.joined().contains { $0 > 1 }, "no two on one place")
            let holes = on.dropLast(2).joined().filter { $0 == 0 }.count
            XCTAssertLessThan(Double(holes), 0.02 * Double(rows * columns), "seed \(seed)")
            // near their order
            for i in 1..<b.count { XCTAssertGreaterThan(b[i].span.y - b[..<i].map(\.span.y).max()!, -8) }
        }
    }

    func testTraysAreClearOfEachOtherAndOfOtherColours() {
        for seed in 0..<10 as Range<UInt64> {
            let g = PostGrid(.bento, counts: random(120, seed: seed), width: 402)
            for (i, a) in g.blocks.enumerated() {
                XCTAssertGreaterThanOrEqual(a.rect.minX, 0); XCTAssertLessThanOrEqual(a.rect.maxX, 402); XCTAssertLessThanOrEqual(a.rect.maxY, g.height)
                for t in g.tiles[a.tiles] { XCTAssertTrue(a.rect.insetBy(dx: -0.01, dy: -0.01).contains(t.rect)) }
                // on a tray the media are closer to each other than to those of another post
                let on = g.tiles[a.tiles]
                for t in on { for u in on where t != u { XCTAssertFalse(t.rect.insetBy(dx: 0.01, dy: 0.01).intersects(u.rect)) } }
                for t in on where on.count > 1 { XCTAssertTrue(on.contains { $0 != t && $0.rect.insetBy(dx: -PostGrid.inside - 0.01, dy: -PostGrid.inside - 0.01).intersects(t.rect) }) }
                for b in g.blocks[(i + 1)...] {
                    XCTAssertFalse(a.rect.insetBy(dx: 0.01 - PostGrid.blockGap, dy: 0.01 - PostGrid.blockGap).intersects(b.rect), "well apart")
                }
            }
        }
    }

    func testTitled() {
        let g = PostGrid(.titled, counts: [2, 7, 1], width: 402)
        XCTAssertEqual(g.tiles.count, 10, "every media")
        XCTAssertEqual(g.blocks.map { $0.title!.minY }, g.blocks.map(\.rect.minY))
        for b in g.blocks { for t in g.tiles[b.tiles] { XCTAssertGreaterThanOrEqual(t.rect.minY, b.title!.maxY) } }
        XCTAssertEqual(g.tiles[2].rect.minX, g.tiles[0].rect.minX, "a post begins a row")
        XCTAssertEqual(g.tiles[7].rect.minX, g.tiles[2].rect.minX, "the sixth is in a second row")
        XCTAssertEqual(g.tiles[6].rect.maxX, 402 - PostGrid.margin, accuracy: 0.001)
        XCTAssertGreaterThan(g.blocks[1].rect.minY, g.blocks[0].rect.maxY)
    }

    /// What a screen shows is found as by looking through all of it, also in a very long list.
    func testFindingWhatIsOnScreen() {
        for style in [PostGrid.Style.bento, .titled] {
            let g = PostGrid(style, counts: random(3000, seed: 3) + [900, 2, 1], width: 834)
            for y in stride(from: -900, to: g.height + 900, by: 1371) {
                let r = CGRect(x: 0, y: y, width: 834, height: 1200)
                XCTAssertEqual(g.blocks(in: r), g.blocks.indices.filter { g.blocks[$0].rect.intersects(r) })
            }
        }
        XCTAssertEqual(PostGrid(.bento, counts: [], width: 402).blocks(in: CGRect(x: 0, y: 0, width: 9, height: 9)), [])
        XCTAssertEqual(PostGrid(.titled, counts: [], width: 402).height, 0)
        let start = Date()
        _ = PostGrid(.bento, counts: random(20_000, seed: 5), width: 402)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.25)
    }
}
