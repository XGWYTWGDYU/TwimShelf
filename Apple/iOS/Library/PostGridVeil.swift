import Metal
import UIKit

/// The top of a `PostGridView`, softer and darker towards the edge: drawn with the shaders `MediaGridView`
/// has for it, so that both look the same. (No material of the system grows soft little by little.)
/// The tiles under it are drawn once more, small, and that picture is what is blurred.
final class PostGridVeil: UIView {
    private struct Uniforms { var size: SIMD2<Float>; var radius: Float; var dark: Float; var step: SIMD2<Float> }

    override static var layerClass: AnyClass { CAMetalLayer.self }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }
    private let queue: MTLCommandQueue, blur: MTLRenderPipelineState, over: MTLRenderPipelineState
    private var strips: [MTLTexture] = []

    init?(device: MTLDevice?) {
        guard let device, let q = device.makeCommandQueue(), let library = device.makeDefaultLibrary() else { return nil }
        func pipeline(_ fragment: String) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "veilVertex")
            d.fragmentFunction = library.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let b = pipeline("veilBlur"), let o = pipeline("veilFragment") else { return nil }
        queue = q
        blur = b
        over = o
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        metal.device = device
        metal.pixelFormat = .bgra8Unorm
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metal.isOpaque = false
        // it is on screen in the same moment as the scrolled tiles
        metal.presentsWithTransaction = true
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `strength`: 0 at the top of the page, 1 once it has scrolled a little.
    func show(_ list: UIScrollView, except header: UIView?, background: UIColor, strength: CGFloat) {
        alpha = strength
        // (a dot to the point: nothing in it is sharp)
        let w = Int(bounds.width), h = Int(bounds.height)
        guard strength > 0.01, w > 8, h > 8, window != nil, let device = metal.device else { return }
        if strips.first?.width != w || strips.first?.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            strips = (0..<2).compactMap { _ in device.makeTexture(descriptor: d) }
            metal.drawableSize = CGSize(width: w, height: h)
        }
        guard strips.count == 2, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        ctx.setFillColor(background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.interpolationQuality = .low
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        let page = CGRect(x: 0, y: list.contentOffset.y, width: bounds.width, height: bounds.height)
        for v in list.subviews.filter({ $0 !== header && !$0.isHidden && $0 is UICollectionReusableView && $0.frame.intersects(page) }).sorted(by: { $0.layer.zPosition < $1.layer.zPosition }) {
            ctx.saveGState()
            ctx.translateBy(x: v.frame.minX, y: v.frame.minY - page.minY)
            v.layer.render(in: ctx)
            ctx.restoreGState()
        }
        guard let data = ctx.data, let cmd = queue.makeCommandBuffer(), let drawable = metal.nextDrawable() else { return }
        // (the last frame may still read the textures: the picture goes in through a buffer of its own)
        guard let buffer = device.makeBuffer(bytes: data, length: w * h * 4, options: .storageModeShared), let blit = cmd.makeBlitCommandEncoder() else { return }
        blit.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: w * 4, sourceBytesPerImage: w * h * 4, sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: strips[0], destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
        let size = SIMD2(Float(w), Float(h))
        func pass(_ state: MTLRenderPipelineState, _ from: MTLTexture, _ to: MTLTexture, _ u: Uniforms) {
            let d = MTLRenderPassDescriptor()
            d.colorAttachments[0].texture = to
            d.colorAttachments[0].loadAction = .clear
            d.colorAttachments[0].storeAction = .store
            guard let e = cmd.makeRenderCommandEncoder(descriptor: d) else { return }
            var cut: Float = 1, u = u
            e.setRenderPipelineState(state)
            e.setVertexBytes(&cut, length: 4, index: 0)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
            e.setFragmentTexture(from, index: 0)
            e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            e.endEncoding()
        }
        pass(blur, strips[0], strips[1], Uniforms(size: size, radius: GridRenderer.veilRadius, dark: 0, step: SIMD2(1, 0) / size))
        pass(blur, strips[1], strips[0], Uniforms(size: size, radius: GridRenderer.veilRadius, dark: 0, step: SIMD2(0, 1) / size))
        pass(over, strips[0], drawable.texture, Uniforms(size: .zero, radius: 0, dark: GridRenderer.veilDark, step: .zero))
        cmd.commit()
        cmd.waitUntilScheduled()
        drawable.present()
    }
}
