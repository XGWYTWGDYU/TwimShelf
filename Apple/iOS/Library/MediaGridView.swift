import SwiftUI
import MetalKit
import UIKit

protocol MediaGridViewDelegate: AnyObject {
    func mediaGrid(_ g: MediaGridView, didTap index: Int)
    func mediaGrid(_ g: MediaGridView, menuFor index: Int) -> UIMenu?
    func mediaGrid(_ g: MediaGridView, didSettleAt level: Int)
    func mediaGridSelectionChanged(_ g: MediaGridView)
    /// What goes along when this one is dragged to another app.
    func mediaGrid(_ g: MediaGridView, dragFrom index: Int) -> DragExport?
}

/// The media of a folder or collection as a square grid that zooms like Photos — built on the
/// measured engine (`ZoomEngine`, `GridConfig`, research/FINDINGS.md) and drawn with Metal:
///  * a full-screen `MTKView` draws every tile; a transparent `UIScrollView` on top only gives
///    the scrolling physics and the gestures. Each scroll frame is drawn at once with the offset
///    the scroll view just computed; a 120 Hz display link drives zooms and animations.
///  * pinch: one lattice anchored at the photo under the fingers; 10 / 5 / 3 / 1 columns are layers
///    that cross-fade (time plus gesture), latched by direction; release springs to the latched
///    layer. A pinch during the settle takes over; a drag ends the settle at once.
///  * tap opens; long press lifts the tile (a stand-in in the scroll view) into the menu; a
///    removal waits until the menu has flown back, then the later tiles slide into the gap.
///  * "选择": tap tiles, or drag sideways across them, to select.
/// The Mac has the same grid in `MacMediaGridView`.
final class MediaGridView: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate, MTKViewDelegate, UIContextMenuInteractionDelegate, UIDragInteractionDelegate {
    weak var delegate: MediaGridViewDelegate?
    private let metalView = MTKView()
    private let scrollView = UIScrollView()
    let foot = GridFootModel()
    private lazy var footerLabel: UIView = {
        let c = UIHostingController(rootView: GridFoot(model: foot))
        c.safeAreaRegions = []
        c.view.backgroundColor = .clear
        c.view.isUserInteractionEnabled = false
        footHost = c
        return c.view
    }()
    private var footHost: UIViewController?
    private var renderer: GridRenderer?
    private(set) var scene: GridScene?
    private var drawn: [Tile] = []
    private var pinch: UIPinchGestureRecognizer!
    private let drag = UIPanGestureRecognizer()
    private var syncingScroll = false
    private var displayLink: CADisplayLink?
    private var needsDraw = true
    private var frameTime: CFTimeInterval = CACurrentMediaTime()
    /// Stand-ins for the tiles a menu has lifted out, by their keys.
    private var menuOverlays: [Int: UIImageView] = [:]
    private var menuDismissing = false
    /// Work held until the menu has flown back (a removal from the menu).
    private var afterMenu: [() -> Void] = []
    private var pendingTiles: [ZoomGridTile]?
    static let footerHeight: CGFloat = 84

