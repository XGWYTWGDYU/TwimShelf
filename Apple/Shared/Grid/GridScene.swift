import CoreGraphics
import QuartzCore

/// What the grid shows in one tile.
struct ZoomGridTile {
    var item: FeedItem
    /// Media in the post (grouped mode); a badge shows it when more than one.
    var count: Int
    /// Whether this tile (or any media in its grouped post) is favorited.
    var favorited: Bool = false
    /// In filmstrips: the media's post, its place there (from 0) and how many of the post are in the grid.
    var post: (id: String, index: Int, count: Int)?
}

/// The media of a folder or collection on the zoomable grid, shared by iOS (`MediaGridView`)
/// and macOS (`MacMediaGridView`). The zoom itself is `ZoomEngine` / `GridConfig`, measured
/// from Photos (research/FINDINGS.md) and used unchanged; this adds the media behind the tiles
/// and the two animations that change the layout without a zoom, both from the same research:
///  * re-aligning the first row (a conveyor shift, only near the top: the first row is never
///    partly empty), and
///  * a removal: later tiles slide straight to their new places and the removed ones fade out
///    in place (cubic-bezier(0.25, 0.9, 0.3, 1), 0.36 s).
/// The views own the scrolling and the gestures; they call `frame(at:)` once per drawn frame.
final class GridScene {
    let engine: ZoomEngine
    /// Tiles in display order (`engine.items[i]` is the key of `tiles[i]`).
    private(set) var tiles: [ZoomGridTile] = []
    /// Media id → stable key (the engine's photo identity), and back.
    private var keys: [String: Int] = [:]
    private var tileByKey: [Int: ZoomGridTile] = [:]
    private var nextKey = 0
    var selecting = false
    var selected: Set<String> = []

    private struct Reflow { var from: RestState; var to: RestState; var start: CFTimeInterval }
    private var reflow: Reflow?
    private struct Deletion { var oldItems: [Int]; var removed: Set<Int>; var rest: RestState; var start: CFTimeInterval }
    private var deletion: Deletion?
    /// A new list that arrived while a zoom or removal was running.
    private var pending: [ZoomGridTile]?

    /// The media lie in filmstrips (`Filmstrips.swift`): their frames and tabs in this frame.
    private(set) var picture = StripPicture()
    var filmstrips: Bool { engine.strips != nil }
    /// The colour of each post on a frame. A post keeps it when others go.
    private var colorOf: [String: Int] = [:]
    /// A change of the strips' layout without a zoom: the new one fades in over the old one.
    private struct Change { var strips: Filmstrips; var items: [Int]; var level: Int; var phase: Int; var top: CGFloat; var offset: CGFloat; var start: CFTimeInterval }
    private var change: Change?
    static let changeTime: CFTimeInterval = 0.28

    /// The resting layout changed without a scroll (a zoom ended, a removal or a new list): the
    /// view sets its content size and offset from `engine.rest`.
    var onRestChanged: (() -> Void)?
    /// The content height changed while the offset stays (a re-align, the end of a removal).
    var onContentHeightChanged: (() -> Void)?

    init(cfg: GridConfig, level: Int) {
        engine = ZoomEngine(cfg: cfg, rest: RestState(level: min(max(level, 0), cfg.levels - 1), phase: 0, offset: 0))
        engine.items = []
        if cfg.strips { engine.strips = Filmstrips() }
    }

    var isAnimating: Bool { engine.isZooming || reflow != nil || deletion != nil || change != nil }
    var isBusy: Bool { engine.isZooming || deletion != nil }

    func tile(key: Int) -> ZoomGridTile? { tileByKey[key] }
    func tile(at index: Int) -> ZoomGridTile? { index >= 0 && index < tiles.count ? tiles[index] : nil }
    /// Selected: while selecting, or (the Mac, as Photos) picked by a click outside selection mode.
    func isSelected(key: Int) -> Bool { tileByKey[key].map { selected.contains($0.item.mediaId) } == true }

    private func key(for id: String) -> Int {
        if let k = keys[id] { return k }
        nextKey += 1
        keys[id] = nextKey
        return nextKey
    }

    // MARK: Content

