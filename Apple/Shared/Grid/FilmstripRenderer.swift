import Metal
import simd

/// Must match `StripShape` in GridShaders.metal.
private struct StripShape {
    var rect: SIMD4<Float>
    var color: SIMD4<Float>
    var radius: Float = 0
    var line: Float = 0
    var kind: UInt32
    /// Of a frame: 1 open on the left, 2 on the right. Of a tab: its number.
    var info: UInt32 = 0
}

private struct StripUniforms {
    var viewSize: SIMD2<Float>
    var scale: Float
    var alpha: Float = 1
}

/// Draws what filmstrips have besides their media (`StripPicture`). A layout that fades is drawn whole on a
/// sheet of its own first, so that its media, frames, tabs and the room between them come and go as one.
final class FilmstripRenderer {
    private let device: MTLDevice
    private let shapes: MTLRenderPipelineState, sheet: MTLRenderPipelineState
    private let digits: MTLTexture
    private var sheets: [MTLTexture] = []

    /// Of the frames, one post after the other.
    static let colors: [SIMD3<Float>] = [0x639922, 0xD85A30, 0xBA7517, 0x7F77DD, 0x1D9E75, 0x378ADD, 0xD4537E, 0xE24B4A].map {
        SIMD3(Float($0 >> 16 & 255), Float($0 >> 8 & 255), Float($0 & 255)) / 255
    }

    init?(device: MTLDevice, library: MTLLibrary, format: MTLPixelFormat, digits: MTLTexture) {
        func pipeline(_ vertex: String, _ fragment: String) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            let a = d.colorAttachments[0]!
            a.pixelFormat = format
            a.isBlendingEnabled = true
            a.sourceRGBBlendFactor = .one
            a.sourceAlphaBlendFactor = .one
            a.destinationRGBBlendFactor = .oneMinusSourceAlpha
            a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let a = pipeline("stripVertex", "stripFragment"), let b = pipeline("veilVertex", "stripSheet") else { return nil }
        self.device = device
        self.digits = digits
        shapes = a
        sheet = b
        precondition(MemoryLayout<StripShape>.stride == 48)
    }

    /// One frame, ready to be drawn (more than once: the top of the page is also drawn softened).
    struct Ready {
        fileprivate var picture: StripPicture
        fileprivate var buffer: MTLBuffer
        /// Where the shapes of each layer are: what lies under its media, and its tabs.
        fileprivate var under: [Range<Int>], over: [Range<Int>]
        fileprivate var sheets: [MTLTexture?]
        fileprivate var u: StripUniforms
    }

    typealias Media = (_ enc: MTLRenderCommandEncoder, _ range: Range<Int>, _ width: Int, _ height: Int) -> Void

    /// Draws the layouts that fade on their sheets. `media` draws a part of the frame's tiles.
    func ready(_ p: StripPicture, _ cmd: MTLCommandBuffer, page: CGSize, scale: CGFloat, width: Int, height: Int, background: MTLClearColor, format: MTLPixelFormat, media: Media) -> Ready? {
        var all: [StripShape] = [], under: [Range<Int>] = [], over: [Range<Int>] = []
        func rect(_ r: CGRect) -> SIMD4<Float> { SIMD4(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height)) }
        func color(_ i: Int) -> SIMD4<Float> { SIMD4(Self.colors[i % Self.colors.count], 1) }
        let paper = SIMD4(Float(background.red), Float(background.green), Float(background.blue), 1)
        for l in p.layers {
            let a = all.count
            all.append(StripShape(rect: SIMD4(Float(l.x0), 0, Float(l.x1 - l.x0), Float(page.height)), color: paper, kind: 0))
            for f in p.frames[l.frames] {
                all.append(StripShape(rect: rect(f.rect), color: color(f.color), radius: Float(p.sizes.frameRadius), line: Float(p.sizes.line), kind: 1, info: (f.openLeft ? 1 : 0) | (f.openRight ? 2 : 0)))
            }
            let b = all.count
            for t in p.tabs[l.tabs] {
                var c = color(t.color) * Float(p.sizes.tabAlpha)
                c.w = Float(p.sizes.tabAlpha)
                all.append(StripShape(rect: rect(t.rect), color: c, radius: 3, kind: 2, info: UInt32(clamping: t.count)))
            }
            under.append(a..<b)
            over.append(b..<all.count)
        }
        guard !all.isEmpty, let buffer = all.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { return nil }
        var r = Ready(picture: p, buffer: buffer, under: under, over: over, sheets: Array(repeating: nil, count: p.layers.count),
                      u: StripUniforms(viewSize: SIMD2(Float(page.width), Float(page.height)), scale: Float(scale)))
        var used = 0
        for (k, l) in p.layers.enumerated() where l.alpha < 0.999 {
            guard let to = sheet(used, width, height, format) else { continue }
            used += 1
            let d = MTLRenderPassDescriptor()
            d.colorAttachments[0].texture = to
            d.colorAttachments[0].loadAction = .clear
            d.colorAttachments[0].clearColor = MTLClearColor()
            d.colorAttachments[0].storeAction = .store
            guard let enc = cmd.makeRenderCommandEncoder(descriptor: d) else { continue }
            layer(k, r, enc, width, height, media)
            enc.endEncoding()
            r.sheets[k] = to
        }
        if used == 0 { sheets.removeAll() }     // (they are as large as the screen)
        return r
    }

    private func sheet(_ k: Int, _ w: Int, _ h: Int, _ format: MTLPixelFormat) -> MTLTexture? {
        if let s = sheets.first, s.width != w || s.height != h { sheets.removeAll() }
        while sheets.count <= k {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: max(1, w), height: max(1, h), mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            guard let t = device.makeTexture(descriptor: d) else { return nil }
            sheets.append(t)
        }
        return sheets[k]
    }

    private func layer(_ k: Int, _ r: Ready, _ enc: MTLRenderCommandEncoder, _ width: Int, _ height: Int, _ media: Media) {
        draw(r.under[k], r, enc)
        media(enc, r.picture.layers[k].tiles, width, height)
        draw(r.over[k], r, enc)
    }

    private func draw(_ range: Range<Int>, _ r: Ready, _ enc: MTLRenderCommandEncoder) {
        guard !range.isEmpty else { return }
        var u = r.u
        enc.setRenderPipelineState(shapes)
        enc.setVertexBuffer(r.buffer, offset: 0, index: 0)
        enc.setVertexBytes(&u, length: MemoryLayout<StripUniforms>.stride, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<StripUniforms>.stride, index: 1)
        enc.setFragmentTexture(digits, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: range.count, baseInstance: range.lowerBound)
    }

    /// The whole frame, back to front.
    func encode(_ r: Ready, _ enc: MTLRenderCommandEncoder, _ width: Int, _ height: Int, media: Media) {
        for k in r.picture.layers.indices {
            guard let s = r.sheets[k] else { layer(k, r, enc, width, height, media); continue }
            var cut: Float = 1, alpha = Float(r.picture.layers[k].alpha)
            enc.setRenderPipelineState(sheet)
            enc.setVertexBytes(&cut, length: 4, index: 0)
            enc.setFragmentBytes(&alpha, length: 4, index: 0)
            enc.setFragmentTexture(s, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }
}
