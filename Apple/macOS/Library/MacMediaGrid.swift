import SwiftUI
import AppKit
import IOSurface
import MetalKit

/// Pure geometry + crisp uncropped image for the Apple Photos-style macOS grid viewer transition.
struct MacGridTileTransitionInfo {
    let mediaId: String
    let frameInWindow: NSRect
    let cornerRadius: CGFloat
    let image: NSImage?
    /// Which corners are round there (a feed card's media rounds only the card's own top corners),
    /// so the way back into it lands with the same shape instead of snapping square.
    var corners: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
}

protocol MacMediaGridDelegate: AnyObject {
    func mediaGrid(_ g: MacMediaGridView, didOpen index: Int)
    func mediaGrid(_ g: MacMediaGridView, menuFor index: Int) -> NSMenu?
    func mediaGrid(_ g: MacMediaGridView, didSettleAt level: Int)
    func mediaGridSelectionChanged(_ g: MacMediaGridView)
    /// ⌫, "." and Escape on what is selected.
    func mediaGridDelete(_ g: MacMediaGridView)
    func mediaGridFavorite(_ g: MacMediaGridView)
    /// The files that go along when the media at `index` is dragged out of the window.
    func mediaGrid(_ g: MacMediaGridView, dragFrom index: Int) -> DragExport?
}

/// The zoomable media grid on the Mac — the same grid as `MediaGridView` on iOS, on the same
/// measured engine (`ZoomEngine`, research/FINDINGS.md) and Metal renderer:
///  * a `MTKView` draws every tile; a transparent `NSScrollView` on top gives the scrolling
///    (momentum, elastic edges, the scroller) and receives the trackpad. Each scroll frame is
///    drawn at once with the new offset; a display link drives zooms and animations.
///  * pinch the trackpad to zoom between the three levels exactly as on the phone (the pointer
///    is the fingers); a two-finger double tap, ⌘+ / ⌘− or the … menu go one level. Scrolling
///    during the settle ends it at once.
///  * as in Photos: a click selects a media (⌘-click adds or removes one, ⇧-click a range, a
///    click beside the tiles clears), a double click opens it, and a drag takes the selection out
///    of the app. Only in the bin a click adds or removes one and a drag across tiles selects;
///    right-click gives the same menu as a long press on iOS.
final class MacMediaGridView: NSView {
    weak var delegate: MacMediaGridDelegate?
    private let metalView = MTKView()
    /// While the width moves: the frame for this very layout, shown in the same transaction as the
    /// sidebar's own movement (a drawable reaches the screen a frame or more after it).
    private let movingPicture = NSView()
    private var surfaces: [(surface: IOSurface, texture: MTLTexture)] = []
    private var shownSurface: IOSurface?
    private let scrollView = GridScrollView()
    private let document = GridDocumentView()
    let foot = GridFootModel()
    private lazy var footerLabel: NSView = {
        let v = NSHostingView(rootView: GridFoot(model: foot))
        v.safeAreaRegions = []
        v.sizingOptions = []
        return v
    }()
    private var renderer: GridRenderer?
    private(set) var scene: GridScene?
    private var drawn: [Tile] = []
    private var link: CADisplayLink?
    private var isActive = true
    private var needsDraw = true
    private var frameTime: CFTimeInterval = CACurrentMediaTime()
    private var syncingScroll = false
    private var pendingTiles: [ZoomGridTile]?
    fileprivate var lastPrefetch: CGFloat = .nan
    static let footerHeight: CGFloat = 84