    var tiles: [ZoomGridTile] { scene?.tiles ?? pendingTiles ?? [] }
    var selecting = false { didSet { if !selecting { selected = [] }; scene?.selecting = selecting; redraw() } }
    /// Selected tiles by the id of their first media (survives reloads).
    var selected: Set<String> = [] { didSet { scene?.selected = selected; redraw() } }
    var level: Int { scene?.engine.rest.level ?? initialLevel }
    var isZooming: Bool { scene?.engine.isZooming == true }
    var initialLevel = 2
    /// The media lie in filmstrips, one for each post (an experiment, 关于).
    var filmstrips = false {
        didSet {
            guard filmstrips != oldValue else { return }
            // a scene of the other kind; the tiles for it come next (`setTiles`)
            initialLevel = level
            scene = nil
            drawn = []
            setNeedsLayout()
        }
    }
    /// Five to a row, edge to edge (a wide iPad).
    var roomy = false { didSet { if roomy != oldValue { setNeedsLayout() } } }
    /// The page has scrolled (or its size has changed).
    var onScrolled: (() -> Void)?
    /// What stands above the pictures and scrolls with them, and how high it is.
    private(set) var header: UIView?
    var headerHeight: ((CGSize, UIEdgeInsets) -> CGFloat)? { didSet { setNeedsLayout() } }
    /// Points scrolled before the pictures grow soft at the top (the header is still there until then).
    var veilFrom: CGFloat = 4
    var scrolled: CGFloat { scene?.engine.offsetNow ?? 0 }
    /// Each frame of a zoom, while there is a header.
    var onHeaderMoved: (() -> Void)?
    func setHeader(_ v: UIView?) {
        guard v !== header else { return }
        header?.removeFromSuperview()
        header = v
        scene?.engine.hasHeader = v != nil
        if let v { scrollView.addSubview(v) }
        setNeedsLayout()
    }
    private var headerRoom: CGFloat { header == nil ? 0 : headerHeight?(bounds.size, safeAreaInsets) ?? 0 }
    /// The header, which grows when the page is pulled down past its top.
    private func placeHeader() {
        guard let header else { return }
        let h = headerRoom
        if let e = scene?.engine, e.isZooming {
            // (the scroll view stands still while the pictures zoom, and they pass under the header)
            let now = e.offsetNow, more = max(0, -now)
            header.frame = CGRect(x: 0, y: scrollView.contentOffset.y - now - more, width: bounds.width, height: h + more)
            return
        }
        let top = -(scene?.engine.cfg.insetTop ?? h), more = max(0, top - scrollView.contentOffset.y)
        let f = CGRect(x: 0, y: top - more, width: bounds.width, height: h + more)
        if header.frame != f { header.frame = f }
    }
    /// Height at the top in which the pictures grow soft behind a title (0: none).
    var veil: CGFloat = 0 { didSet { if veil != oldValue { redraw() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .systemBackground
        metalView.device = MTLCreateSystemDefaultDevice()
        metalView.colorPixelFormat = .bgra8Unorm      // blend in sRGB-encoded space, as Photos does
        metalView.isPaused = true
        metalView.enableSetNeedsDisplay = false
        metalView.delegate = self
        // Every dot is drawn whole. But an opaque layer that slides with its page rests between two dots,
        // and the display mixes its edge with black: a dark hairline that no screen recording shows.
        metalView.isOpaque = false
        metalView.layer.isOpaque = false
        metalView.backgroundColor = .clear
        metalView.frame = bounds
        addSubview(metalView)
        renderer = GridRenderer(view: metalView, budgetMB: 170)
        renderer?.thumbnails.onLoaded = { [weak self] in self?.needsDraw = true }
        renderer?.thumbnails.onFailed = { MediaLoader.shared.reportIfBroken($0) }

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .onDrag
        scrollView.delegate = self
        // nothing frosted at the top: the grid runs up under the bar as it is
        if #available(iOS 26.0, *) { scrollView.topEdgeEffect.isHidden = true }
        scrollView.accessibilityIdentifier = "mediaGrid"
        addSubview(scrollView)
        scrollView.addSubview(footerLabel)

        pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        scrollView.addGestureRecognizer(pinch)
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.require(toFail: pinch)
        scrollView.addGestureRecognizer(tap)
        drag.addTarget(self, action: #selector(dragged(_:)))
        drag.delegate = self
        scrollView.addGestureRecognizer(drag)
        scrollView.addInteraction(UIContextMenuInteraction(delegate: self))
        let out = UIDragInteraction(delegate: self)
        out.isEnabled = true        // (on an iPhone it is off unless asked for)
        scrollView.addInteraction(out)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if displayLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(frameTick(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)       // keeps firing while the user scrolls
                displayLink = link
                linkAtFullRate = false
            }
            forceRedraw()
            DispatchQueue.main.async { [weak self] in self?.forceRedraw() }
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    /// Forces an immediate Metal draw when returning to a window (e.g. after a fullscreen viewer
    /// dismisses directly into PiP without an animated transition).
    func forceRedraw() {
        drawnFrame = -1
        needsDraw = true
        guard window != nil, scene != nil, bounds.width > 0, bounds.height > 0 else { return }
        frameTime = CACurrentMediaTime()
        metalView.draw()
    }

    /// While the grid animates (a zoom, its settle, a re-align, a removal) the display link asks
    /// for the display's full rate and nothing less. With a range (80…120, preferred 120) the
    /// system is free to leave callbacks out, and does: a zoom ran at 80 to 110 frames a second on
    /// an iPhone 17 with the app nearly idle — in nine of ten missing frames the callback had
    /// simply not come (scrolling was not affected: the scroll view holds the full rate itself).
    /// At rest the range is back, so a still grid does not keep the display at 120 Hz.
    private var linkAtFullRate = false
    private func updateLinkRate() {
        let full = scene?.isAnimating == true
        guard full != linkAtFullRate, let displayLink else { return }
        linkAtFullRate = full
        let top = Float(window?.screen.maximumFramesPerSecond ?? 120)
        displayLink.preferredFrameRateRange = full ? CAFrameRateRange(minimum: top, maximum: top, preferred: top)
                                                   : CAFrameRateRange(minimum: min(80, top), maximum: top, preferred: top)
    }

    private var scale: CGFloat { window?.screen.scale ?? traitCollection.displayScale }

    private func config() -> GridConfig {
        var cfg = GridConfig(width: max(1, bounds.width), height: bounds.height, scale: scale,
                             insetTop: header == nil ? safeAreaInsets.top : headerRoom + 3, insetBottom: safeAreaInsets.bottom + Self.footerHeight, count: 0)
        if roomy { cfg.columns = GridConfig.padColumns(windowWidth: window?.bounds.width ?? bounds.width) }
        else { cfg.columns = GridConfig.columns(forWidth: bounds.width, windowWidth: window?.bounds.width) }
        if filmstrips {
            cfg.strips = true
            cfg.insetTop += 7       // (the tabs of the first row reach up out of it)
        }
        return cfg
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if metalView.frame != bounds { metalView.frame = bounds }
        defer { placeHeader() }
        let cfg = config()
        if scene == nil {
            let s = GridScene(cfg: cfg, level: initialLevel)
            s.onRestChanged = { [weak self] in self?.applyRestToScroll() }
            s.onContentHeightChanged = { [weak self] in self?.updateContentHeight() }
            s.selecting = selecting
            s.selected = selected
            s.engine.hasHeader = header != nil
            scene = s
            if let t = pendingTiles { pendingTiles = nil; s.setTiles(t) }
            applyRestToScroll()
            updateThumbnailSizes()
            drawWithLayout()
        } else if let s = scene {
            let c = s.engine.cfg
            if c.width != cfg.width || c.height != cfg.height || c.insetTop != cfg.insetTop || c.insetBottom != cfg.insetBottom || c.scale != cfg.scale || c.columns != cfg.columns {
                s.setConfig(cfg)
                if c.width != cfg.width || c.scale != cfg.scale { updateThumbnailSizes() }
                if !settledIn { drawWithLayout() }
            }
        }
    }

    /// While its page comes in, the grid is drawn in the same transaction as the layout: drawn a
    /// frame later, the page came in white.
    private func drawWithLayout() {
        guard window != nil, !tiles.isEmpty else { return }
        inLayout = true
        forceRedraw()
        inLayout = false
    }
    private var inLayout = false
    /// The page is there (its insets no longer move).
    var settledIn = false

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        needsDraw = true
    }

    // MARK: Content

    func setTiles(_ t: [ZoomGridTile], footer: String, animated: Bool = true) {
        foot.text = footer
        guard let scene else { pendingTiles = t; return }
        scene.setTiles(t, animated: animated)
        lastPrefetch = .nan
        let ids = Set(t.map(\.item.mediaId))
        if !selected.isSubset(of: ids) { selected = selected.intersection(ids) }
        redraw()
        updateAccessibility()
    }

    func selectAll(_ on: Bool) {
        selected = on ? Set(tiles.map(\.item.mediaId)) : []
        delegate?.mediaGridSelectionChanged(self)
    }

    /// Runs `work` (a removal) once the long-press menu has flown back to its tile, so the grid
    /// stays still until then; at once when no menu is open.
    func afterMenuCloses(_ work: @escaping () -> Void) {
        if menuDismissing || !menuOverlays.isEmpty { afterMenu.append(work) } else { work() }
    }

    private func redraw() { needsDraw = true }

    // MARK: Scroll view ↔ resting layout

    private func applyRestToScroll() {
        guard let scene else { return }
        let cfg = scene.engine.cfg, r = scene.engine.rest
        syncingScroll = true
        scrollView.contentInset = UIEdgeInsets(top: cfg.insetTop, left: 0, bottom: cfg.insetBottom, right: 0)
        scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: cfg.insetTop, left: 0, bottom: safeAreaInsets.bottom, right: 0)
        let h = scene.engine.contentHeight(level: r.level, phase: r.phase)
        scrollView.contentSize = CGSize(width: bounds.width, height: h)
        scrollView.contentOffset = CGPoint(x: 0, y: r.offset - cfg.insetTop)
        syncingScroll = false
        placeFooter(h)
        needsDraw = true
        updateAccessibility()
        onScrolled?()
    }

    private func updateContentHeight() {
        guard let scene else { return }
        let cfg = scene.engine.cfg, r = scene.engine.rest
        let h = scene.engine.contentHeight(level: r.level, phase: r.phase)
        syncingScroll = true
        scrollView.contentSize = CGSize(width: bounds.width, height: h)
        syncingScroll = false
        placeFooter(h)
        let maxOffset = scene.engine.maxOffset(level: r.level, phase: r.phase)
        let shown = scrollView.contentOffset.y + cfg.insetTop
        if r.offset > maxOffset + 0.5, shown <= maxOffset + 0.5 {
            // the scroll view has moved by itself as the page got shorter
            scene.engine.rest.offset = shown
        } else if r.offset > maxOffset + 0.5 {
            scrollView.setContentOffset(CGPoint(x: 0, y: maxOffset - cfg.insetTop), animated: true)
        }
        needsDraw = true
    }

    private func placeFooter(_ contentHeight: CGFloat) {
        footerLabel.frame = CGRect(x: 0, y: contentHeight + 14, width: bounds.width, height: Self.footerHeight - 14)
    }

    func scrollViewDidScroll(_ sv: UIScrollView) {
        placeHeader()
        guard !syncingScroll, let scene, !scene.engine.isZooming else { return }
        scene.engine.rest.offset = sv.contentOffset.y + scene.engine.cfg.insetTop
        onScrolled?()
        scene.realignBeforeTopShows()
        // drawn right away with the new offset — once per display frame (see `drawOnce`)
        drawOnce(CACurrentMediaTime())
    }

    /// One draw per display frame at most. A second draw in the same frame waits on the main
    /// thread for a free drawable — a whole frame — which made fast scrolling run at half rate
    /// whenever a thumbnail arrived during it; the extra request waits for the next frame.
    private var linkFrame = 0, drawnFrame = -1
    private func drawOnce(_ t: CFTimeInterval) {
        guard drawnFrame != linkFrame else { needsDraw = true; return }
        drawnFrame = linkFrame
        frameTime = t
        // (before drawing: an animation that ends in this frame asks for one more)
        needsDraw = false
        metalView.draw()
    }

    /// A touch during the release settle hands control straight to scrolling.
    func scrollViewWillBeginDragging(_ sv: UIScrollView) {
        if menuDismissing { releaseMenuPhoto() }
        guard let scene, scene.engine.isZooming else { return }
        scene.finishZoomNow()
        if !scene.engine.isZooming { zoomDidEnd() }
    }

    func scrollViewWillEndDragging(_ sv: UIScrollView, withVelocity v: CGPoint, targetContentOffset target: UnsafeMutablePointer<CGPoint>) {
        // a fling that will land near the top re-aligns now, while the content is flying
        guard let scene else { return }
        // (a fling re-aligns at once; only a grid let go almost at rest glides — `realignToTop`)
        if target.pointee.y + scene.engine.cfg.insetTop < scene.engine.cfg.height {
            scene.realignToTop(animated: abs(v.y) * 1000 < GridScene.glideBelow)
        }
    }

    func scrollViewShouldScrollToTop(_ sv: UIScrollView) -> Bool { scene?.realignToTop(animated: false); return true }
    func scrollViewDidEndDecelerating(_ sv: UIScrollView) { if (scene?.engine.rest.offset ?? 1) <= 0.5 { scene?.realignToTop() }; updateAccessibility() }
    func scrollViewDidEndDragging(_ sv: UIScrollView, willDecelerate d: Bool) { if !d { if (scene?.engine.rest.offset ?? 1) <= 0.5 { scene?.realignToTop() }; updateAccessibility() } }

    @objc private func frameTick(_ link: CADisplayLink) {
        guard let scene else { return }
        linkFrame += 1      // a new display frame: one draw allowed again
        if scene.isAnimating || needsDraw { drawOnce(link.targetTimestamp) }
        updateLinkRate()    // (after the draw: that is where a zoom or a removal ends)
        // a reflow (tiles deleted or restored) ends here: the accessibility elements are made then,
        // not while the tiles still move
        if wasAnimating && !scene.isAnimating { updateAccessibility() }
        wasAnimating = scene.isAnimating
    }
    private var wasAnimating = false

    // MARK: Pinch

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g === pinch && other === scrollView.panGestureRecognizer
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === drag {
            // only while selecting, and only a sideways start (vertical drags scroll)
            guard selecting, !isZooming else { return false }
            let v = drag.velocity(in: self)
            return abs(v.x) > abs(v.y)
        }
        return super.gestureRecognizerShouldBegin(g)
    }

    private var wasZooming = false
    private var pinchVelocity: CGFloat = 0

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard let scene, !scene.engine.items.isEmpty else { return }
        let f = g.location(in: metalView)
        let now = CACurrentMediaTime()
        switch g.state {
        case .began:
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
            scrollView.isScrollEnabled = false            // also cancels the pan in flight
            if !scene.engine.isZooming { scene.engine.rest.offset = scrollView.contentOffset.y + scene.engine.cfg.insetTop }
            g.scale = 1                                   // Photos measures scale from recognition, not touch-down
            scene.engine.smooths = true
            scene.engine.beginPinch(at: f, time: now)
            pinchVelocity = 0
            frameTime = now
            updateLinkRate()
            beginZoomUI()
        case .changed:
            guard scene.engine.zoom?.pinching == true else { return }
            // One finger lifted: the pinch is over. (The recognizer goes on with the other one, whose
            // place is not the middle of the two: the picture would jump there.)
            if g.numberOfTouches < 2 {
                scene.engine.release(velocity: pinchVelocity, scale: g.scale)
                scrollView.isScrollEnabled = true
                return
            }
            pinchVelocity = (pinchVelocity + g.velocity) / 2
            scene.engine.pinchChanged(scale: g.scale, finger: f)
        case .ended, .cancelled, .failed:
            scene.engine.release(velocity: pinchVelocity, scale: g.scale)
            scrollView.isScrollEnabled = true             // a new touch may scroll during the settle
        default:
            break
        }
    }

