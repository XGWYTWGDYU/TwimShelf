import SwiftUI
import UIKit

/// What stands above a grid's pictures and scrolls with them, as in Photos: one of its pictures
/// across the page with the name and count at its foot, or just the name and count.
struct PlaceHeader: View {
    let title: String, symbol: String, count: Int
    var cover: FeedItem?
    var side: CGFloat = 20
    /// The cover is there: is it dark at the top, where the clock stands?
    var onCover: (Bool) -> Void = { _ in }
    /// Room under the words, on a cover and without one.
    static let coverFoot: CGFloat = 20, plainFoot: CGFloat = 12

    var body: some View {
        if let cover {
            // the picture stays as it is: only the letters have a shadow, as on a folder's cover
            CoverPicture(item: cover, onShown: onCover)
                .overlay(alignment: .bottomLeading) {
                    words.foregroundStyle(.white).shadow(color: .black.opacity(0.75), radius: 2.5, y: 1)
                        .padding(.horizontal, side).padding(.bottom, Self.coverFoot)
                }
        } else {
            words.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading).padding(.horizontal, side).padding(.bottom, Self.plainFoot)
        }
    }
    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 34, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6).accessibilityAddTraits(.isHeader).accessibilityIdentifier("placeTitle")
            if count > 0 { Label(L("place.count", count), systemImage: symbol).labelStyle(Tight()).font(.system(size: 15, weight: .semibold)).accessibilityIdentifier("placeCount") }
        }
    }
    private struct Tight: LabelStyle { func makeBody(configuration c: Configuration) -> some View { HStack(spacing: 5) { c.icon.font(.system(size: 13, weight: .semibold)); c.title } } }

    /// The picture for the top: a favorite, else the first wide one, else the first.
    static func cover(_ items: [FeedItem]) -> FeedItem? {
        let some = items.prefix(200)
        return some.first { $0.isFavorite && $0.width > $0.height } ?? some.first { $0.width > $0.height } ?? some.first
    }
}

/// A picture (or a video's first frame) that fills its place.
private struct CoverPicture: View {
    static let pixels: CGFloat = 2048
    let item: FeedItem
    let onShown: (Bool) -> Void
    @State private var shown: (id: String, image: UIImage)?

    var body: some View {
        Color(uiColor: .secondarySystemBackground)
            .overlay { if let image = picture { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .accessibilityHidden(true)
            .task(id: item.mediaId) {
                let image = await withCheckedContinuation { c in _ = MediaLoader.shared.load(item, maxPixel: Self.pixels) { c.resume(returning: $0) } }
                guard !Task.isCancelled, let image else { return }
                shown = (item.mediaId, image)
                onShown(Self.isDarkAtTop(image))
            }
    }
    private var picture: UIImage? { shown?.id == item.mediaId ? shown?.image : MediaLoader.shared.anyCached(item, near: Self.pixels) }

    /// The brightness of the picture's upper part, drawn onto a single dot.
    private static func isDarkAtTop(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage, let top = cg.cropping(to: CGRect(x: 0, y: 0, width: cg.width, height: max(1, cg.height / 6))) else { return true }
        var dot: [UInt8] = [0]
        dot.withUnsafeMutableBytes { b in
            guard let c = CGContext(data: b.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            c.interpolationQuality = .medium
            c.draw(top, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return dot[0] < 150
    }
}

/// Lets the page on top choose the colour of the status bar.
final class PageNavigationController: UINavigationController {
    override var childForStatusBarStyle: UIViewController? { topViewController }
}