    var tiles: [ZoomGridTile] { scene?.tiles ?? pendingTiles ?? [] }
    /// The bin: a click adds or removes one, and nothing can be dragged out.
    var isBin = false
    var selected: Set<String> = [] { didSet { scene?.selected = selected; needsDraw = true } }
    var initialLevel = 2
    var level: Int { scene?.engine.rest.level ?? initialLevel }
    var levelCount: Int { scene?.engine.cfg.levels ?? 4 }
    var columns: Int { scene.map { $0.engine.cfg.columns[$0.engine.rest.level] } ?? 0 }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityIdentifier("mediaGrid")
        metalView.device = MTLCreateSystemDefaultDevice()
        metalView.colorPixelFormat = .bgra8Unorm      // blend in sRGB-encoded space, as Photos does
        metalView.isPaused = true
        metalView.enableSetNeedsDisplay = false
        metalView.delegate = self
        addSubview(metalView)
        // The picture is as wide as the window and stays against the grid's right edge. A sidebar
        // moving only slides it: there is no drawable to make again on each frame, and the
        // window's edge never shows a cut column or empty strip. The part past the left edge is
        // under the sidebar's glass (the pane reaches under it): what a zoom carries past the
        // edge shows through the glass, as in Photos; at rest it is only the grid's background.
        clipsToBounds = false
        metalView.wantsLayer = true
        metalView.layer?.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "transform": NSNull()]
        movingPicture.wantsLayer = true
        movingPicture.layerContentsRedrawPolicy = .never
        movingPicture.layer?.isOpaque = true
        movingPicture.layer?.contentsGravity = .resize
        movingPicture.layer?.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "hidden": NSNull()]
        movingPicture.isHidden = true
        addSubview(movingPicture)
        renderer = GridRenderer(view: metalView, budgetMB: 400)
        renderer?.thumbnails.onLoaded = { [weak self] in self?.needsDraw = true }
        renderer?.thumbnails.onFailed = { MacMediaLoader.shared.reportIfBroken($0) }

        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.verticalScrollElasticity = .allowed
        scrollView.documentView = document
        scrollView.autoresizingMask = [.width, .height]
        scrollView.grid = self
        document.grid = self
        addSubview(scrollView)
        document.addSubview(footerLabel)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for n in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.removeObserver(self, name: n, object: nil)
            if let window { NotificationCenter.default.addObserver(self, selector: #selector(focusChanged), name: n, object: window) }
        }
        if window != nil, isActive, link == nil {
            let l = displayLink(target: self, selector: #selector(frameTick(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        } else if window == nil {
            link?.invalidate()
            link = nil
            surfaces = []
        }
        needsLayout = true
        needsDraw = true
    }

    /// Pauses or resumes the display link while this grid stays cached in the window hierarchy.
    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            if window != nil, link == nil {
                let l = displayLink(target: self, selector: #selector(frameTick(_:)))
                l.add(to: .main, forMode: .common)
                link = l
            }
            needsLayout = true
            needsDraw = true
        } else {
            link?.invalidate()
            link = nil
            surfaces = []
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDraw = true
    }

    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }

    /// The width is moving: each frame is shown with the view's own new size.
    private var widthMoving = false
    private var widthSettled: DispatchWorkItem?
    private func widthChanged() {
        widthMoving = true
        movingPicture.isHidden = false
        widthSettled?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.widthMoving = false
            self.updateThumbnailSizes()
            // the view's own picture takes over once it is on the screen
            self.metalView.draw()
            self.needsDraw = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, !self.widthMoving else { return }
                self.movingPicture.isHidden = true
                self.movingPicture.layer?.contents = nil
                self.shownSurface = nil
                self.surfaces = Array(self.surfaces.prefix(3))
            }
        }
        widthSettled = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// A surface nothing is showing: the window server still holds the last frames for a while,
    /// and drawing into one of those would put a wrong picture on the screen.
    private func nextSurface() -> (surface: IOSurface, texture: MTLTexture)? {
        guard let device = metalView.device else { return nil }
        let w = Int((metalView.bounds.width * scale).rounded()), h = Int((metalView.bounds.height * scale).rounded())
        guard w > 0, h > 0 else { return nil }
        if surfaces.first.map({ $0.surface.width != w || $0.surface.height != h }) ?? false { surfaces = [] }
        if let free = surfaces.first(where: { !$0.surface.isInUse && $0.surface !== shownSurface }) { return free }
        // the colours of the view's own picture: nothing may shift when one takes over from the other
        let color = (metalView.colorspace ?? CGColorSpace(name: CGColorSpace.sRGB))?.copyPropertyList()
        guard let surface = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
        if let color { IOSurfaceSetValue(surface as IOSurfaceRef, kIOSurfaceColorSpace, color) }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let texture = device.makeTexture(descriptor: d, iosurface: surface as IOSurfaceRef, plane: 0) else { return nil }
        surfaces.append((surface, texture))
        return surfaces.last
    }

    private func drawMovingPicture() {
        guard let renderer, let next = nextSurface() else { return }
        renderer.target = next.texture
        needsDraw = false
        metalView.draw()
        renderer.target = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        movingPicture.layer?.contents = next.surface
        shownSurface = next.surface
        CATransaction.commit()
    }

    private func config() -> GridConfig {
        var cfg = GridConfig(width: bounds.width, height: bounds.height, scale: scale,
                             insetTop: safeAreaInsets.top, insetBottom: Self.footerHeight, count: 0)
        cfg.columns = GridConfig.columns(forWidth: bounds.width, windowWidth: window?.frame.width)
        // always the width's exact share: where a sidebar's movement ends is where the tiles stay
        cfg.exactness = 1
        return cfg
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let pictureWidth = max(bounds.width, window?.contentView?.bounds.width ?? 0)
        metalView.frame = NSRect(x: bounds.width - pictureWidth, y: 0, width: pictureWidth, height: bounds.height)
        movingPicture.frame = metalView.frame
        renderer?.contentWidth = bounds.width
        CATransaction.commit()
        // the scrolling starts below the toolbar: the system puts no soft fade over a scroll view
        // that does not reach under it (the page has a blur bar of its own there)
        let top = min(safeAreaInsets.top, bounds.height)
        scrollView.frame = NSRect(x: 0, y: top, width: bounds.width, height: bounds.height - top)
        guard bounds.width > 0, bounds.height > 0 else { return }
        // (dragging the window's edge has no sidebar to keep up with)
        // (a sidebar's movement counts as a live resize of this view, but not of the window)
        let windowDragged = window?.inLiveResize == true
        if let s = scene, s.engine.cfg.width != bounds.width, !windowDragged { widthChanged() }
        let cfg = config()
        if scene == nil {
            let s = GridScene(cfg: cfg, level: initialLevel)
            s.onRestChanged = { [weak self] in self?.applyRestToScroll() }
            s.onContentHeightChanged = { [weak self] in self?.updateContentHeight() }
            s.selected = selected
            scene = s
            if let t = pendingTiles { pendingTiles = nil; s.setTiles(t) }
            applyRestToScroll()
            updateThumbnailSizes()
        } else if let s = scene {
            let c = s.engine.cfg
            if c.width != cfg.width || c.height != cfg.height || c.insetTop != cfg.insetTop || c.insetBottom != cfg.insetBottom || c.scale != cfg.scale || c.exactness != cfg.exactness {
                s.setConfig(cfg)
                if c.scale != cfg.scale { updateThumbnailSizes() }
                if widthMoving { drawMovingPicture() } else if windowDragged { metalView.draw(); needsDraw = false }
            }
        }
    }

    // MARK: Content

    func setTiles(_ t: [ZoomGridTile], footer: String, animated: Bool = true) {
        foot.text = footer
        guard let scene else { pendingTiles = t; return }
        scene.setTiles(t, animated: animated)
        lastPrefetch = .nan
        let ids = Set(t.map(\.item.mediaId))
        if !selected.isSubset(of: ids) { selected = selected.intersection(ids) }
        needsDraw = true
    }

    func selectAll(_ on: Bool) {
        resting = false
        selected = on ? Set(tiles.map(\.item.mediaId)) : []
        delegate?.mediaGridSelectionChanged(self)
    }

    // MARK: Scroll view ↔ resting layout

    /// The scroll offset in the engine's terms: the content y at the top inset line.
    private var offset: CGFloat { scrollView.contentView.bounds.origin.y }

    private func applyRestToScroll() {
        guard let scene else { return }
        let cfg = scene.engine.cfg, r = scene.engine.rest
        syncingScroll = true
        scrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: cfg.insetBottom, right: 0)
        let h = cfg.contentHeight(level: r.level, phase: r.phase)
        document.frame = NSRect(x: 0, y: 0, width: cfg.width, height: max(h, 1))
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: r.offset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        syncingScroll = false
        placeFooter(h)
        needsDraw = true
    }

    private func updateContentHeight() {
        guard let scene else { return }
        let cfg = scene.engine.cfg, r = scene.engine.rest
        let h = cfg.contentHeight(level: r.level, phase: r.phase)
        syncingScroll = true
        document.frame.size.height = max(h, 1)
        syncingScroll = false
        placeFooter(h)
        let maxOffset = cfg.maxOffset(level: r.level, phase: r.phase)
        if r.offset > maxOffset + 0.5, offset <= maxOffset + 0.5 {
            // the scroll view has moved by itself as the page got shorter
            scene.engine.rest.offset = offset
        } else if r.offset > maxOffset + 0.5 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.3
                ctx.timingFunction = .springy
                scrollView.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: maxOffset))
            }
        }
        needsDraw = true
    }

    private func placeFooter(_ contentHeight: CGFloat) {
        footerLabel.frame = NSRect(x: 0, y: contentHeight + 14, width: bounds.width, height: Self.footerHeight - 14)
    }

    @objc private func scrolled() {
        guard !syncingScroll, let scene, !scene.engine.isZooming else { return }
        scene.engine.rest.offset = offset
        scene.realignBeforeTopShows()
        if scene.engine.rest.offset <= 0.5 { scene.realignToTop() }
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

    /// A scroll starting during the release settle hands control straight to scrolling.
    fileprivate func scrollWillBegin() {
        guard let scene, scene.engine.isZooming, !(scene.engine.zoom?.pinching == true) else { return }
        scene.finishZoomNow()
        if !scene.engine.isZooming { zoomDidEnd() }
    }

    @objc private func frameTick(_ l: CADisplayLink) {
        guard let scene else { return }
        linkFrame += 1      // a new display frame: one draw allowed again
        #if DEBUG
        bench?.tick(self, l)
        #endif
        if stepZoom != nil { advanceStep(l.targetTimestamp) }
        if scene.isAnimating || needsDraw { drawOnce(l.targetTimestamp) }
    }

    // MARK: Pinch (trackpad)

    private var pinchScale: CGFloat = 1
    private var pinchSamples: [(t: CFTimeInterval, s: CGFloat)] = []

    fileprivate func magnify(_ e: NSEvent) {
        guard let scene, !scene.engine.items.isEmpty else { return }
        let f = convert(e.locationInWindow, from: nil)
        let now = CACurrentMediaTime()
        switch e.phase {
        case .began:
            stepZoom = nil
            if !scene.engine.isZooming { scene.engine.rest.offset = offset }
            pinchScale = 1
            pinchSamples = [(now, 1)]
            scene.engine.smooths = true
            scene.engine.beginPinch(at: f, time: now)
            frameTime = now
            beginZoomUI()
        case .changed:
            guard (scene.engine.zoom?.pinching == true) else { return }
            pinchScale *= pow(max(0.1, 1 + e.magnification), GridConfig.trackpadDamping)
            pinchSamples.append((now, pinchScale))
            pinchSamples.removeAll { now - $0.t > 0.12 }
            scene.engine.pinchChanged(scale: pinchScale, finger: f)
        case .ended, .cancelled:
            guard (scene.engine.zoom?.pinching == true) else { return }
            var v: CGFloat = 0
            if let first = pinchSamples.first, now - first.t > 0.01 { v = (pinchScale - first.s) / CGFloat(now - first.t) }
            if now - (pinchSamples.last?.t ?? 0) > 0.08 { v = 0 }     // the fingers stopped before lifting
            scene.engine.release(velocity: v, scale: pinchScale)
        default:
            break
        }
    }

    private func beginZoomUI() {
        scrollView.isZooming = true
        footerLabel.animator().alphaValue = 0
    }

    private func zoomDidEnd() {
        scrollView.isZooming = false
        needsLayout = true      // a size or inset change during the zoom was not taken (the scene was busy)
        footerLabel.animator().alphaValue = 1
        delegate?.mediaGrid(self, didSettleAt: level)
    }

    /// One level in (−1) or out (+1) about the middle, as a short pinch (keys, menus).
    private var stepZoom: (to: CGFloat, start: CFTimeInterval, finger: CGPoint)?
    func step(_ delta: Int) {
        guard let scene, !scene.isBusy, !scene.engine.items.isEmpty else { return }
        let r = scene.engine.rest, cfg = scene.engine.cfg
        let target = min(max(r.level - delta, 0), cfg.levels - 1)
        guard target != r.level else { return }
        let mid = CGPoint(x: bounds.midX, y: (bounds.height - cfg.insetBottom) / 2)
        scene.engine.rest.offset = offset
        let now = CACurrentMediaTime()
        scene.engine.beginPinch(at: mid, time: now)
        beginZoomUI()
        stepZoom = (cfg.side(target) / cfg.side(r.level), now, mid)
    }

    private func advanceStep(_ now: CFTimeInterval) {
        guard let s = stepZoom, let scene else { return }
        let t = CGFloat(min(1, (now - s.start) / 0.3))
        let e = 1 - pow(1 - t, 3)
        scene.engine.pinchChanged(scale: pow(s.to, e), finger: s.finger)
        if t >= 1 { stepZoom = nil; scene.engine.release(velocity: 0, scale: s.to) }
    }

    /// Two-finger double tap: one level in, or back out from the biggest.
    fileprivate func smartMagnify() { step(level < levelCount - 1 ? -1 : 1) }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, window?.firstResponder === document else {
            return super.performKeyEquivalent(with: e)
        }
        switch e.charactersIgnoringModifiers {
        case "=", "+": step(-1); return true
        case "-": step(1); return true
        default: return super.performKeyEquivalent(with: e)
        }
    }

    // MARK: The viewer opens from a tile and goes back to it

    func viewerSourceFrame(for mediaId: String) -> NSRect? {
        guard window != nil, let scene,
              let index = scene.tiles.firstIndex(where: { $0.item.mediaId == mediaId }) else { return nil }
        let frame = scene.engine.restFrame(index, scene.engine.rest)
        guard frame.intersects(visibleRect) else { return nil }
        return convert(frame, to: nil)
    }

    /// Pure geometry + crisp uncropped image for the Apple Photos-style viewer transition.
    /// When `scrollToVisible` is true (on dismiss), scrolls the grid minimally so a tile paged to
    /// inside the viewer is visible before flying back into it.
    func transitionInfo(for mediaId: String, scrollToVisible: Bool) -> MacGridTileTransitionInfo? {
        guard window != nil, let scene,
              let index = scene.tiles.firstIndex(where: { $0.item.mediaId == mediaId }) else { return nil }
        let topInset = min(safeAreaInsets.top, bounds.height)
        let visible = NSRect(x: 0, y: topInset, width: bounds.width, height: max(0, bounds.height - topInset))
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
            let maxOffset = cfg.maxOffset(level: r.level, phase: r.phase)
            let clamped = min(max(nextOffset, 0), maxOffset)
            scene.engine.rest.offset = clamped
            syncingScroll = true
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            syncingScroll = false
            metalView.draw()
            needsDraw = false
            frame = scene.engine.restFrame(index, scene.engine.rest)
        }
        guard frame.intersects(visible) else { return nil }
        let item = scene.tiles[index].item
        let img: NSImage?
        if !scrollToVisible {
            let maxPx: CGFloat = item.kind == .video ? 1280 : 2048
            img = MacMediaLoader.shared.loadSync(item, maxPixel: maxPx)
                ?? renderer?.thumbnails.image(for: item).map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        } else {
            img = MacMediaLoader.shared.anyCached(item, near: 2048)
                ?? renderer?.thumbnails.image(for: item).map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        }
        return MacGridTileTransitionInfo(
            mediaId: mediaId,
            frameInWindow: convert(frame, to: nil),
            cornerRadius: GridConfig.cornerRadius,
            image: img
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
                metalView.draw()
                needsDraw = false
            }
        } else if !scene.engine.hidden.isEmpty {
            scene.engine.hidden = []
            metalView.draw()
            needsDraw = false
        }
    }

    /// The viewer goes back to `id`: that one is selected and on screen, and its frame is grey
    /// until the grid is used again (as in Photos). The arrows work from it at once.
    func comeBack(to id: String) {
        window?.makeFirstResponder(document)
        guard let scene, let i = tiles.firstIndex(where: { $0.item.mediaId == id }) else { return }
        if !isBin { selected = [tiles[i].item.mediaId]; anchor = i; resting = true; delegate?.mediaGridSelectionChanged(self) }
        let cfg = scene.engine.cfg, r = scene.engine.rest, f = scene.engine.restFrame(i, r)
        guard !scene.isAnimating, f.minY < cfg.insetTop || f.maxY > bounds.height else { return }
        let top = max(0, cfg.maxOffset(level: r.level, phase: r.phase))
        scroll(to: min(max(0, r.offset + f.midY - (cfg.insetTop + bounds.height) / 2), top), of: top)
    }

    /// The keyboard works on the grid from now on.
    func focus() { window?.makeFirstResponder(document) }
    private var resting = false { didSet { needsDraw = true } }
    /// The selection's frame is blue while the keyboard works on the grid, grey otherwise.
    private var frameColor: NSColor {
        !resting && window?.isKeyWindow == true && window?.firstResponder === document ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
    }
    @objc fileprivate func focusChanged() { needsDraw = true }

    // MARK: Clicks, selection, menu

    /// Scrolls to bring tile `index` near the top of the viewport.
    func scrollToIndex(_ index: Int, centred: Bool = false) {
        guard let scene, !scene.tiles.isEmpty else { return }
        let clampedIndex = min(max(0, index), scene.tiles.count - 1)
        let cfg = scene.engine.cfg
        let r = scene.engine.rest
        let frame = scene.engine.restFrame(clampedIndex, r)
        let targetOffset = r.offset + frame.minY - (centred ? max(cfg.insetTop, (bounds.height - frame.height) / 2) : cfg.insetTop)
        let maxOffset = max(0, cfg.maxOffset(level: r.level, phase: r.phase))
        scroll(to: min(max(0, targetOffset), maxOffset), of: maxOffset)
    }

    private func scroll(to clamped: CGFloat, of maxOffset: CGFloat) {
        guard let scene else { return }
        scene.engine.rest.offset = clamped
        syncingScroll = true
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: clamped))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        syncingScroll = false
        needsDraw = true
        metalView.draw()
    }

    fileprivate func index(at p: NSPoint) -> Int? {
        guard let scene, !scene.isAnimating else { return nil }
        return scene.engine.restIndex(at: convert(p, from: document))
    }

    private var dragStart: Int?
    private var dragSelects = true
    private var dragBase: Set<String> = []
    private var dragged = false
    private var pressedAt = NSPoint.zero
    /// The last media picked by a plain click or ⌘-click (where a ⇧-click's range starts).
    private var anchor: Int?

    fileprivate func mouseDown(at p: NSPoint) {
        resting = false
        dragged = false
        pressedAt = p
        dragStart = index(at: p)
        dragBase = selected
        if let i = dragStart, let id = scene?.tile(at: i)?.item.mediaId { dragSelects = !selected.contains(id) }
    }

    /// Dragging pictures out: to the desktop, Mail, another app.
    fileprivate func dragOut(from source: GridDocumentView, _ e: NSEvent) -> Bool {
        guard !isBin, !dragged, let i = dragStart, let scene else { return false }
        // (a hand that shakes a little still clicks)
        let p = source.convert(e.locationInWindow, from: nil)
        guard hypot(p.x - pressedAt.x, p.y - pressedAt.y) >= 4 else { return true }
        dragged = true
        guard let export = delegate?.mediaGrid(self, dragFrom: i) else { return false }
        // files that are here go as files, which every app takes; else they are promised, and written
        // once all of them came
        let writers: [NSPasteboardWriting] = export.here?.map { $0 as NSURL } ?? DragPromise.all(export)
        source.export = export.here == nil ? nil : export
        let f = convert(scene.engine.restFrame(i, scene.engine.rest), to: source)
        let picture = scene.tile(at: i).flatMap { renderer?.thumbnails.image(for: $0.item) }.map { NSImage(cgImage: $0, size: f.size) }
        source.beginDraggingSession(with: writers.enumerated().map { n, w in
            let d = NSDraggingItem(pasteboardWriter: w)
            d.setDraggingFrame(f.offsetBy(dx: CGFloat(min(n, 4)) * 6, dy: CGFloat(min(n, 4)) * 6), contents: picture)
            return d
        }, event: e, source: source)
        return true
    }

    /// The arrows move the selection, space or return opens it.
    fileprivate func key(_ e: NSEvent) -> Bool {
        guard let scene, !tiles.isEmpty, e.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        resting = false
        let at = tiles.indices.filter { selected.contains(tiles[$0].item.mediaId) }
        let columns = scene.engine.cfg.columns[scene.engine.rest.level]
        func go(_ d: Int) {
            let i = at.isEmpty ? (index(at: document.convert(NSPoint(x: bounds.midX, y: bounds.midY), from: self)) ?? 0) : min(tiles.count - 1, max(0, (d < 0 ? at.first! : at.last!) + d))
            if e.modifierFlags.contains(.shift) { selected.insert(tiles[i].item.mediaId) } else { selected = [tiles[i].item.mediaId]; anchor = i }
            let f = scene.engine.restFrame(i, scene.engine.rest)
            if f.minY < scene.engine.cfg.insetTop || f.maxY > bounds.height { scrollToIndex(max(0, i - columns)) }
            delegate?.mediaGridSelectionChanged(self)
        }
        switch e.keyCode {
        case 123: go(-1)
        case 124: go(1)
        case 125: go(columns)
        case 126: go(-columns)
        case 49, 36, 76: guard let i = at.first else { return false }; delegate?.mediaGrid(self, didOpen: i)
        case 51, 117: guard !at.isEmpty else { return false }; delegate?.mediaGridDelete(self)
        case 53: guard !at.isEmpty else { return false }; selected = []; delegate?.mediaGridSelectionChanged(self)
        default:
            guard e.charactersIgnoringModifiers == ".", !at.isEmpty else { return false }
            delegate?.mediaGridFavorite(self)
        }
        return true
    }

    fileprivate func mouseDragged(to p: NSPoint) {
        guard isBin, let s = dragStart, let i = index(at: p) else { return }
        dragged = true
        let ids = Set(tiles[min(s, i)...max(s, i)].map(\.item.mediaId))
        selected = dragSelects ? dragBase.union(ids) : dragBase.subtracting(ids)
        delegate?.mediaGridSelectionChanged(self)
    }

    fileprivate func mouseUp(at p: NSPoint, clicks: Int = 1, flags: NSEvent.ModifierFlags = []) {
        defer { dragStart = nil }
        if !isBin, !dragged, index(at: p) == nil, dragStart == nil, !selected.isEmpty { selected = []; anchor = nil; delegate?.mediaGridSelectionChanged(self); return }
        guard !dragged, let i = index(at: p), i == dragStart else { return }
        if !isBin {
            guard let scene, let tile = scene.tile(at: i) else { return }
            let id = tile.item.mediaId
            if clicks >= 2 { delegate?.mediaGrid(self, didOpen: i); return }
            if flags.contains(.shift), let a = anchor, tiles.indices.contains(a) {
                selected = selected.union(tiles[min(a, i)...max(a, i)].map(\.item.mediaId))
            } else if flags.contains(.command) {
                if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
                anchor = i
            } else {
                selected = [id]
                anchor = i
                // (a second click opens it: its picture is ready by then)
                MacMediaLoader.shared.load(tile.item, maxPixel: 2048) { _ in }
            }
            delegate?.mediaGridSelectionChanged(self)
            return
        }
        guard let id = scene?.tile(at: i)?.item.mediaId else { return }
        if clicks == 2 { delegate?.mediaGrid(self, didOpen: i); return }
        if flags.contains(.shift), let a = anchor, tiles.indices.contains(a) {
            selected = selected.union(tiles[min(a, i)...max(a, i)].map(\.item.mediaId))
        } else {
            if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
            anchor = i
        }
        delegate?.mediaGridSelectionChanged(self)
    }

    fileprivate func menu(at p: NSPoint) -> NSMenu? {
        guard let i = index(at: p) else { return nil }
        return delegate?.mediaGrid(self, menuFor: i)
    }

    #if DEBUG
    fileprivate var bench: GridBench?
    fileprivate var debugDrawMS: Double = 0
    /// Scrolls and zooms fast, measuring frame times and tiles drawn without a picture
    /// (TL_GRID_BENCH); writes the report and calls `done`.
    func debugBench(out: URL, label: String, done: @escaping () -> Void) {
        bench = GridBench(out: out, label: label) { [weak self] in self?.bench = nil; done() }
    }
    func debugScrollBy(_ dy: CGFloat) { debugScroll(by: dy) }
    fileprivate func debugScroll(by dy: CGFloat) {
        guard let scene else { return }
        let cfg = scene.engine.cfg, r = scene.engine.rest
        let maxY = cfg.maxOffset(level: r.level, phase: r.phase)
        let y = min(max(scrollView.contentView.bounds.origin.y + dy, 0), maxY)
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
    }
    fileprivate func debugPinchBegin(at p: CGPoint) {
        guard let scene else { return }
        scene.engine.rest.offset = offset
        scene.engine.beginPinch(at: p, time: CACurrentMediaTime())
        beginZoomUI()
    }
    fileprivate func debugPinchChange(_ s: CGFloat, at p: CGPoint) { scene?.engine.pinchChanged(scale: s, finger: p) }
    fileprivate func debugPinchEnd(_ s: CGFloat) { scene?.engine.release(velocity: 0, scale: s) }
    fileprivate var debugBlank: (Int, Int) { (renderer?.lastBlank ?? 0, renderer?.lastTileCount ?? 0) }

    /// The resting frame of tile i, in this view (the tour).
    func debugTileFrame(_ i: Int) -> CGRect? {
        guard let scene, i < scene.engine.items.count else { return nil }
        return scene.engine.restFrame(i, scene.engine.rest)
    }
    /// Pinches as a trackpad would: one scale per frame from `at` (the tour).
    func debugPinch(at p: CGPoint, scales: [CGFloat]) {
        guard let scene else { return }
        scene.engine.rest.offset = offset
        scene.engine.beginPinch(at: p, time: CACurrentMediaTime())
        beginZoomUI()
        for (k, s) in scales.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(k + 1) / 60) { [weak self] in
                self?.scene?.engine.pinchChanged(scale: s, finger: p)
                self?.debugLastScale = s
            }
        }
    }
    private var debugLastScale: CGFloat = 1
    /// What the grid shows now, as a PNG (the tour).
    func debugSnapshot(to url: URL) {
        guard let scene, let renderer else { return }
        var t: [Tile] = []
        scene.frame(at: CACurrentMediaTime(), into: &t)
        guard let img = renderer.snapshot(t, size: bounds.size, scale: scale, background: MTLClearColor(red: 1, green: 1, blue: 1, alpha: 1), info: { key in
            scene.tile(key: key).map { ($0.item, $0.count, scene.isSelected(key: key), $0.favorited) }
        }) else { return }
        let rep = NSBitmapImageRep(cgImage: img)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
    func debugRelease() { scene?.engine.release(velocity: 0, scale: debugLastScale) }
    var debugInfo: String {
        guard let scene else { return "-" }
        let i = scene.engine.info()
        return String(format: "columns %d side %.1f fade %.2f → %d %@", i.columns, i.side, i.level, scene.engine.cfg.columns[i.target], scene.engine.isZooming ? "zooming" : "rest")
    }
    #endif
}

