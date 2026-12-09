import SwiftUI
import QuickLook
#if os(iOS)
import UIKit
private typealias PlatformImage = UIImage
#else
import AppKit
private typealias PlatformImage = NSImage
#endif

/// An import record's duplicates: the library's media with the same content as each file, in a
/// grid of their own (the record's page, not 浏览: nothing of the feed's state is touched). Each
/// tile is the library's copy with the imported file's name under it; opening one shows it in
/// Quick Look, with the others a swipe away.
struct ImportDuplicatesView: View {
    let duplicates: [ImportDuplicate]
    @State private var preview: URL?

    private var urls: [URL] { duplicates.compactMap(\.viewURL) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(L("import.dups.footer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 180), spacing: 12)], alignment: .leading, spacing: 16) {
                    ForEach(duplicates) { d in
                        DuplicateTile(duplicate: d) { preview = d.viewURL }
                    }
                }
            }
            .padding(16)
        }
        .quickLookPreview($preview, in: urls)
        .accessibilityIdentifier("importDuplicates")
    }
}

private struct DuplicateTile: View {
    let duplicate: ImportDuplicate
    let open: () -> Void
    @State private var image: PlatformImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: open) {
                Color.secondary.opacity(0.12)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { thumbnail }
                    .overlay(alignment: .bottomLeading) {
                        if duplicate.item?.kind == .video {
                            Image(systemName: "play.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(5)
                                .background(.black.opacity(0.45), in: Circle())
                                .padding(6)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(duplicate.viewURL == nil)
            Text(duplicate.name)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
            if duplicate.item == nil {
                Text(L("import.dups.gone"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(duplicate.name + (duplicate.item == nil ? L("list.separator") + L("import.dups.gone") : ""))
        .accessibilityAddTraits(duplicate.viewURL == nil ? [] : .isButton)
        .accessibilityIdentifier("dup-\(duplicate.index)")
        .onAppear(perform: load)
    }

    @ViewBuilder private var thumbnail: some View {
        if let image {
            #if os(iOS)
            Image(uiImage: image).resizable().scaledToFill()
            #else
            Image(nsImage: image).resizable().scaledToFill()
            #endif
        } else if duplicate.item == nil {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
    }

    private func load() {
        guard image == nil, let item = duplicate.item else { return }
        #if os(iOS)
        _ = MediaLoader.shared.load(item, maxPixel: 360) { image = $0 }
        #else
        _ = MacMediaLoader.shared.load(item, maxPixel: 360) { image = $0 }
        #endif
    }
}
