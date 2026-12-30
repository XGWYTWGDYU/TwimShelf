import CoreText
import Metal
import MetalKit
import simd

/// Must match `GridTileInstance` in GridShaders.metal.
struct GridTileInstance {
    var origin: SIMD2<Float>
    var side: Float
    var alpha: Float
    var flags: UInt32
    var count: UInt32
    var pad: SIMD2<Float> = .zero
    var radii: SIMD4<Float>
    var placeholder: SIMD4<Float>
}

private struct GridUniforms {
    var viewSize: SIMD2<Float>
    var scale: Float
    var pad: Float = 0
    var frame = SIMD4<Float>(0, 0.39, 0.88, 1)
}

/// Draws the grid's tiles: rounded quads with antialiased edges (research/MetalGridZoom), each
/// showing its thumbnail. Tiles come back to front from `GridScene`; each one is an instance of
/// one quad, drawn with its own picture bound.
final class GridRenderer {
    let device: MTLDevice
    let thumbnails: GridThumbnails
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let digits: MTLTexture
    private let blank: MTLTexture
    private let filmstrips: FilmstripRenderer?
    private var buffers: [MTLBuffer] = []
    private var capacity = 0
    private var frameIndex = 0
    private let inflight = DispatchSemaphore(value: 3)
    private var textures: [MTLTexture?] = []
    /// Tiles on screen drawn without a picture in the last frame, and all tiles drawn (measuring).
    private(set) var lastBlank = 0
    private(set) var lastTileCount = 0
    /// Placeholder colour while a picture is decoding (sRGB-encoded).
    var placeholder = SIMD4<Float>(0.9, 0.9, 0.92, 1)

    /// The colour of a selected tile's frame (the Mac).
    var frameColor = SIMD4<Float>(0, 0.39, 0.88, 1)
    /// On tiles smaller than this the marks would cover the picture.
    private static let tinySide: CGFloat = 56
    /// The first frame waits for its pictures: longest for the first grid after the app was started
    /// (nothing is on the screen yet).
    private var begun = false
    private static var firstGrid = true