extension MacMediaGridView: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let scene, let renderer else { return }
        #if DEBUG
        let t0 = CACurrentMediaTime()
        defer { debugDrawMS = (CACurrentMediaTime() - t0) * 1000 }
        #endif
        let zooming = scene.engine.isZooming
        scene.frame(at: frameTime, into: &drawn)
        if zooming && !scene.engine.isZooming { zoomDidEnd() }
        var bg = SIMD4<Float>(1, 1, 1, 1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            bg = Self.simd(.windowBackgroundColor)
            renderer.placeholder = Self.simd(.quaternaryLabelColor, over: .windowBackgroundColor)
            renderer.frameColor = Self.simd(frameColor)
        }
        renderer.draw(drawn, in: metalView, scale: scale, background: MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1)) { key in
            scene.tile(key: key).map { ($0.item, $0.count, scene.isSelected(key: key), $0.favorited) }
        }
        prefetch()
    }

    private static func simd(_ c: NSColor, over base: NSColor? = nil) -> SIMD4<Float> {
        guard let s = c.usingColorSpace(.sRGB) else { return SIMD4(0.5, 0.5, 0.5, 1) }
        var r = s.redComponent, g = s.greenComponent, b = s.blueComponent
        if let base = base?.usingColorSpace(.sRGB) {
            let a = s.alphaComponent
            r = r * a + base.redComponent * (1 - a); g = g * a + base.greenComponent * (1 - a); b = b * a + base.blueComponent * (1 - a)
        }
        return SIMD4(Float(r), Float(g), Float(b), 1)
    }

    /// At rest, the small thumbnails of two screens above and below are made ready, again each
    /// time the grid has moved a third of a screen.
    fileprivate func prefetch() {
        guard let scene, let renderer, !scene.isAnimating else { return }
        let r = scene.engine.rest
        guard lastPrefetch.isNaN || abs(r.offset - lastPrefetch) > scene.engine.cfg.height / 3 else { return }
        lastPrefetch = r.offset
        renderer.thumbnails.prefetch(scene.nearbyKeys(screens: 2).compactMap { scene.tile(key: $0)?.item })
    }

    /// Thumbnail sizes follow the levels; a whole new set is put on disk in the background.
    fileprivate func updateThumbnailSizes() {
        guard let scene, let renderer else { return }
        // by the window's width: a sidebar opening beside the grid keeps the pictures it has
        var cfg = scene.engine.cfg
        cfg.width = window?.frame.width ?? cfg.width
        guard renderer.setThumbnailSizes(cfg) else { return }
        lastPrefetch = .nan
    }
}