    private func beginZoomUI() {
        wasZooming = true
        UIView.animate(withDuration: 0.15) { self.footerLabel.alpha = 0 }
    }

    /// Called after a zoom has come to rest.
    private func zoomDidEnd() {
        wasZooming = false
        scrollView.isScrollEnabled = true
        setNeedsLayout()        // a size or inset change during the zoom was not taken (the scene was busy)
        UIView.animate(withDuration: 0.2) { self.footerLabel.alpha = 1 }
        updateAccessibility()
        delegate?.mediaGrid(self, didSettleAt: level)
    }

    // MARK: Frame

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let scene, let renderer else { return }
        let zooming = scene.engine.isZooming
        scene.frame(at: frameTime, into: &drawn)
        if zooming && !scene.engine.isZooming { zoomDidEnd() }
        if zooming, header != nil { placeHeader(); onHeaderMoved?() }
        let bg = UIColor.systemBackground.resolvedColor(with: traitCollection)
        let ph = UIColor.secondarySystemBackground.resolvedColor(with: traitCollection)
        renderer.placeholder = Self.simd(ph)
        // the header is a view of its own: while it is on screen, both reach the display together, and
        // zooming pictures end at its lower edge
        let under = header == nil ? 0 : headerRoom - scene.engine.offsetNow
        renderer.withViews = under > 0 || inLayout
        renderer.top = scene.engine.isZooming ? max(0, under) : 0
        renderer.veil = (veil, min(1, max(0, (scene.engine.offsetNow - veilFrom) / 40)))
        let c = Self.simd(bg)
        renderer.draw(drawn, picture: scene.filmstrips ? scene.picture : nil, in: metalView, scale: scale, background: MTLClearColor(red: Double(c.x), green: Double(c.y), blue: Double(c.z), alpha: 1)) { key in
            scene.tile(key: key).map { ($0.item, $0.count, scene.isSelected(key: key), $0.favorited) }
        }
        prefetch()
    }

    private var lastPrefetch: CGFloat = .nan
    /// At rest, the small thumbnails of two screens above and below are made ready, again each
    /// time the grid has moved a third of a screen.
    private func prefetch() {
        guard let scene, let renderer, !scene.isAnimating else { return }
        let r = scene.engine.rest
        guard lastPrefetch.isNaN || abs(r.offset - lastPrefetch) > scene.engine.cfg.height / 3 else { return }
        lastPrefetch = r.offset
        renderer.thumbnails.prefetch(scene.nearbyKeys(screens: 2).compactMap { scene.tile(key: $0)?.item })
    }

    /// Thumbnail sizes follow the levels; a whole new set is put on disk in the background.
    private func updateThumbnailSizes() {
        guard let scene, let renderer else { return }
        // by the window's width: a sidebar opening beside the grid keeps the pictures it has
        var cfg = scene.engine.cfg
        cfg.width = window?.bounds.width ?? cfg.width
        guard renderer.setThumbnailSizes(cfg) else { return }
        lastPrefetch = .nan
    }
    private static func simd(_ c: UIColor) -> SIMD4<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD4(Float(r), Float(g), Float(b), 1)
    }

    // MARK: Tap and drag selection

    private func index(at p: CGPoint) -> Int? {
        guard let scene, !scene.isAnimating else { return nil }
        return scene.engine.restIndex(at: p)
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: metalView)
        guard let i = index(at: p) else { return }
        if selecting {
            toggle(i)
        } else {
            delegate?.mediaGrid(self, didTap: i)
        }
    }

    private func toggle(_ i: Int) {
        guard let id = scene?.tile(at: i)?.item.mediaId else { return }
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
        delegate?.mediaGridSelectionChanged(self)
    }

    private var dragStart: Int?
    private var dragSelects = true
    private var dragBase: Set<String> = []

    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        let p = g.location(in: metalView)
        switch g.state {
        case .began:
            guard let i = index(at: p), let id = scene?.tile(at: i)?.item.mediaId else { return }
            dragStart = i
            dragBase = selected
            dragSelects = !selected.contains(id)
            fallthrough
        case .changed:
            guard let s = dragStart, let i = index(at: p) else { return }
            let ids = Set(tiles[min(s, i)...max(s, i)].map(\.item.mediaId))
            selected = dragSelects ? dragBase.union(ids) : dragBase.subtracting(ids)
            delegate?.mediaGridSelectionChanged(self)
        default:
            dragStart = nil
        }
    }

    // MARK: Dragging out

    func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
        guard let i = index(at: session.location(in: metalView)), let keys = scene?.engine.items, keys.indices.contains(i),
              let export = delegate?.mediaGrid(self, dragFrom: i) else { return [] }
        let items = export.dragItems()
        items.first?.localObject = NSNumber(value: keys[i])
        return items
    }

    func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: any UIDragSession) -> UITargetedDragPreview? {
        // (one picture for the whole batch; the system counts the rest)
        guard let key = (item.localObject as? NSNumber)?.intValue, let scene, let i = scene.engine.items.firstIndex(of: key), let tile = scene.tile(key: key) else { return nil }
        let frame = metalView.convert(scene.engine.restFrame(i, scene.engine.rest), to: scrollView)
        let iv = UIImageView(image: renderer?.thumbnails.image(for: tile.item).map { UIImage(cgImage: $0) })
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.frame = CGRect(origin: .zero, size: frame.size)
        return UITargetedDragPreview(view: iv, parameters: UIDragPreviewParameters(), target: UIDragPreviewTarget(container: scrollView, center: CGPoint(x: frame.midX, y: frame.midY)))
    }

    // MARK: Long-press menu

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let scene, let i = index(at: interaction.view!.convert(location, to: metalView)),
              let tile = scene.tile(at: i), let menu = delegate?.mediaGrid(self, menuFor: i) else { return nil }
        let item = tile.item
        let key = scene.engine.items[i]
        // one of several selected: all of them come, in a pile with their number, as in Photos
        if selecting, selected.count > 1, selected.contains(item.mediaId) {
            var here: [Tile] = []
            scene.engine.restTiles(scene.engine.rest, into: &here)
            let others = here.filter { t in t.photo != key && t.y < bounds.height && t.y + t.side > 0 && scene.tile(key: t.photo).map { selected.contains($0.item.mediaId) } == true }
            let c = UIContextMenuConfiguration(identifier: NSNumber(value: key), previewProvider: nil) { _ in menu }
            c.secondaryItemIdentifiers = Set(others.map { NSNumber(value: $0.photo) })
            c.badgeCount = tiles.reduce(0) { $0 + (selected.contains($1.item.mediaId) ? $1.count : 0) }
            return c
        }
        let start = MediaLoader.shared.anyCached(item, near: 600) ?? renderer?.thumbnails.image(for: item).map { UIImage(cgImage: $0) }
        return UIContextMenuConfiguration(identifier: NSNumber(value: key), previewProvider: { [weak self] in
            GridPreviewController(item: item, placeholder: start, bounds: self?.window?.bounds ?? UIScreen.main.bounds)
        }) { _ in menu }
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        guard let key = (identifier as? NSNumber)?.intValue, let overlay = makeOverlay(key: key) else { return nil }
        let p = UIPreviewParameters()
        p.visiblePath = outline(of: key, in: overlay.bounds)
        return UITargetedPreview(view: overlay, parameters: p)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        // the menu flies back to the tile's place, which has not moved (a removal waits for this)
        guard let key = (identifier as? NSNumber)?.intValue, let overlay = menuOverlays[key] else { return nil }
        let p = UIPreviewParameters()
        p.visiblePath = outline(of: key, in: overlay.bounds)
        return UITargetedPreview(view: overlay, parameters: p)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                animator: (any UIContextMenuInteractionAnimating)?) {
        menuDismissing = true
        let finish = { [weak self] in
            guard let self else { return }
            self.menuDismissing = false
            // draw the tile back into the grid first and drop the stand-in a frame later, so no
            // frame shows neither
            self.scene?.engine.hidden = []
            self.frameTime = CACurrentMediaTime()
            self.metalView.draw()
            let overlays = self.menuOverlays.values
            self.menuOverlays = [:]
            DispatchQueue.main.async {
                overlays.forEach { $0.removeFromSuperview() }
                let work = self.afterMenu
                self.afterMenu = []
                work.forEach { $0() }
            }
        }
        if let animator { animator.addCompletion(finish) } else { finish() }
    }

    /// Scrolling while the menu is still flying back: UIKit aims at where the tile was and does
    /// not follow the scroll, so the tile goes back to the grid now and the stand-in fades out.
    private func releaseMenuPhoto() {
        guard scene?.engine.hidden.isEmpty == false else { return }
        scene?.engine.hidden = []
        frameTime = CACurrentMediaTime()
        metalView.draw()
        UIView.animate(withDuration: 0.12) { self.menuOverlays.values.forEach { $0.alpha = 0 } }
    }

    /// A tile's corners: how round, and which of them (the others are square or nearly so).
    private func corners(_ index: Int, _ frame: CGRect) -> (radius: CGFloat, which: CACornerMask) {
        guard let scene else { return (0, []) }
        var r = scene.engine.radii(x: frame.minX, side: frame.width, leftEdge: frame.minX < 0.5, rightEdge: frame.maxX > scene.engine.cfg.width - 0.5)
        if let post = scene.tile(at: index)?.post, scene.filmstrips {
            r = Filmstrips.radii(first: post.index == 0, last: post.index == post.count - 1, FilmstripSizes(cell: scene.engine.cfg.side(scene.engine.rest.level)))
        }
        let most = max(r.0, r.1)
        var c: CACornerMask = []
        if r.0 > 0, r.0 == most { c.formUnion([.layerMinXMinYCorner, .layerMinXMaxYCorner]) }
        if r.1 > 0, r.1 == most { c.formUnion([.layerMaxXMinYCorner, .layerMaxXMaxYCorner]) }
        return (most, c)
    }

    private func outline(of key: Int, in r: CGRect) -> UIBezierPath {
        guard filmstrips, let scene, let i = scene.engine.items.firstIndex(of: key) else { return UIBezierPath(roundedRect: r, cornerRadius: GridConfig.cornerRadius) }
        let (radius, which) = corners(i, scene.engine.restFrame(i, scene.engine.rest))
        var round: UIRectCorner = []
        if which.contains(.layerMinXMinYCorner) { round.formUnion([.topLeft, .bottomLeft]) }
        if which.contains(.layerMaxXMinYCorner) { round.formUnion([.topRight, .bottomRight]) }
        return UIBezierPath(roundedRect: r, byRoundingCorners: round, cornerRadii: CGSize(width: radius, height: radius))
    }

    /// A UIKit stand-in for the lifted tile, exactly over it, inside the scroll view (it moves
    /// with the grid if scrolling starts while the menu flies back); the grid stops drawing it.
    private func makeOverlay(key: Int) -> UIImageView? {
        guard let scene, let index = scene.engine.items.firstIndex(of: key), let tile = scene.tile(key: key) else { return nil }
        var frame = scene.engine.restFrame(index, scene.engine.rest)
        menuOverlays[key]?.removeFromSuperview()
        let iv = UIImageView(image: renderer?.thumbnails.image(for: tile.item).map { UIImage(cgImage: $0) })
        iv.backgroundColor = .secondarySystemBackground
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.frame = metalView.convert(frame, to: scrollView)
        scrollView.addSubview(iv)
        menuOverlays[key] = iv
        scene.engine.hidden.insert(key)
        needsDraw = true
        return iv
    }

    /// Pure geometry + thumbnail snapshot for the custom Apple Photos-style viewer transition.
    /// Does not add any subview to the Metal grid or hand any grid view to UIKit.
    func transitionInfo(for mediaId: String, in coordinateSpace: UICoordinateSpace, scrollToVisible: Bool = false) -> GridTileTransitionInfo? {
        guard let scene, let index = scene.tiles.firstIndex(where: { $0.item.mediaId == mediaId }) else { return nil }
        let visible = bounds.inset(by: scrollView.adjustedContentInset)
        var frame = scene.engine.restFrame(index, scene.engine.rest)
        if scrollToVisible, !visible.isEmpty, (frame.minY < visible.minY || frame.maxY > visible.maxY) {
            let cfg = scene.engine.cfg
            let r = scene.engine.rest
            var nextOffset = r.offset
            if frame.minY < visible.minY {
                nextOffset -= (visible.minY - frame.minY) + 12
            } else if frame.maxY > visible.maxY {
                nextOffset += (frame.maxY - visible.maxY) + 12
            }
            let maxOffset = scene.engine.maxOffset(level: r.level, phase: r.phase)
            let clamped = min(max(nextOffset, 0), maxOffset)
            scene.engine.rest.offset = clamped
            syncingScroll = true
            scrollView.contentOffset = CGPoint(x: 0, y: clamped - cfg.insetTop)
            syncingScroll = false
            frameTime = CACurrentMediaTime()
            needsDraw = false
            metalView.draw()
            frame = scene.engine.restFrame(index, scene.engine.rest)
        }
        guard frame.intersects(visible) else { return nil }
        let item = scene.tiles[index].item
        // On open (`!scrollToVisible`), decode the crisp uncropped image (cached in MediaLoader so
        // ZoomPage reuses it immediately) instead of the square-cropped low-res Metal atlas tile.
        let img: UIImage?
        if !scrollToVisible {
            let maxPx: CGFloat = item.kind == .video ? 1280 : 2048
            img = MediaLoader.shared.loadSync(item, maxPixel: maxPx)
                ?? renderer?.thumbnails.image(for: item).map { UIImage(cgImage: $0) }
        } else {
            img = MediaLoader.shared.anyCached(item, near: 2048)
                ?? renderer?.thumbnails.image(for: item).map { UIImage(cgImage: $0) }
        }
        // (against the edge of the screen a tile has square corners)
        let round = corners(index, frame)
        return GridTileTransitionInfo(
            mediaId: mediaId,
            frame: metalView.convert(frame, to: coordinateSpace),
            cornerRadius: scene.filmstrips ? round.radius : GridConfig.cornerRadius,
            image: img,
            corners: round.which
        )
    }

    /// Hides or reveals one tile in the Metal renderer during a viewer transition (matching Apple
    /// Photos' `setHiddenAssetReferences:`) and redraws synchronously to prevent double-image flashes.
    func setHiddenMediaId(_ mediaId: String?) {
        guard let scene else { return }
        if let mediaId, let index = scene.tiles.firstIndex(where: { $0.item.mediaId == mediaId }),
           index < scene.engine.items.count {
            let key = scene.engine.items[index]
            if scene.engine.hidden != [key] {
                scene.engine.hidden = [key]
                frameTime = CACurrentMediaTime()
                needsDraw = false
                metalView.draw()
            }
        } else if menuOverlays.isEmpty, !scene.engine.hidden.isEmpty {
            scene.engine.hidden = []
            frameTime = CACurrentMediaTime()
            needsDraw = false
            metalView.draw()
        }
    }

    // MARK: Accessibility

    /// The tiles on screen, as buttons (selected ones marked), in reading order.
    private func updateAccessibility() {
        guard let scene, !scene.isAnimating else { return }
        var out: [Tile] = []
        scene.engine.restTiles(scene.engine.rest, into: &out)
        var els: [UIAccessibilityElement] = []
        for t in out.sorted(by: { $0.index < $1.index }) {
            guard let tile = scene.tile(key: t.photo) else { continue }
            let f = CGRect(x: t.x, y: t.y, width: t.side, height: t.side)
            guard f.intersects(bounds) else { continue }
            let e = UIAccessibilityElement(accessibilityContainer: scrollView)
            e.accessibilityFrameInContainerSpace = metalView.convert(f, to: scrollView)
            e.accessibilityIdentifier = tile.item.kind == .video ? "grid-video" : "grid-photo"
            e.accessibilityLabel = (tile.item.kind == .video ? L("place.videos") : L("place.photos")) + (tile.count > 1 ? L("grid.tile.postCount", tile.count) : "")
                + (tile.post.map { $0.count > 1 ? L("grid.tile.inPost", $0.index + 1, $0.count) : "" } ?? "")
            let sel = selecting && selected.contains(tile.item.mediaId)
            e.accessibilityTraits = sel ? [.button, .selected] : .button
            els.append(e)
        }
        scrollView.accessibilityElements = [header].compactMap { $0 } + els + [footerLabel]
    }
}

