import AppKit
import SwiftUI

/// The post beside the media in a wide viewer opened from 浏览, as X on the web: the author, all
/// of the text (selectable, links work), the link to the post, then its tags (a post with no
/// text may show only its tags).
struct MacPostPanel: View {
    let item: FeedItem?


    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if let item {
                PanelSplit {
                    ScrollView { post(item) }
                    if !item.tags.isEmpty { ScrollView { tags(item) }.scrollBounceBehavior(.basedOnSize) }
                }
                // from the very top (the viewer's title bar has nothing on this side)
                .ignoresSafeArea(edges: .top)
                .id(item.postId)
            }
        }
        .overlay(alignment: .leading) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1).ignoresSafeArea() }
    }

    private func post(_ item: FeedItem) -> some View {
        // the sizes of X's post on the web (a 15 pt name and handle, 17 pt text)
        VStack(alignment: .leading, spacing: 14) {
            if item.authorName != nil || item.screenName != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let name = item.authorName { Text(name).font(.system(size: 16, weight: .bold)) }
                    if let sn = item.screenName { Text("@" + sn).font(.system(size: 15)).foregroundStyle(.secondary) }
                }
            }
            if let text = item.text, !text.isEmpty {
                Text(PostCaptionView.linked(text))
                    .font(.system(size: 17))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let s = item.url, let url = URL(string: s) {
                Link(destination: url) {
                    Text(s).font(.system(size: 15)).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .help(s)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
    }

    private func tags(_ item: FeedItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // a line between the post and its tags (none when the tags are all there is)
            if item.authorName != nil || item.screenName != nil || !(item.text ?? "").isEmpty || item.url != nil { Divider() }
            PanelTagFlow(spacing: 8) {
                ForEach(item.tags, id: \.label) { t in
                    HStack(spacing: 6) {
                        Circle().fill(Color(nsColor: NSColor.tagColor(t))).frame(width: 7, height: 7)
                        Text(t.label).font(.system(size: 14, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(EdgeInsets(top: 0, leading: 20, bottom: 20, trailing: 20))
    }
}

/// The post fills the panel and scrolls; its tags stand at the bottom, with half the panel at most.
private struct PanelSplit: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { proposal.replacingUnspecifiedDimensions() }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var top = bounds.height
        if subviews.count > 1 {
            let tags = min(subviews[1].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height, bounds.height / 2)
            top -= tags
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + top), proposal: ProposedViewSize(width: bounds.width, height: tags))
        }
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: top))
    }
}

/// Tags in rows, wrapping to the panel's width.
private struct PanelTagFlow: Layout {
    var spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { y += row + spacing; x = 0; row = 0 }
            x += s.width + spacing
            row = max(row, s.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + s.width > bounds.maxX { y += row + spacing; x = bounds.minX; row = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            row = max(row, s.height)
        }
    }
}

/// The caption's host: as tall as the viewer (the caption sits at its bottom and may grow), but
/// only the caption itself takes clicks; above it they reach the media.
final class CaptionHostView: NSHostingView<PostCaptionView> {
    var contentHeight: CGFloat = 0
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        // not flipped: y runs up from the bottom edge
        return p.y <= contentHeight ? super.hitTest(point) : nil
    }
}

/// Where the media on screen is among its post's: a dot for each, the current one bright. A
/// click on a dot goes to that media.
struct MacPostDots: View {
    let count: Int
    let current: Int
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<count, id: \.self) { i in
                Circle()
                    .fill(Color.white.opacity(i == current ? 1 : 0.4))
                    .frame(width: 7, height: 7)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle().inset(by: -4))
                    .onTapGesture { if i != current { onSelect(i) } }
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 2, x: 0, y: 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(current + 1) / \(count)")
    }
}