/// Ignores scrolling while a zoom runs; a scroll starting during a settle ends it.
private final class GridScrollView: NSScrollView {
    weak var grid: MacMediaGridView?
    var isZooming = false
    override func scrollWheel(with e: NSEvent) {
        if e.phase == .began || (e.phase == [] && e.momentumPhase == []) { grid?.scrollWillBegin() }
        if isZooming { return }
        super.scrollWheel(with: e)
    }
    override func magnify(with e: NSEvent) { grid?.magnify(e) }
    override func smartMagnify(with e: NSEvent) { grid?.smartMagnify() }
}

/// The scroll view's content: as tall as the grid, transparent; takes the clicks.
private final class GridDocumentView: NSView, NSDraggingSource {
    weak var grid: MacMediaGridView?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { grid?.focusChanged(); return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { grid?.focusChanged(); return super.resignFirstResponder() }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { c == .outsideApplication ? .copy : [] }
    /// What is being dragged, when it goes as files: only the end of the drag says whether they were taken.
    var export: DragExport?
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) {
        if !operation.isEmpty { export?.dropped() }
        export = nil
    }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    private func point(_ e: NSEvent) -> NSPoint { convert(e.locationInWindow, from: nil) }
    override func mouseDown(with e: NSEvent) { window?.makeFirstResponder(self); grid?.mouseDown(at: point(e)) }
    override func mouseDragged(with e: NSEvent) { if grid?.dragOut(from: self, e) != true { grid?.mouseDragged(to: point(e)) } }
    override func keyDown(with e: NSEvent) { if grid?.key(e) != true { super.keyDown(with: e) } }
    override func mouseUp(with e: NSEvent) { grid?.mouseUp(at: point(e), clicks: e.clickCount, flags: e.modifierFlags) }
    override func menu(for e: NSEvent) -> NSMenu? { grid?.menu(at: point(e)) }
    override func magnify(with e: NSEvent) { grid?.magnify(e) }
    override func smartMagnify(with e: NSEvent) { grid?.smartMagnify() }
}

