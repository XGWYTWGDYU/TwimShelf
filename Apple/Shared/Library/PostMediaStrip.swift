import SwiftUI

// MARK: - Where the media is among its post's

/// Above a post's text in the viewer: where the media on screen is among its post's. A post of
/// photos only shows them as small squares (tap one, or hold the row and slide along it, to go
/// to it); a post that also has videos shows a dot for each. One media alone shows nothing.
struct PostMediaStrip: View {
    let items: [FeedItem]
    let current: Int
    let onSelect: (Int) -> Void

    static let thumbSide: CGFloat = 40
    static let gap: CGFloat = 6
    static func wanted(_ items: [FeedItem]) -> Bool { ViewerRules.strip(videos: items.map { $0.kind == .video }) != .none }
    private var thumbs: Bool { ViewerRules.strip(videos: items.map { $0.kind == .video }) == .squares }

    var body: some View {
        Group {
            if thumbs {
                thumbRow
            } else {
                // (more dots than the width holds: the number instead)
                ViewThatFits(in: .horizontal) {
                    dotRow
                    Text("\(current + 1) / \(items.count)").font(.subheadline.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.4), radius: 2, x: 0, y: 1)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(current + 1) / \(items.count)")
        .accessibilityIdentifier("photoCounter")
        .accessibilityAdjustableAction { d in
            switch d {
            case .increment where current < items.count - 1: onSelect(current + 1)
            case .decrement where current > 0: onSelect(current - 1)
            default: break
            }
        }
    }

    private var dotRow: some View {
        HStack(spacing: 7) {
            ForEach(items.indices, id: \.self) { i in
                Circle()
                    .fill(Color.white.opacity(i == current ? 1 : 0.4))
                    .frame(width: 7, height: 7)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle().inset(by: -4))
                    #if os(iOS)
                    .onTapGesture { if i != current { onSelect(i) } }
                    #endif
            }
        }
        #if os(macOS)
        // held, the mouse goes through them, as over the squares
        .contentShape(Rectangle().inset(by: -4))
        .gesture(slide(slot: 14))
        #endif
        .shadow(color: .black.opacity(0.4), radius: 2, x: 0, y: 1)
        .animation(.easeOut(duration: 0.15), value: current)
    }

    private var thumbRow: some View {
        HStack(spacing: Self.gap) {
            ForEach(items.indices, id: \.self) { i in
                StripThumb(item: items[i], selected: i == current)
            }
        }
        .contentShape(Rectangle())
        // a touch picks the square under it, and sliding along the row goes through them
        .gesture(slide(slot: Self.thumbSide + Self.gap))
        .sensoryFeedback(.selection, trigger: current)
    }

    /// The one under the finger (or the mouse) that is held on the row; `slot`: from one to the next.
    private func slide(slot: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local).onChanged { v in
            let i = min(max(Int((v.location.x + Self.gap / 2) / slot), 0), items.count - 1)
            if i != current { onSelect(i) }
        }
    }
}

/// One photo of the strip, square-cropped; the one on screen is bright and outlined.
private struct StripThumb: View {
    let item: FeedItem
    let selected: Bool
    #if os(iOS)
    @State private var image: UIImage?
    private var loader: MediaLoader { .shared }
    #else
    @State private var image: NSImage?
    private var loader: MacMediaLoader { .shared }
    #endif

    var body: some View {
        ZStack {
            Color.white.opacity(0.18)
            #if os(iOS)
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            #else
            if let image { Image(nsImage: image).resizable().scaledToFill() }
            #endif
        }
        .frame(width: PostMediaStrip.thumbSide, height: PostMediaStrip.thumbSide)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.white, lineWidth: selected ? 2 : 0))
        .opacity(selected ? 1 : 0.6)
        .animation(.easeOut(duration: 0.12), value: selected)
        .onAppear(perform: load)
        .onChange(of: item.mediaId) { _, _ in image = nil; load() }
    }

    private func load() {
        let px = PostMediaStrip.thumbSide * 3
        // whatever the card or the page already decoded; otherwise a small one, after the pages
        if let img = loader.anyCached(item, near: px) { image = img; return }
        let id = item.mediaId
        #if os(iOS)
        loader.load(item, maxPixel: px, background: true) { img in if id == item.mediaId { image = img } }
        #else
        loader.load(item, maxPixel: px) { img in if id == item.mediaId { image = img } }
        #endif
    }
}
