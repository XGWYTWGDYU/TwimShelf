import Metal

/// What the renderer asks of the app's thumbnails: here every media is one plain colour, by its id ("#rrggbb").
final class GridThumbnails {
    static let smallPoints: CGFloat = 134
    var onLoaded: (() -> Void)?
    private let device: MTLDevice
    private var made: [String: MTLTexture] = [:]
    init(device: MTLDevice, budgetMB: Int) { self.device = device }
    func setSizes(small: CGFloat, large: CGFloat) -> Bool { false }
    func beginFrame() {}
    func ready(_ items: [FeedItem], pixels: CGFloat, within limit: TimeInterval) {}
    func isLarge(pixels: CGFloat) -> Bool { false }
    func grantLarge(_ item: FeedItem, pixels: CGFloat) {}
    func texture(for item: FeedItem, pixels: CGFloat) -> MTLTexture? {
        if let t = made[item.mediaId] { return t }
        guard let rgb = UInt32(item.mediaId.dropFirst(), radix: 16),
              let t = device.makeTexture(descriptor: .texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)) else { return nil }
        var bgra = rgb | 0xff00_0000
        t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &bgra, bytesPerRow: 4)
        made[item.mediaId] = t
        return t
    }
}