    /// A new list of tiles. Only removals animate (the rest close the gap); anything else keeps
    /// the media in the middle of the screen where it is.
    /// `animated` false: what went is gone at once (a page that was not on screen when it went).
    func setTiles(_ t: [ZoomGridTile], animated: Bool = true) {
        if !animated {
            pending = nil
            finishZoomNow()
            if deletion != nil { finishDeletion() }
        }
        if isBusy { pending = t; return }
        let newKeys = t.map { key(for: $0.item.mediaId) }
        let old = engine.items
        for (k, tile) in zip(newKeys, t) { tileByKey[k] = tile }
        let ids = Set(t.map(\.item.mediaId))
        selected = selected.intersection(ids)
        if filmstrips {
            // (a media can move to another post without the order changing)
            let same = newKeys == old && zip(t, tiles).allSatisfy { $0.post?.id == $1.post?.id && $0.post?.count == $1.post?.count }
            tiles = t
            if !same { replaceStrips(t, keys: newKeys, animated: animated && !old.isEmpty) }
            return
        }
        if newKeys == old { tiles = t; return }
        if animated, !old.isEmpty, newKeys.count < old.count, let removed = Self.removal(from: old, to: newKeys) {
            tiles = t
            startDeletion(removed)
            return
        }
        replace(t, keys: newKeys)
    }

    /// Indices of `old` that are missing from `new`, when `new` is `old` with only removals.
    private static func removal(from old: [Int], to new: [Int]) -> Set<Int>? {
        var removed = Set<Int>(), j = 0
        for (i, k) in old.enumerated() {
            if j < new.count && new[j] == k { j += 1 } else { removed.insert(i) }
        }
        return j == new.count ? removed : nil
    }

    private func replace(_ t: [ZoomGridTile], keys newKeys: [Int]) {
        let cfg = engine.cfg, r = engine.rest
        // the media in the middle of the screen stays where it is (in its column, at its height)
        let mid = CGPoint(x: cfg.width / 2, y: cfg.insetTop + (cfg.height - cfg.insetTop - cfg.insetBottom) / 2)
        let anchor = (engine.restIndex(at: mid) ?? (engine.items.isEmpty ? nil : 0)).map { (engine.items[$0], engine.restFrame($0, r)) }
        tiles = t
        engine.items = newKeys
        reflow = nil
        var rest = RestState(level: r.level, phase: 0, offset: 0)
        if let (k, f) = anchor, let j = newKeys.firstIndex(of: k) {
            let n = cfg.columns[r.level]
            let col = Int((f.minX / cfg.pitch(r.level)).rounded())
            rest.phase = posmod(col - j, n)
            let row = (j + rest.phase) / n
            rest.offset = clampf(cfg.insetTop + CGFloat(row) * cfg.pitch(r.level) - f.minY, 0, engine.cfg.maxOffset(level: r.level, phase: rest.phase))
            // a first row on screen is always full
            if rest.offset < cfg.insetTop + cfg.side(r.level) + cfg.pitch(r.level) {
                let row0 = j / n
                rest.phase = 0
                rest.offset = clampf(cfg.insetTop + CGFloat(row0) * cfg.pitch(r.level) - f.minY, 0, engine.cfg.maxOffset(level: r.level, phase: 0))
            }
        }
        engine.rest = rest
        onRestChanged?()
    }

    // MARK: Filmstrips

    private func makeStrips(_ t: [ZoomGridTile]) -> Filmstrips {
        var starts: [Bool] = [], colors: [Int] = [], now: [String: Int] = [:], last = -1
        for (i, tile) in t.enumerated() {
            let post = tile.post?.id ?? tile.item.mediaId
            let new = i == 0 || post != (t[i - 1].post?.id ?? t[i - 1].item.mediaId)
            // the next colour round, or the one it had, but never that of the strip before
            if new {
                var c = colorOf[post] ?? (last + 1) % Filmstrips.colorCount
                if c == last { c = (c + 1) % Filmstrips.colorCount }
                last = c
                now[post] = c
            }
            starts.append(new)
            colors.append(last)
        }
        colorOf = now
        return Filmstrips(starts: starts, colors: colors, counts: t.map { $0.post?.count ?? 1 })
    }

