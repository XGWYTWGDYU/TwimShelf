import CoreGraphics

/// The filmstrip layout of a media grid (iOS, an experiment: 关于).
///
/// Every media has a place of its own, and those of a post lie side by side in one coloured frame, a strip.
/// Strips stand apart from each other. A strip that does not fit in its row goes on in the next one; there
/// its frame is open, at the end of the one row and the beginning of the other.
///
/// A row always has the same number of media, so which media is in which row and column is as in the plain
/// grid, and zooming works as there (`ZoomEngine`). But the room between strips is taken from the media of
/// the row: the more strips begin in a row, the smaller its media and the lower the row.
///
/// Everything is measured from one number, the `cell`: the width a media would have without any room between
/// them. During a zoom all column counts have the same cell at a moment, so frames, gaps and corners are
/// alike in the two layouts that fade into each other.
struct FilmstripSizes: Equatable {
    let cell: CGFloat
    /// The frame's line, and the room between it and the media.
    var line: CGFloat, pad: CGFloat
    /// Between the frames of two strips beside each other, and of two rows.
    var between: CGFloat, rows: CGFloat
    /// Between two media of a strip.
    var inside: CGFloat
    /// From the edge of the screen to a frame that ends there.
    var margin: CGFloat
    /// Corners: of the frame, of a media at the end of its strip, and of one in the middle.
    var frameRadius: CGFloat, endRadius: CGFloat, midRadius: CGFloat
    /// The height of the tab with a post's number, and how visible it is: on small media it would cover them.
    var tab: CGFloat, tabAlpha: CGFloat
    /// From the outside of the frame to the media.
    var edge: CGFloat { line + pad }

    init(cell: CGFloat) {
        self.cell = cell
        // in proportion to the media up to three in a row on a phone; hardly more for larger ones
        let k = cell / 134, u = k < 1 ? k : 1 + 0.1 * (k - 1)
        line = 2.5 * u; pad = 3.5 * u
        between = 10 * u; rows = 9 * u
        inside = 3 * u
        margin = 4 * u
        frameRadius = 21 * u; endRadius = 15 * u; midRadius = 2.5 * u
        tab = max(13, 17 * u)
        let t = clampf((cell - 54) / 8, 0, 1)
        tabAlpha = t * t * (3 - 2 * t)
    }
}

/// Where each media of a list lies, for one number of columns.
///
/// Rows are of different heights, but the top of any row comes from three running counts at once, for any
/// cell: a zoom asks for a new cell in every frame.
struct FilmstripLayout {
    let columns: Int
    /// Empty places before the first media.
    let phase: Int
    let count: Int
    let rows: Int
    /// Strips that begin before item i (`begun[i]`; one more at the end).
    private let begun: [Int32]
    /// In all rows above row r: places where one strip ends beside another, and frames that end at the
    /// edge of the screen.
    private let breaksAbove: [Int32], closedAbove: [Int32]

    /// The running count for `begun`: `starts[i]` is true for the first media of a post.
    static func count(_ starts: [Bool]) -> [Int32] {
        var out = [Int32](repeating: 0, count: starts.count + 1)
        for i in starts.indices { out[i + 1] = out[i] + (starts[i] || i == 0 ? 1 : 0) }
        return out
    }

    init(begun: [Int32], columns: Int, phase: Int) {
        self.begun = begun
        self.columns = columns
        self.phase = phase
        count = begun.count - 1
        rows = count == 0 ? 0 : (count + phase + columns - 1) / columns
        var b = [Int32](repeating: 0, count: rows + 1), c = b
        for r in 0..<rows {
            let i0 = r * columns - phase, i1 = i0 + columns - 1
            b[r + 1] = b[r] + Int32(Self.breaks(begun, count, i0, i1))
            c[r + 1] = c[r] + (i0 >= 0 && Self.starts(begun, i0) ? 1 : 0) + (i1 < count && Self.ends(begun, count, i1) ? 1 : 0)
        }
        breaksAbove = b
        closedAbove = c
    }

    private static func starts(_ b: [Int32], _ i: Int) -> Bool { b[i + 1] > b[i] }
    private static func ends(_ b: [Int32], _ n: Int, _ i: Int) -> Bool { i == n - 1 || starts(b, i + 1) }
    /// How often the row from i0 to i1 is broken. (Empty places are like one more strip.)
    private static func breaks(_ b: [Int32], _ n: Int, _ i0: Int, _ i1: Int) -> Int {
        let last = min(i1, n - 1)
        return Int(b[last + 1] - (i0 < 0 ? 0 : b[i0 + 1])) + (i1 > last ? 1 : 0)
    }

