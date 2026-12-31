import CoreGraphics

/// Two layouts of a media grid that keep a post together (iOS, 关于). Neither zooms.
///  * bento: a post is a block on a coloured tray, with its first media large. The media of a post lie
///    close together on the tray, the blocks well apart.
///    One of more than four media
///    shows three, and the last of them the number of the rest.
///  * titled: a post has a line with its author and date, and all its media in rows below it.
struct PostGrid {
    enum Style { case bento, titled }

    struct Tile: Equatable {
        var rect: CGRect
        /// Its post, its place there, and how many more media of the post it stands for.
        var post: Int, index: Int, more = 0
    }
    /// A post. `rect` is all it takes, of a bento block the tray.
    struct Block {
        var rect: CGRect
        var tiles: Range<Int>
        var title: CGRect?
        /// The colour of its tray; none under a single media.
        var tray: Int?
    }

    static let gap: CGFloat = 8, margin: CGFloat = 8
    /// In bento: between two blocks, from the edge of a tray to its media, and between those.
    static let blockGap: CGFloat = 12, trayEdge: CGFloat = 5, inside: CGFloat = 4
    static let titleHeight: CGFloat = 32, between: CGFloat = 12
    static let trayColors = 6

    private(set) var tiles: [Tile] = []
    private(set) var blocks: [Block] = []
    private(set) var height: CGFloat = 0
    /// The blocks that touch each stretch of the page, so that a long list is not searched for a screen.
    private var near: [[Int]] = []
    private static let stretch: CGFloat = 800

    static func columns(_ style: Style, width: CGFloat) -> Int {
        switch style {
        case .bento: width < 500 ? 4 : max(5, Int((width / 135).rounded()))
        case .titled: width < 500 ? 5 : max(5, Int((width / 110).rounded()))
        }
    }

    init() {}

    /// `counts`: the number of media of each post, in order.
    init(_ style: Style, counts: [Int], width: CGFloat) {
        let n = Self.columns(style, width: width), g = style == .bento ? Self.blockGap : Self.gap
        let cell = max(1, (width - 2 * Self.margin - CGFloat(n - 1) * g) / CGFloat(n)), pitch = cell + g
        switch style {
        case .bento:
            for (p, b) in Bento.pack(counts: counts, columns: n).enumerated() {
                let r = CGRect(x: Self.margin + CGFloat(b.span.x) * pitch, y: CGFloat(b.span.y) * pitch, width: CGFloat(b.span.w) * pitch - g, height: CGFloat(b.span.h) * pitch - g)
                let first = tiles.count, alone = counts[p] == 1
                // a media alone takes its whole block; those of a post share what the tray leaves
                let room = alone ? r : r.insetBy(dx: Self.trayEdge, dy: Self.trayEdge)
                let w = (room.width + Self.inside) / CGFloat(b.span.w), h = (room.height + Self.inside) / CGFloat(b.span.h)
                for (i, s) in b.tiles.enumerated() {
                    let at = alone ? r : CGRect(x: room.minX + CGFloat(s.x) * w, y: room.minY + CGFloat(s.y) * h, width: CGFloat(s.w) * w - Self.inside, height: CGFloat(s.h) * h - Self.inside)
                    tiles.append(Tile(rect: at, post: p, index: i, more: i == b.tiles.count - 1 ? counts[p] - b.tiles.count : 0))
                }
                guard !alone else { blocks.append(Block(rect: r, tiles: first..<tiles.count)); continue }
                // not the colour of a tray beside it
                let beside = Set(blocks.suffix(3 * n).filter { $0.rect.insetBy(dx: -g - 1, dy: -g - 1).intersects(r) }.compactMap(\.tray))
                let color = (0..<Self.trayColors).map { ($0 + p) % Self.trayColors }.first { !beside.contains($0) } ?? p % Self.trayColors
                blocks.append(Block(rect: r, tiles: first..<tiles.count, tray: color))
            }
            height = blocks.map(\.rect.maxY).max() ?? 0
        case .titled:
            var y: CGFloat = 0
            for (p, count) in counts.enumerated() {
                let first = tiles.count, top = y
                let title = CGRect(x: Self.margin, y: y, width: width - 2 * Self.margin, height: Self.titleHeight)
                y += Self.titleHeight
                for i in 0..<count {
                    tiles.append(Tile(rect: CGRect(x: Self.margin + CGFloat(i % n) * pitch, y: y + CGFloat(i / n) * pitch, width: cell, height: cell), post: p, index: i))
                }
                y += CGFloat((count + n - 1) / n) * pitch - g
                blocks.append(Block(rect: CGRect(x: 0, y: top, width: width, height: y - top), tiles: first..<tiles.count, title: title))
                y += Self.between
            }
            height = max(0, y - Self.between)
        }
        near = Array(repeating: [], count: Int(height / Self.stretch) + 1)
        for (i, b) in blocks.enumerated() {
            for k in max(0, Int(b.rect.minY / Self.stretch))...min(near.count - 1, max(0, Int(b.rect.maxY / Self.stretch))) { near[k].append(i) }
        }
    }