#if DEBUG
/// The grid benchmark: phases of fast scrolling and zooming, driven by the display link.
fileprivate final class GridBench {
    struct Sample { var interval: Double; var draw: Double; var blank: Int; var tiles: Int }
    private let out: URL, label: String, done: () -> Void
    private var phase = 0
    private var phaseStart: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var samples: [String: [Sample]] = [:]
    private var order: [String] = []
    private let names = ["scroll-down", "scroll-up", "zoom-out-in", "settle", "scroll-small", "zoom-in-big", "settle2"]

    init(out: URL, label: String, done: @escaping () -> Void) { self.out = out; self.label = label; self.done = done }

    func tick(_ g: MacMediaGridView, _ l: CADisplayLink) {
        let now = l.timestamp
        if phaseStart == 0 { phaseStart = now; last = now; begin(g); return }
        let dt = now - last
        last = now
        let t = now - phaseStart
        let name = names[phase]
        if samples[name] == nil { order.append(name) }
        let (b, n) = g.debugBlank
        samples[name, default: []].append(Sample(interval: dt * 1000, draw: g.debugDrawMS, blank: b, tiles: n))
        let mid = CGPoint(x: g.bounds.midX, y: g.bounds.midY)
        switch name {
        case "scroll-down", "scroll-small": g.debugScroll(by: 5000 * dt)           // 5000 pt/s, a hard fling
        case "scroll-up": g.debugScroll(by: -5000 * dt)
        case "zoom-out-in": g.debugPinchChange(CGFloat(exp(-0.7 * sin(t * 2.2))), at: mid)   // out to the densest and back, repeatedly
        case "zoom-in-big": g.debugPinchChange(CGFloat(exp(min(t, 1.2) * 1.4)), at: mid)
        default: break
        }
        let length: Double = ["settle": 1.2, "settle2": 1.2, "zoom-in-big": 1.6][name] ?? 3
        if t >= length { next(g) }
    }

    private func begin(_ g: MacMediaGridView) {
        let name = names[phase]
        let mid = CGPoint(x: g.bounds.midX, y: g.bounds.midY)
        if name == "zoom-out-in" || name == "zoom-in-big" { g.debugPinchBegin(at: mid) }
    }

    private func next(_ g: MacMediaGridView) {
        let name = names[phase]
        if name == "zoom-out-in" { g.debugPinchEnd(CGFloat(exp(-0.7 * sin(3 * 2.2)))) }
        if name == "zoom-in-big" { g.debugPinchEnd(CGFloat(exp(1.2 * 1.4))) }
        phase += 1
        phaseStart = last
        guard phase < names.count else { report(); done(); return }
        begin(g)
    }

    private func report() {
        func pct(_ a: [Double], _ p: Double) -> Double { let s = a.sorted(); return s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))] }
        var lines = ["# \(label)"]
        for name in order {
            let s = samples[name] ?? []
            let iv = s.map(\.interval), dr = s.map(\.draw)
            let budget = pct(iv, 0.5)
            let hitches = iv.filter { $0 > budget * 1.5 }.count
            let blankFrames = s.filter { $0.blank > 0 }.count
            let blankShare = s.map { Double($0.blank) / Double(max(1, $0.tiles)) }
            lines.append(String(format: "%@: frames %d, interval p50 %.1f ms max %.1f, hitches %d, draw p50 %.2f p95 %.2f max %.2f ms, frames with blanks %d (%.0f%%), blank tiles avg %.1f%% max %.1f%%",
                                name, s.count, budget, iv.max() ?? 0, hitches, pct(dr, 0.5), pct(dr, 0.95), dr.max() ?? 0,
                                blankFrames, 100 * Double(blankFrames) / Double(max(1, s.count)),
                                100 * blankShare.reduce(0, +) / Double(max(1, s.count)), 100 * (blankShare.max() ?? 0)))
        }
        let text = lines.joined(separator: "\n") + "\n"
        if let h = try? FileHandle(forWritingTo: out) { h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); try? h.close() }
        else { try? text.write(to: out, atomically: true, encoding: .utf8) }
    }
}
#endif