    /// What is on screen now goes on under the layout that comes.
    private func keepOld(from r: RestState, _ now: CFTimeInterval = CACurrentMediaTime()) {
        guard let s = engine.strips, !engine.items.isEmpty else { return }
        change = Change(strips: s, items: engine.items, level: r.level, phase: r.phase, top: engine.cfg.insetTop - r.offset, offset: 0, start: now)
    }

    /// Another list. The first media on screen that is still there keeps its height, the others follow it.
    private func replaceStrips(_ t: [ZoomGridTile], keys new: [Int], animated: Bool) {
        let r = engine.rest, cfg = engine.cfg
        let at = Dictionary(new.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var on: [Tile] = []
        engine.restTiles(r, into: &on)
        let first = on.first { $0.y + $0.side > cfg.insetTop && at[$0.photo] != nil }
        change = nil
        if animated { keepOld(from: r) }
        engine.items = new
        engine.strips = makeStrips(t)
        var rest = RestState(level: r.level, phase: r.phase, offset: 0)
        if r.offset < 1 { rest.phase = 0 }      // (at its top the page stays at its top)
        else if let first, let j = at[first.photo] { place(j, at: first.y, &rest) }
        engine.rest = rest
        change?.offset = rest.offset
        onRestChanged?()
    }

    /// Scrolls a layout so that a media is at a height. A first row on screen is always full.
    private func place(_ j: Int, at y: CGFloat, _ rest: inout RestState) {
        let cfg = engine.cfg
        func offset() -> CGFloat { clampf(cfg.insetTop + engine.contentFrame(j, level: rest.level, phase: rest.phase).minY - y, 0, engine.maxOffset(level: rest.level, phase: rest.phase)) }
        rest.offset = offset()
        if rest.phase != 0, rest.offset < cfg.insetTop + 3 * cfg.pitch(rest.level) { rest.phase = 0; rest.offset = offset() }
    }

    private func setStripConfig(_ cfg: GridConfig) {
        let old = engine.cfg, r = engine.rest
        let same = cfg.width == old.width && cfg.columns == old.columns
        var on: [Tile] = []
        engine.restTiles(r, into: &on)
        // (the one in the middle: what is at the edges is where it is by chance)
        let mid = old.insetTop + (old.height - old.insetTop - old.insetBottom) / 2
        let keep = on.min { abs($0.y + $0.side / 2 - mid) < abs($1.y + $1.side / 2 - mid) }
        change = nil
        engine.cfg = cfg
        var rest = RestState(level: min(r.level, cfg.levels - 1), phase: cfg.columns == old.columns ? r.phase : 0, offset: r.offset)
        if !same, r.offset >= 1, let keep { place(keep.index, at: keep.y, &rest) }
        rest.offset = clampf(rest.offset, 0, engine.maxOffset(level: rest.level, phase: rest.phase))
        engine.rest = rest
        onRestChanged?()
    }

    private func stripFrame(at now: CFTimeInterval, into out: inout [Tile]) {
        picture.clear()
        guard let c = change, !engine.isZooming else {
            change = nil
            engine.stripFrame(tiles: &out, picture: &picture)
            return
        }
        let t = CGFloat(clampf(CGFloat((now - c.start) / Self.changeTime), 0, 1)), e = t * t * (3 - 2 * t)
        let cfg = engine.cfg, r = engine.rest, page = CGSize(width: cfg.width, height: cfg.height)
        if t >= 1 { change = nil } else {
            // (it scrolls with the new one)
            c.strips.add(c.strips.layout(columns: cfg.columns[c.level], phase: c.phase), cell: cfg.side(c.level), origin: CGPoint(x: 0, y: c.top - (r.offset - c.offset)),
                         page: page, alpha: 1, items: c.items, hidden: engine.hidden, tiles: &out, picture: &picture)
            if e < 0.001 { return }
        }
        engine.strips?.add(engine.strips!.layout(columns: cfg.columns[r.level], phase: r.phase), cell: cfg.side(r.level), origin: CGPoint(x: 0, y: cfg.insetTop - r.offset),
                           page: page, alpha: t >= 1 ? 1 : min(e, 0.998), items: engine.items, hidden: engine.hidden, tiles: &out, picture: &picture)
    }

    /// The view's size or insets changed (rotation, a toolbar): same level, the media in the
    /// middle stays.
    func setConfig(_ cfg: GridConfig) {
        guard !isBusy else { return }
        var cfg = cfg
        cfg.count = engine.items.count
        if filmstrips { return setStripConfig(cfg) }
        // wider or narrower with the same columns (the sidebar opening): every tile grows with the
        // width and stays in its row and column; the row in the middle of the view stays where it
        // is on screen, as in Photos
        if cfg.scale == engine.cfg.scale, cfg.columns == engine.cfg.columns, cfg.pitch(engine.rest.level) != engine.cfg.pitch(engine.rest.level) {
            let old = engine.cfg, r = engine.rest
            let middle = (old.insetTop + old.height) / 2
            let row = floor((middle - old.insetTop + r.offset) / old.pitch(r.level))
            let onScreen = old.insetTop + (row + 0.5) * old.pitch(r.level) - r.offset
            engine.cfg = cfg
            // (at its top the page stays at its top)
            engine.rest.offset = r.offset < 1 ? 0 : clampf(cfg.insetTop + (row + 0.5) * cfg.pitch(r.level) - onScreen, 0, cfg.maxOffset(level: r.level, phase: r.phase))
            reflow = nil
            onRestChanged?()
            return
        }
        // same width (a toolbar, a taller window): the layout stays, the offset stays in range
        if cfg.width == engine.cfg.width, cfg.scale == engine.cfg.scale, cfg.columns == engine.cfg.columns {
            engine.cfg = cfg
            let r = engine.rest
            engine.rest.offset = clampf(r.offset, 0, cfg.maxOffset(level: r.level, phase: r.phase))
            onRestChanged?()
            return
        }
        let level = engine.rest.level
        let midIndex = engine.items.isEmpty ? nil : (engine.restIndex(at: CGPoint(x: engine.cfg.width / 2, y: engine.cfg.insetTop + 1)) ?? 0)
        engine.cfg = cfg
        var rest = RestState(level: min(level, cfg.levels - 1), phase: 0, offset: 0)
        if let i = midIndex, engine.rest.offset > 0 {
            let row = i / cfg.columns[rest.level]
            rest.offset = clampf(cfg.insetTop + CGFloat(row) * cfg.pitch(rest.level) - cfg.insetTop, 0, cfg.maxOffset(level: rest.level, phase: 0))
        }
        engine.rest = rest
        reflow = nil
        onRestChanged?()
    }

    // MARK: Re-aligning the first row

    /// While scrolling near the top: the first row must never show empty places, so a grid
    /// left with a phase by a zoom re-aligns once the first row is within three rows of the screen.
    func realignBeforeTopShows() {
        let cfg = engine.cfg, r = engine.rest
        let now = CACurrentMediaTime()
        // how fast the grid is moving, from the last two offsets the view reported
        var speed: CGFloat = 0
        if let last = lastScroll, now - last.time > 0, now - last.time < 0.1 { speed = abs(r.offset - last.offset) / CGFloat(now - last.time) }
        lastScroll = (r.offset, now)
        guard r.phase != 0, reflow == nil else { return }
        if r.offset < cfg.insetTop + 3 * cfg.pitch(r.level) { realignToTop(animated: speed < Self.glideBelow) }
    }
    private var lastScroll: (offset: CGFloat, time: CFTimeInterval)?
    /// Points per second under which a re-align glides; a faster grid re-aligns at once.
    static let glideBelow: CGFloat = 300

    /// The grid re-aligns so its first row is full. On a grid that stands still the tiles glide
    /// to their places (in content space with the live offset, so a scroll starting meanwhile is
    /// not interrupted). On one that is flying past, a glide is what the eye follows — the first
    /// column's tiles travelling to the last column across the scroll — so there the change is
    /// made at once, between two frames of the scroll.
    func realignToTop(animated: Bool = true) {
        guard !engine.isZooming, reflow == nil, deletion == nil else { return }
        let r = engine.rest
        guard r.phase != 0 else { return }
        if filmstrips {
            // rows of other heights cannot slide along: the full first row fades in over the old one
            if animated { keepOld(from: r); change?.offset = r.offset }
        } else if animated {
            reflow = Reflow(from: r, to: RestState(level: r.level, phase: 0, offset: r.offset), start: CACurrentMediaTime())
        }
        engine.rest.phase = 0
        onContentHeightChanged?()
    }

    // MARK: Removal

    private func startDeletion(_ removed: Set<Int>) {
        let old = engine.items
        reflow = nil
        deletion = Deletion(oldItems: old, removed: removed, rest: engine.rest, start: CACurrentMediaTime())
        engine.items = old.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
    }

    private func finishDeletion() {
        deletion = nil
        onContentHeightChanged?()
        // a removal keeps the phase it began with; a first row on screen is always full (a few
        // left of many would otherwise stand in the middle of the only row)
        let r = engine.rest, cfg = engine.cfg
        if r.phase != 0, min(r.offset, cfg.maxOffset(level: r.level, phase: r.phase)) < cfg.insetTop + 3 * cfg.pitch(r.level) { realignToTop() }
        if let p = pending { pending = nil; setTiles(p) }
    }

    /// The zoom ended in a new resting layout.
    private func zoomEnded() {
        let r = engine.rest
        // a re-align the zoom began in the middle of is over: left behind, it would be drawn for a
        // frame in its old level's layout, and would keep the re-align below from starting
        reflow = nil
        onRestChanged?()
        // a resting grid never shows a partial first row
        if r.phase != 0, r.offset < engine.cfg.insetTop + engine.cfg.side(r.level) { realignToTop() }
        if let p = pending { pending = nil; setTiles(p) }
    }

    /// A settling zoom jumps to its end (the user started scrolling).
    func finishZoomNow() {
        if engine.finishNow() != nil { zoomEnded() }
    }

    // MARK: Frames

    /// Tiles to draw at this time, back to front (advances the zoom and the animations).
    func frame(at now: CFTimeInterval, into out: inout [Tile]) {
        out.removeAll(keepingCapacity: true)
        if engine.isZooming {
            // A pinch that begins during a removal takes over from where the removal was heading
            // (the engine already has the new list); kept, the removal would be drawn after the
            // zoom in the layout it started in — another level by then.
            if deletion != nil { finishDeletion() }
            if engine.tick(time: now) != nil { zoomEnded() }
        }
        if filmstrips {
            stripFrame(at: now, into: &out)
        } else if engine.isZooming {
            engine.zoomTiles(into: &out)
        } else if let d = deletion {
            deletionTiles(d, now: now, into: &out)
        } else if let rf = reflow {
            reflowTiles(rf, now: now, into: &out)
        } else {
            engine.restTiles(engine.rest, into: &out)
        }
    }

    /// Re-alignment as a conveyor: the phase moves continuously, so every tile slides along the
    /// reading order; one leaving the end of a row slides out to the right while its copy slides
    /// in at the start of the next row — nothing crosses over other tiles.
    private func reflowTiles(_ rf: Reflow, now: CFTimeInterval, into out: inout [Tile]) {
        let t = CGFloat(min(1, (now - rf.start) / 0.3))
        let e = 1 - pow(1 - t, 3)
        let cfg = engine.cfg
        let l = rf.to.level, n = cfg.columns[l]
        let p = cfg.pitch(l), side = cfg.side(l)
        // Always back to the target phase itself. The shorter way round for a phase over half a
        // row ends one whole row lower than the resting layout it hands over to: every tile
        // jumped up a row when the glide finished.
        let delta = rf.to.phase - rf.from.phase
        let phase = CGFloat(rf.from.phase) + CGFloat(delta) * e
        let offset = engine.rest.offset
        let rowMin = Int(floor((offset - cfg.insetTop) / p)) - 1
        let rowMax = Int(floor((offset - cfg.insetTop + cfg.height) / p)) + 1
        let iMin = max(0, rowMin * n - rf.from.phase - 1)
        let iMax = min(cfg.count - 1, (rowMax + 1) * n)
        if t >= 1 { reflow = nil }
        guard iMin <= iMax else { return }
        func add(_ col: CGFloat, _ row: Int, _ index: Int) {
            let x = col * p, y = cfg.insetTop + CGFloat(row) * p - offset
            if x + side <= 0 || x >= cfg.width || y + side <= 0 || y >= cfg.height { return }
            out.append(Tile(x: x, y: y, side: side, alpha: 1, index: index, photo: engine.items[index],
                            radii: engine.radii(x: x, side: side, leftEdge: true, rightEdge: true)))
        }
        for i in iMin...iMax {
            let k = CGFloat(i) + phase
            let row = Int(floor(k / CGFloat(n)))
            let col = k - CGFloat(row * n)
            add(col, row, i)
            if col > CGFloat(n - 1) { add(col - CGFloat(n), row + 1, i) }   // wrapping copy
        }
    }

    /// One shared progress drives everything: later tiles move in straight lines (one wrapping
    /// to the previous row crosses diagonally, drawn above the ones it passes), and the removed
    /// ones fade out in place underneath, without shrinking.
    private func deletionTiles(_ d: Deletion, now: CFTimeInterval, into out: inout [Tile]) {
        let t = CGFloat(min(1, (now - d.start) / 0.36))
        let e = cubicBezier(0.25, 0.9, 0.3, 1, t)
        let cfg = engine.cfg
        var r = d.rest
        r.offset = engine.rest.offset
        let n = cfg.columns[r.level], p = cfg.pitch(r.level), side = cfg.side(r.level)
        let rowMin = Int(floor((r.offset - cfg.insetTop) / p)) - 1
        let rowMax = Int(floor((r.offset - cfg.insetTop + cfg.height) / p)) + 1
        let lo = max(0, rowMin * n - r.phase), hi = min(d.oldItems.count - 1, (rowMax + 1) * n - r.phase)
        defer { if t >= 1 { finishDeletion() } }
        guard lo <= hi else { return }
        func frame(_ i: Int) -> CGRect {
            let c = cfg.cell(of: i, level: r.level, phase: r.phase)
            return CGRect(x: CGFloat(c.col) * p, y: cfg.insetTop + CGFloat(c.row) * p - r.offset, width: side, height: side)
        }
        func tile(_ f: CGRect, _ index: Int, _ key: Int, _ alpha: CGFloat) -> Tile {
            Tile(x: f.minX, y: f.minY, side: side, alpha: alpha, index: index, photo: key,
                 radii: engine.radii(x: f.minX, side: side, leftEdge: true, rightEdge: true))
        }
        for i in lo...hi where d.removed.contains(i) {
            out.append(tile(frame(i), i, d.oldItems[i], 1 - e))
        }
        var before = d.removed.filter { $0 < lo }.count
        for i in lo...hi {
            if d.removed.contains(i) { before += 1; continue }
            let j = i - before
            let f0 = frame(i), f1 = frame(j)
            let f = CGRect(x: f0.minX + (f1.minX - f0.minX) * e, y: f0.minY + (f1.minY - f0.minY) * e, width: side, height: side)
            if f.maxY < 0 || f.minY > cfg.height { continue }
            out.append(tile(f, j, d.oldItems[i], 1))
        }
    }

    /// Tiles a little beyond the screen (above and below) at rest, to decode ahead of a scroll.
    func nearbyKeys(screens: CGFloat) -> [Int] {
        var r = engine.rest
        var out: [Tile] = []
        let h = engine.cfg.height
        for k in stride(from: -screens, through: screens, by: 1) where k != 0 {
            r.offset = engine.rest.offset + k * h
            engine.restTiles(r, into: &out)
        }
        return out.map(\.photo)
    }
}

/// CSS-style cubic-bezier timing function, y for a given x = t.
func cubicBezier(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ t: CGFloat) -> CGFloat {
    if t <= 0 { return 0 }
    if t >= 1 { return 1 }
    func bx(_ s: CGFloat) -> CGFloat { 3 * (1 - s) * (1 - s) * s * x1 + 3 * (1 - s) * s * s * x2 + s * s * s }
    func by(_ s: CGFloat) -> CGFloat { 3 * (1 - s) * (1 - s) * s * y1 + 3 * (1 - s) * s * s * y2 + s * s * s }
    var lo: CGFloat = 0, hi: CGFloat = 1
    for _ in 0..<30 {
        let mid = (lo + hi) / 2
        if bx(mid) < t { lo = mid } else { hi = mid }
    }
    return by((lo + hi) / 2)
}