    func starts(_ i: Int) -> Bool { Self.starts(begun, i) }
    func ends(_ i: Int) -> Bool { Self.ends(begun, count, i) }
    /// The first and the last media of a row.
    func items(row: Int) -> ClosedRange<Int> { max(0, row * columns - phase)...min(count - 1, (row + 1) * columns - phase - 1) }
    func place(of i: Int) -> (col: Int, row: Int) { ((i + phase) % columns, (i + phase) / columns) }

    /// The top of a row's frames, from the top of the first row. (`rows` gives where another one would be.)
    func top(row r: Int, cell: CGFloat, _ s: FilmstripSizes) -> CGFloat {
        let r = min(max(r, 0), rows), n = CGFloat(columns)
        let taken = CGFloat(breaksAbove[r]) * (2 * s.edge + s.between - s.inside) + CGFloat(r) * (n - 1) * s.inside + CGFloat(closedAbove[r]) * (s.margin + s.edge)
        return CGFloat(r) * (cell + 2 * s.edge + s.rows) - taken / n
    }

    func height(cell: CGFloat, _ s: FilmstripSizes) -> CGFloat { rows == 0 ? 0 : top(row: rows, cell: cell, s) - s.rows }

    /// The size of the media of a row.
    func side(row r: Int, cell: CGFloat, _ s: FilmstripSizes) -> CGFloat {
        let b = CGFloat(breaksAbove[r + 1] - breaksAbove[r]), c = CGFloat(closedAbove[r + 1] - closedAbove[r]), n = CGFloat(columns)
        return max(1, cell - (b * (2 * s.edge + s.between) + (n - 1 - b) * s.inside + c * (s.margin + s.edge)) / n)
    }

    /// Where a media lies, from the left of the first column and the top of the first row.
    func frame(_ i: Int, cell: CGFloat, _ s: FilmstripSizes) -> CGRect {
        let (col, row) = place(of: i), i0 = row * columns - phase
        let side = side(row: row, cell: cell, s)
        let b = CGFloat(begun[i + 1] - (i0 < 0 ? 0 : begun[i0 + 1]))
        let left = i0 >= 0 && starts(i0) ? s.margin + s.edge : 0
        return CGRect(x: left + CGFloat(col) * side + b * (2 * s.edge + s.between) + (CGFloat(col) - b) * s.inside,
                      y: top(row: row, cell: cell, s) + s.edge, width: side, height: side)
    }