/// The long-press preview: the whole media, never cropped, at one large size whatever the grid's
/// column count. As in Photos: 16 points of room on both sides, and no higher than the screen is wide.
final class GridPreviewController: UIViewController {
    private let item: FeedItem
    private let imageView = UIImageView()
    private let area: CGSize

    init(item: FeedItem, placeholder: UIImage?, bounds: CGRect) {
        self.item = item
        let w = min(bounds.width, bounds.height)
        area = CGSize(width: w - 32, height: min(w, bounds.height * 0.7))
        super.init(nibName: nil, bundle: nil)
        imageView.image = placeholder
        fit(placeholder?.size)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func fit(_ size: CGSize?) {
        guard let size, size.width > 0, size.height > 0 else { preferredContentSize = CGSize(width: area.width, height: area.width); return }
        let k = min(area.width / size.width, area.height / size.height)
        preferredContentSize = CGSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground
        view.accessibilityIdentifier = "gridPreview"
        imageView.contentMode = .scaleAspectFit
        imageView.frame = view.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(imageView)
        if item.kind == .video {
            let play = UIImageView(image: UIImage(systemName: "play.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 44)))
            play.tintColor = .white
            play.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(play)
            NSLayoutConstraint.activate([play.centerXAnchor.constraint(equalTo: view.centerXAnchor), play.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        }
        let px = max(area.width, area.height) * (view.window?.screen.scale ?? 3)
        MediaLoader.shared.load(item, maxPixel: px) { [weak self] img in
            guard let self, let img else { return }
            self.imageView.image = img
            self.fit(img.size)
        }
    }
}