    init?(view: MTKView, budgetMB: Int) {
        guard let device = view.device ?? MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeDefaultLibrary(bundle: Bundle(for: GridRenderer.self)) else { return nil }
        self.device = device
        self.queue = queue
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "gridTileVertex")
        desc.fragmentFunction = library.makeFunction(name: "gridTileFragment")
        let att = desc.colorAttachments[0]!
        att.pixelFormat = view.colorPixelFormat
        att.isBlendingEnabled = true
        att.sourceRGBBlendFactor = .one
        att.sourceAlphaBlendFactor = .one
        att.destinationRGBBlendFactor = .oneMinusSourceAlpha
        att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let p = try? device.makeRenderPipelineState(descriptor: desc),
              let d = Self.makeDigitAtlas(device: device, queue: queue) else { return nil }
        pipeline = p
        digits = d
        let vd = MTLRenderPipelineDescriptor()
        vd.vertexFunction = library.makeFunction(name: "veilVertex")
        vd.fragmentFunction = library.makeFunction(name: "veilBlur")
        vd.colorAttachments[0].pixelFormat = view.colorPixelFormat
        guard let blur = try? device.makeRenderPipelineState(descriptor: vd) else { return nil }
        vd.fragmentFunction = library.makeFunction(name: "veilFragment")
        let va = vd.colorAttachments[0]!
        va.isBlendingEnabled = true
        va.sourceRGBBlendFactor = .one
        va.sourceAlphaBlendFactor = .one
        va.destinationRGBBlendFactor = .oneMinusSourceAlpha
        va.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let over = try? device.makeRenderPipelineState(descriptor: vd) else { return nil }
        blurPipeline = blur
        veilPipeline = over
        let bd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        guard let b = device.makeTexture(descriptor: bd) else { return nil }
        blank = b
        thumbnails = GridThumbnails(device: device, budgetMB: budgetMB)
        filmstrips = FilmstripRenderer(device: device, library: library, format: view.colorPixelFormat, digits: d)
        precondition(MemoryLayout<GridTileInstance>.stride == 64)
    }

    /// The thumbnail sizes for a grid configuration: the small one covers the middle level's
    /// tiles, the large one the biggest level zoomed to its limit. True when they changed.
    @discardableResult
    func setThumbnailSizes(_ cfg: GridConfig) -> Bool {
        thumbnails.setSizes(small: GridThumbnails.smallPoints * cfg.scale, large: cfg.side(cfg.levels - 1) * cfg.scale * GridConfig.maxSideFactor)
    }

    /// The width the tiles are laid out for, when the view is wider: they are drawn against the
    /// view's right edge, and what a zoom carries past their left edge is drawn too (on the Mac
    /// it shows under the sidebar's glass). Nil is the view's own width.
    var contentWidth: CGFloat?
    /// The page's top grows softer and darker towards the edge, down to this height (a title stands on
    /// it); `strength` 0…1. (The system's own such blur is not open to apps; the grid draws its own.)
    var veil: (height: CGFloat, strength: CGFloat) = (0, 0)
    private var strips: [MTLTexture] = []
    private let blurPipeline: MTLRenderPipelineState, veilPipeline: MTLRenderPipelineState
    private struct VeilUniforms { var size: SIMD2<Float>; var radius: Float; var dark: Float; var step: SIMD2<Float> }
    private static let veilRadius: Float = 26, veilDark: Float = 0.5

    /// Frames are shown in the same moment as changes to the views around them (iOS: a header above the pictures).
    var withViews = false
    /// Nothing is drawn above this height (points).
    var top: CGFloat = 0

    /// Draw the next frames here instead of on the view's drawable.
    var target: MTLTexture?

    /// How a selected tile shows: on the Mac as in Photos (a blue frame round the picture, which
    /// steps back from it), on iOS a light veil and a check circle (select mode).
    #if os(macOS)
    static let selectedFlag: UInt32 = 16
    #else
    static let selectedFlag: UInt32 = 4
    #endif

    /// One frame. `picture`: the frames and tabs of filmstrips, whose layers say which tiles they have. `info` gives a tile's media, its post's count, whether it is selected, and whether it is favorited.
    func draw(_ tiles: [Tile], picture: StripPicture? = nil, in view: MTKView, scale: CGFloat, background: MTLClearColor,
              info: (Int) -> (item: FeedItem, count: Int, selected: Bool, favorited: Bool)?) {
        // a bounded wait: the main thread drives scrolling, never stall it for long
        guard inflight.wait(timeout: .now() + .milliseconds(target == nil ? 4 : 33)) == .success else {
            // the graphics chip is behind: this frame is left out, not forgotten
            thumbnails.onLoaded?()
            return
        }
        let pass: MTLRenderPassDescriptor
        var drawable: CAMetalDrawable?
        if let target {
            pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].storeAction = .store
        } else {
            guard let p = view.currentRenderPassDescriptor, let d = view.currentDrawable else {
                inflight.signal(); return
            }
            pass = p
            drawable = d
        }
        let pixels = target ?? drawable?.texture
        if target == nil, view.presentsWithTransaction != withViews { view.presentsWithTransaction = withViews }
        ensureCapacity(tiles.count)
        let buffer = buffers[frameIndex]
        frameIndex = (frameIndex + 1) % buffers.count
        let ptr = buffer.contents().bindMemory(to: GridTileInstance.self, capacity: max(tiles.count, 1))
        textures.removeAll(keepingCapacity: true)
        // Encoders retain resources until GPU completion; do not also retain the last
        // frame in this CPU scratch array after cache eviction or memory pressure.
        defer { textures.removeAll(keepingCapacity: true) }
        thumbnails.beginFrame()
        if !begun, !tiles.isEmpty {
            begun = true
            let height = view.bounds.height
            thumbnails.ready(tiles.filter { $0.alpha > 0.02 && $0.y + $0.side > 0 && $0.y < height }.compactMap { info($0.photo)?.item }, pixels: (tiles.last?.side ?? 0) * scale, within: Self.firstGrid ? 0.4 : 0.12)
            Self.firstGrid = false
        }
        // Tiles come back to front. When they are big enough for the large texture, the front-most
        // are offered it first: a zoom draws several layers at that size, more than can have one.
        if let side = tiles.last?.side, thumbnails.isLarge(pixels: side * scale) {
            for t in tiles.reversed() where t.alpha > 0.02 {
                if let i = info(t.photo) { thumbnails.grantLarge(i.item, pixels: t.side * scale) }
            }
        }
        var blankCount = 0
        defer { lastBlank = blankCount; lastTileCount = tiles.count }
        // the whole picture is drawn on: the tiles' own width sits against its right edge
        let pictureWidth = contentWidth == nil ? view.bounds.width : CGFloat(pixels?.width ?? 0) / scale
        let shift = contentWidth.map { max(0, pictureWidth - $0) } ?? 0
        for (k, t) in tiles.enumerated() {
            let tiny = t.side < Self.tinySide
            var flags: UInt32 = 0
            var count: UInt32 = 0
            var tex: MTLTexture?
            if let i = info(t.photo) {
                tex = thumbnails.texture(for: i.item, pixels: t.side * scale)
                if tex != nil { flags |= 1 }
                if i.item.kind == .video, !tiny { flags |= 2 }
                if i.selected { flags |= Self.selectedFlag }
                if i.favorited, !tiny { flags |= 8 }
                count = tiny ? 0 : UInt32(clamping: i.count)
            }
            textures.append(tex)
            if tex == nil && t.alpha > 0.5 && t.y + t.side > 0 && t.y < view.bounds.height { blankCount += 1 }
            ptr[k] = GridTileInstance(origin: SIMD2(Float(t.x + shift), Float(t.y)), side: Float(t.side), alpha: picture == nil ? Float(t.alpha) : 1,
                                      flags: flags, count: count,
                                      radii: SIMD4(Float(t.radii.0), Float(t.radii.1), Float(t.radii.2), Float(t.radii.3)),
                                      placeholder: placeholder)
        }
        pass.colorAttachments[0].clearColor = background
        pass.colorAttachments[0].loadAction = .clear
        guard let cmd = queue.makeCommandBuffer() else { inflight.signal(); return }
        var u = GridUniforms(viewSize: SIMD2(Float(pictureWidth), Float(view.bounds.height)), scale: Float(scale), frame: frameColor)
        func drawTiles(_ enc: MTLRenderCommandEncoder, _ range: Range<Int>, downTo bottom: CGFloat = .infinity, on width: Int, _ height: Int) {
            guard !range.isEmpty else { return }
            if top > 0 {
                let y = Int((top * CGFloat(width) / max(1, pictureWidth)).rounded())
                guard y < height else { return }
                enc.setScissorRect(MTLScissorRect(x: 0, y: y, width: width, height: height - y))
            }
            defer { if top > 0 { enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: width, height: height)) } }
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBuffer(buffer, offset: 0, index: 0)
            enc.setVertexBytes(&u, length: MemoryLayout<GridUniforms>.stride, index: 1)
            enc.setFragmentBytes(&u, length: MemoryLayout<GridUniforms>.stride, index: 1)
            enc.setFragmentTexture(digits, index: 1)
            // runs of tiles sharing a picture (or none) go in one draw
            var start = range.lowerBound
            while start < range.upperBound {
                let tex = textures[start]
                var end = start + 1
                while end < range.upperBound && textures[end] === tex { end += 1 }
                if tiles[start..<end].contains(where: { $0.y < bottom }) {
                    enc.setFragmentTexture(tex ?? blank, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: end - start, baseInstance: start)
                }
                start = end
            }
        }
        let ready = picture.flatMap { filmstrips?.ready($0, cmd, page: CGSize(width: pictureWidth, height: view.bounds.height), scale: scale, width: pixels?.width ?? 1, height: pixels?.height ?? 1,
                                                    background: background, format: view.colorPixelFormat) { drawTiles($0, $1, on: $2, $3) } }
        func drawPage(_ enc: MTLRenderCommandEncoder, downTo bottom: CGFloat = .infinity, on width: Int, _ height: Int) {
            guard let ready else { return drawTiles(enc, tiles.indices, downTo: bottom, on: width, height) }
            // (what a header covers, as for the tiles)
            if top > 0 {
                let y = Int((top * CGFloat(width) / max(1, pictureWidth)).rounded())
                guard y < height else { return }
                enc.setScissorRect(MTLScissorRect(x: 0, y: y, width: width, height: height - y))
            }
            filmstrips?.encode(ready, enc, width, height) { drawTiles($0, $1, downTo: bottom, on: $2, $3) }
        }
        let soft = tiles.isEmpty || veil.strength < 0.01 || veil.height < 8 ? nil : softened(cmd, CGSize(width: pictureWidth, height: view.bounds.height), background, format: view.colorPixelFormat) { drawPage($0, downTo: self.veil.height, on: $1, $2) }
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { inflight.signal(); return }
        drawPage(enc, on: pixels?.width ?? 0, pixels?.height ?? 0)
        if let soft {
            var cut = Float(veil.height / view.bounds.height)
            var v = VeilUniforms(size: .zero, radius: 0, dark: Self.veilDark * Float(veil.strength), step: .zero)
            enc.setRenderPipelineState(veilPipeline)
            enc.setVertexBytes(&cut, length: 4, index: 0)
            enc.setFragmentBytes(&v, length: MemoryLayout<VeilUniforms>.stride, index: 0)
            enc.setFragmentTexture(soft, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
        let sem = inflight
        cmd.addCompletedHandler { _ in sem.signal() }
        if let drawable, view.presentsWithTransaction {
            // together with the views' own change: the picture is there when they are
            cmd.commit()
            cmd.waitUntilScheduled()
            drawable.present()
        } else if let drawable {
            cmd.present(drawable)
            cmd.commit()
        } else {
            // the caller shows the finished picture itself
            cmd.commit()
            cmd.waitUntilCompleted()
        }
    }

    /// The strip at the top of the page, drawn by itself with a dot and a half to the point and blurred.
    private func softened(_ cmd: MTLCommandBuffer, _ page: CGSize, _ background: MTLClearColor, format: MTLPixelFormat, _ tiles: (MTLRenderCommandEncoder, Int, Int) -> Void) -> MTLTexture? {
        let k = 1.5, w = Int(page.width * k), h = Int(veil.height * k)
        if strips.first?.width != w || strips.first?.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, w), height: max(1, h), mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            strips = (0..<2).compactMap { _ in device.makeTexture(descriptor: d) }
        }
        guard strips.count == 2 else { return nil }
        func pass(_ to: MTLTexture, _ draw: (MTLRenderCommandEncoder) -> Void) {
            let p = MTLRenderPassDescriptor()
            p.colorAttachments[0].texture = to
            p.colorAttachments[0].loadAction = .clear
            p.colorAttachments[0].clearColor = background
            p.colorAttachments[0].storeAction = .store
            guard let e = cmd.makeRenderCommandEncoder(descriptor: p) else { return }
            draw(e)
            e.endEncoding()
        }
        pass(strips[0]) { e in
            // the whole page, of which only the top falls on the strip
            e.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(page.height) * k, znear: 0, zfar: 1))
            tiles(e, strips[0].width, strips[0].height)
        }
        let size = SIMD2(Float(page.width), Float(veil.height))
        for (from, to, along) in [(0, 1, SIMD2<Float>(1, 0)), (1, 0, SIMD2<Float>(0, 1))] {
            pass(strips[to]) { e in
                var cut: Float = 1
                var v = VeilUniforms(size: size, radius: Self.veilRadius * Float(veil.strength), dark: 0, step: along / size)
                e.setRenderPipelineState(blurPipeline)
                e.setVertexBytes(&cut, length: 4, index: 0)
                e.setFragmentBytes(&v, length: MemoryLayout<VeilUniforms>.stride, index: 0)
                e.setFragmentTexture(strips[from], index: 0)
                e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }
        return strips[0]
    }

    #if DEBUG
    /// The same frame drawn offscreen and read back (tour pictures: window snapshots do not
    /// contain Metal content).
    func snapshot(_ tiles: [Tile], picture: StripPicture? = nil, size: CGSize, scale: CGFloat, background: MTLClearColor,
                  info: (Int) -> (item: FeedItem, count: Int, selected: Bool, favorited: Bool)?) -> CGImage? {
        let w = Int(size.width * scale), h = Int(size.height * scale)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard w > 0, h > 0, let target = device.makeTexture(descriptor: td),
              let buffer = device.makeBuffer(length: max(1, tiles.count) * MemoryLayout<GridTileInstance>.stride, options: .storageModeShared),
              let cmd = queue.makeCommandBuffer() else { return nil }
        let ptr = buffer.contents().bindMemory(to: GridTileInstance.self, capacity: max(tiles.count, 1))
        var texs: [MTLTexture?] = []
        for (k, t) in tiles.enumerated() {
            let tiny = t.side < Self.tinySide
            var flags: UInt32 = 0, count: UInt32 = 0
            var tex: MTLTexture?
            if let i = info(t.photo) {
                tex = thumbnails.texture(for: i.item, pixels: t.side * scale)
                if tex != nil { flags |= 1 }
                if i.item.kind == .video, !tiny { flags |= 2 }
                if i.selected { flags |= Self.selectedFlag }
                if i.favorited, !tiny { flags |= 8 }
                count = tiny ? 0 : UInt32(clamping: i.count)
            }
            texs.append(tex)
            ptr[k] = GridTileInstance(origin: SIMD2(Float(t.x), Float(t.y)), side: Float(t.side), alpha: picture == nil ? Float(t.alpha) : 1, flags: flags, count: count,
                                      radii: SIMD4(Float(t.radii.0), Float(t.radii.1), Float(t.radii.2), Float(t.radii.3)), placeholder: placeholder)
        }
        var u = GridUniforms(viewSize: SIMD2(Float(size.width), Float(size.height)), scale: Float(scale))
        func media(_ enc: MTLRenderCommandEncoder, _ range: Range<Int>, _: Int, _: Int) {
            enc.setRenderPipelineState(pipeline)
            enc.setVertexBuffer(buffer, offset: 0, index: 0)
            enc.setVertexBytes(&u, length: MemoryLayout<GridUniforms>.stride, index: 1)
            enc.setFragmentBytes(&u, length: MemoryLayout<GridUniforms>.stride, index: 1)
            enc.setFragmentTexture(digits, index: 1)
            for k in range {
                enc.setFragmentTexture(texs[k] ?? blank, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 1, baseInstance: k)
            }
        }
        let ready = picture.flatMap { filmstrips?.ready($0, cmd, page: size, scale: scale, width: w, height: h, background: background, format: .bgra8Unorm, media: media) }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = background
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        if let ready { filmstrips?.encode(ready, enc, w, h, media: media) } else { media(enc, tiles.indices, w, h) }
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        target.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
    #endif

    private func ensureCapacity(_ n: Int) {
        guard n > capacity || buffers.isEmpty else { return }
        capacity = max(1024, Int(Double(n) * 1.5))
        buffers = (0..<3).compactMap { _ in
            device.makeBuffer(length: capacity * MemoryLayout<GridTileInstance>.stride, options: .storageModeShared)
        }
        frameIndex = 0
    }

    /// Ten white digits in a row (one channel, mipmapped), for the count badges.
    private static func makeDigitAtlas(device: MTLDevice, queue: MTLCommandQueue) -> MTLTexture? {
        let cw = 144, ch = 256, w = cw * 10
        var pixels = [UInt8](repeating: 0, count: w * ch)
        let ok: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: ch, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            let font = CTFontCreateWithName("SFProText-Bold" as CFString, CGFloat(ch) * 0.86, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
            ]
            for d in 0..<10 {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: "\(d)", attributes: attrs))
                let b = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                ctx.textPosition = CGPoint(x: CGFloat(d * cw) + (CGFloat(cw) - b.width) / 2 - b.minX, y: (CGFloat(ch) - b.height) / 2 - b.minY)
                CTLineDraw(line, ctx)
            }
            return true
        }
        guard ok else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: ch, mipmapped: true)
        td.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, w, ch), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w)
        if let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
        }
        return tex
    }
}