    /// The row at a height: the last one that begins above it.
    func row(at y: CGFloat, cell: CGFloat, _ s: FilmstripSizes) -> Int {
        var lo = 0, hi = max(0, rows - 1)
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if top(row: mid, cell: cell, s) <= y { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// The media nearest to a point.
    func nearest(_ p: CGPoint, cell: CGFloat, _ s: FilmstripSizes) -> Int {
        guard count > 0 else { return 0 }
        let on = items(row: row(at: p.y, cell: cell, s))
        return on.min { a, b in
            let f = frame(a, cell: cell, s), g = frame(b, cell: cell, s)
            return max(f.minX - p.x, p.x - f.maxX) < max(g.minX - p.x, p.x - g.maxX)
        } ?? on.lowerBound
    }

    /// The tab of a strip whose first media is here: on the frame's upper line, past its round corner.
    static func tab(first f: CGRect, count: Int, _ s: FilmstripSizes) -> CGRect {
        let digits = CGFloat(String(count).count)
        return CGRect(x: f.minX - s.edge + s.frameRadius, y: f.minY - s.edge - s.tab * 0.4, width: s.tab * (0.95 + 0.5 * digits), height: s.tab)
    }
}

/// The frame of a strip, or of the part of it that is in one row.
struct StripFrame {
    var rect: CGRect
    /// The post goes on from the row above, or in the row below.
    var openLeft: Bool, openRight: Bool
    /// Which of the colours it has.
    var color: Int
}

/// The number of media of a post, on the frame of its strip.
struct StripTab {
    var rect: CGRect
    var index: Int
    var count: Int
    var color: Int
}

/// One layout of the frame. Each is put together by itself, on the page's own colour from `x0` to `x1`,
/// and then shown with its alpha: the rows of two layouts do not lie on each other.
struct StripLayer {
    var alpha: CGFloat
    var x0: CGFloat, x1: CGFloat
    /// Its parts of the frame's lists.
    var tiles: Range<Int>, frames: Range<Int>, tabs: Range<Int>
}

/// What is drawn besides the media, layer by layer from the lowest up.
struct StripPicture {
    var sizes = FilmstripSizes(cell: 134)
    var layers: [StripLayer] = []
    var frames: [StripFrame] = []
    var tabs: [StripTab] = []
    mutating func clear() {
        layers.removeAll(keepingCapacity: true)
        frames.removeAll(keepingCapacity: true)
        tabs.removeAll(keepingCapacity: true)
    }
}

/// A list of media in strips: its layouts for every number of columns, made when they are first needed.
final class Filmstrips {
    /// Of each media: the colour of its post, and how many media that has.
    let colors: [Int], counts: [Int]
    private let begun: [Int32]
    private var made: [Int: FilmstripLayout] = [:]
    static let colorCount = 8

    init(starts: [Bool] = [], colors: [Int] = [], counts: [Int] = []) {
        begun = FilmstripLayout.count(starts)
        self.colors = colors
        self.counts = counts
    }

    func layout(columns n: Int, phase: Int) -> FilmstripLayout {
        let key = n * 1000 + phase
        if let l = made[key] { return l }
        if made.count > 24 { made.removeAll() }
        let l = FilmstripLayout(begun: begun, columns: n, phase: phase)
        made[key] = l
        return l
    }

    /// The media, frames and tabs of one layout that are on a page, with its first row's top left at `origin`.
    func add(_ l: FilmstripLayout, cell: CGFloat, origin o: CGPoint, page: CGSize, alpha: CGFloat, items: [Int], hidden: Set<Int>, tiles: inout [Tile], picture: inout StripPicture) {
        let s = FilmstripSizes(cell: cell)
        picture.sizes = s
        let t0 = tiles.count, f0 = picture.frames.count, b0 = picture.tabs.count
        if l.count > 0 {
            // (a tab reaches up out of its row)
            var row = l.row(at: -o.y, cell: cell, s)
            while row < l.rows, o.y + l.top(row: row, cell: cell, s) - s.tab < page.height {
                let on = l.items(row: row)
                var i = on.lowerBound
                while i <= on.upperBound {
                    var b = i
                    while b < on.upperBound, !l.starts(b + 1) { b += 1 }
                    let first = l.frame(i, cell: cell, s).offsetBy(dx: o.x, dy: o.y), last = l.frame(b, cell: cell, s).offsetBy(dx: o.x, dy: o.y)
                    let starts = l.starts(i), ends = l.ends(b)
                    let left = first.minX - (starts ? s.edge : 0), right = last.maxX + (ends ? s.edge : 0)
                    if right > 0, left < page.width {
                        picture.frames.append(StripFrame(rect: CGRect(x: left, y: first.minY - s.edge, width: right - left, height: first.height + 2 * s.edge),
                                                         openLeft: !starts, openRight: !ends, color: colors[i]))
                        if starts, counts[i] > 1, s.tabAlpha > 0 { picture.tabs.append(StripTab(rect: FilmstripLayout.tab(first: first, count: counts[i], s), index: i, count: counts[i], color: colors[i])) }
                        for k in i...b {
                            let x = first.minX + CGFloat(k - i) * (first.width + s.inside)
                            guard x < page.width, x + first.width > 0, first.minY < page.height, first.maxY > 0, !hidden.contains(items[k]) else { continue }
                            let a = Self.radii(first: l.starts(k), last: l.ends(k), s)
                            tiles.append(Tile(x: x, y: first.minY, side: first.width, alpha: alpha, index: k, photo: items[k], radii: a))
                        }
                    }
                    i = b + 1
                }
                row += 1
            }
        }
        picture.layers.append(StripLayer(alpha: alpha, x0: o.x, x1: o.x + cell * CGFloat(l.columns), tiles: t0..<tiles.count, frames: f0..<picture.frames.count, tabs: b0..<picture.tabs.count))
    }

    static func radii(first: Bool, last: Bool, _ s: FilmstripSizes) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        let a = first ? s.endRadius : s.midRadius, b = last ? s.endRadius : s.midRadius
        return (a, b, b, a)
    }
}