    /// The blocks that touch a part of the page.
    func blocks(in r: CGRect) -> [Int] {
        guard !near.isEmpty, r.maxY >= 0, r.minY <= height else { return [] }
        let a = min(near.count - 1, max(0, Int(max(0, r.minY) / Self.stretch))), b = min(near.count - 1, Int(min(height, r.maxY) / Self.stretch))
        return Set(near[a...max(a, b)].joined()).filter { blocks[$0].rect.intersects(r) }.sorted()
    }
}

/// Fits the blocks of posts into rows of squares, as near to their order as they go.
enum Bento {
    /// In squares.
    struct Span: Equatable { var x: Int, y: Int, w: Int, h: Int }
    struct Block { var span: Span; var tiles: [Span] }

    /// Rows further above the last one than this are not looked at again: a post stays near its neighbours.
    private static let reach = 6

    private static func shapes(_ count: Int) -> [[Span]] {
        func s(_ x: Int, _ y: Int, _ w: Int = 1, _ h: Int = 1) -> Span { Span(x: x, y: y, w: w, h: h) }
        switch count {
        case 1: return [[s(0, 0)]]
        case 2: return [[s(0, 0), s(1, 0)], [s(0, 0), s(0, 1)]]
        case 3: return [[s(0, 0, 1, 2), s(1, 0), s(1, 1)]]
        case 4: return [[s(0, 0), s(1, 0), s(0, 1), s(1, 1)]]
        default: return [[s(0, 0, 2, 2), s(2, 0), s(2, 1)]]
        }
    }

    static func pack(counts: [Int], columns: Int) -> [Block] {
        var owner: [[Int]] = []         // the block on each square, -1 for none
        var out: [Block] = []
        out.reserveCapacity(counts.count)
        var from = 0
        func free(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> Bool {
            for r in y..<y + h where r < owner.count { for c in x..<x + w where owner[r][c] >= 0 { return false } }
            return true
        }
        for (i, count) in counts.enumerated() {
            while from < owner.count, !owner[from].contains(-1) || owner.count - from > reach { from += 1 }
            var best: (span: Span, tiles: [Span])?
            for tiles in shapes(count) {
                let w = tiles.map { $0.x + $0.w }.max()!, h = tiles.map { $0.y + $0.h }.max()!
                search: for y in from...max(from, owner.count) {
                    if let b = best, y > b.span.y { break }
                    for x in 0...columns - w where free(x, y, w, h) {
                        if best.map({ (y, x) < ($0.span.y, $0.span.x) }) ?? true { best = (Span(x: x, y: y, w: w, h: h), tiles) }
                        break search
                    }
                }
            }
            let b = best!
            while owner.count < b.span.y + b.span.h { owner.append(Array(repeating: -1, count: columns)) }
            for r in b.span.y..<b.span.y + b.span.h { for c in b.span.x..<b.span.x + b.span.w { owner[r][c] = i } }
            out.append(Block(span: b.span, tiles: b.tiles))
        }
        fill(&owner, &out, columns)
        return out
    }

    /// Squares no post fitted into are taken by a block beside them, which grows a little. Those of the
    /// last two rows (a block has two at most) stay empty: nothing came after them.
    private static func fill(_ owner: inout [[Int]], _ out: inout [Block], _ columns: Int) {
        for y in owner.indices.dropLast(2) {
            for x in 0..<columns where owner[y][x] < 0 {
                func empty(_ xs: Range<Int>, _ ys: Range<Int>) -> Bool { ys.allSatisfy { r in xs.allSatisfy { owner[r][$0] < 0 } } }
                func rows(_ s: Span) -> Range<Int> { s.y..<s.y + s.h }
                func cols(_ s: Span) -> Range<Int> { s.x..<s.x + s.w }
                var grown: Int?
                if x > 0, case let i = owner[y][x - 1], i >= 0, empty(x..<x + 1, rows(out[i].span)) {
                    let w = out[i].span.w
                    for k in out[i].tiles.indices where out[i].tiles[k].x + out[i].tiles[k].w == w { out[i].tiles[k].w += 1 }
                    out[i].span.w += 1
                    grown = i
                } else if x + 1 < columns, case let i = owner[y][x + 1], i >= 0, empty(x..<x + 1, rows(out[i].span)) {
                    for k in out[i].tiles.indices { if out[i].tiles[k].x == 0 { out[i].tiles[k].w += 1 } else { out[i].tiles[k].x += 1 } }
                    out[i].span.x -= 1; out[i].span.w += 1
                    grown = i
                } else if y > 0, case let i = owner[y - 1][x], i >= 0, empty(cols(out[i].span), y..<y + 1) {
                    let h = out[i].span.h
                    for k in out[i].tiles.indices where out[i].tiles[k].y + out[i].tiles[k].h == h { out[i].tiles[k].h += 1 }
                    out[i].span.h += 1
                    grown = i
                } else if y + 1 < owner.count, case let i = owner[y + 1][x], i >= 0, empty(cols(out[i].span), y..<y + 1) {
                    for k in out[i].tiles.indices { if out[i].tiles[k].y == 0 { out[i].tiles[k].h += 1 } else { out[i].tiles[k].y += 1 } }
                    out[i].span.y -= 1; out[i].span.h += 1
                    grown = i
                }
                if let i = grown { for r in rows(out[i].span) { for c in cols(out[i].span) { owner[r][c] = i } } }
            }
        }
    }
}
