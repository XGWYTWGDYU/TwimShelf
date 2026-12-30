import SwiftUI

/// Where the storage pages lead (each app opens its own pages).
struct StorageLinks {
    var models: () -> Void
    var optimizeStorage: (() -> Void)?
    var importRecords: (() -> Void)?
    /// A part's page: iOS pushes it, the Mac shows it as a sheet (nil: the view shows the sheet itself).
    var openPart: ((String) -> Void)?
    /// Clears everything on this device (the app asks first).
    var wipe: (() -> Void)?
}

/// The numbers of 存储空间, shared by the page and a part's page: the last measurement shows at
/// once, and each group is replaced as it is measured again (quickest first), so nothing waits for
/// the slowest group.
@MainActor
final class StorageModel: ObservableObject {
    static let shared = StorageModel()

    @Published private(set) var groups: [String: Core.StorageGroup] = [:]
    /// Measured in this round (the others still show the last measurement, or nothing yet).
    @Published private(set) var fresh: Set<String> = []
    @Published private(set) var measuring = false
    @Published private(set) var error: String?
    @Published private(set) var clearing: String?
    @Published var result: ClearResult?

    struct ClearResult: Identifiable {
        let id = UUID()
        let freed: UInt64
        let skipped: [(path: String, reason: String)]
        var message: String { skipped.prefix(10).map { "\($0.path)\n\($0.reason)" }.joined(separator: "\n\n") }
    }

    private init() {
        for g in StorageReport.last { groups[g.key] = g }
    }

    /// The parts to show, biggest first: what has a size, and while measuring the groups not
    /// measured yet that always have one (so the page has its shape from the start).
    var parts: [String] {
        let always: Set<String> = ["photos", "videos", "database", "app"]
        return StorageReport.order.filter { key in
            if let g = groups[key], g.bytes > 0 { return true }
            return measuring && !fresh.contains(key) && always.contains(key)
        }
        .sorted { (groups[$0]?.bytes ?? 0) > (groups[$1]?.bytes ?? 0) }
    }
    var total: UInt64 { parts.reduce(0) { $0 + (groups[$1]?.bytes ?? 0) } }
    func bytes(_ key: String) -> UInt64 { groups[key]?.bytes ?? 0 }
    func files(_ key: String) -> UInt64 { groups[key]?.files ?? 0 }
    /// Known for this round, or still the last measurement (or nothing yet).
    func isFresh(_ key: String) -> Bool { fresh.contains(key) }
    func known(_ key: String) -> Bool { groups[key] != nil }

    func measure() {
        guard !measuring else { return }
        measuring = true
        error = nil
        fresh = []
        StorageReport.measureEach(group: { [weak self] g in
            guard let self else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                self.groups[g.key] = g
                self.fresh.insert(g.key)
            }
        }, done: { [weak self] failure in
            guard let self else { return }
            self.measuring = false
            if let failure { self.error = failure.localizedDescription }
            else { StorageReport.last = StorageReport.order.compactMap { self.groups[$0] } }
        })
    }

    /// Clears one part (asked first by the page), then measures it again.
    func clear(_ key: String) {
        guard clearing == nil else { return }
        let before = bytes(key)
        clearing = key
        StorageReport.clear([key]) { [weak self] skipped in
            StorageReport.measureEach([key], group: { g in
                guard let self else { return }
                withAnimation(.spring(duration: 0.4)) { self.groups[g.key] = g; self.fresh.insert(g.key) }
                self.result = ClearResult(freed: before > g.bytes ? before - g.bytes : 0, skipped: skipped)
            }, done: { _ in
                guard let self else { return }
                self.clearing = nil
                StorageReport.last = StorageReport.order.compactMap { self.groups[$0] }
            })
        }
    }

    /// What clearing a part frees, for the 推荐 rows: the parts this page can clear, biggest first.
    var recommendations: [String] {
        ["bin", "thumbnails", "cache"].filter { bytes($0) > 0 }.sorted { bytes($0) > bytes($1) }
    }
}

enum StorageLook {
    static let colors: [Color] = [.indigo, .orange, .red, .brown, .blue, .teal, .purple, .green, .gray, .cyan]
    static func color(_ key: String) -> Color { colors[(StorageReport.palette[key] ?? 0) % colors.count] }

    static func symbol(_ key: String) -> String {
        switch key {
        case "photos": "photo.fill"
        case "videos": "video.fill"
        case "previews": "photo.on.rectangle"
        case "bin": "trash.fill"
        case "database": "cylinder.split.1x2.fill"
        case "libraryOther": "doc.fill"
        case "models": "sparkles"
        case "thumbnails": "square.grid.2x2.fill"
        case "cache": "internaldrive.fill"
        case "app": "app.fill"
        default: "folder.fill"
        }
    }

    static var isMac: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }
}

/// A part's coloured tile (the app's own icon for the app).
struct StorageBadge: View {
    let key: String
    var side: CGFloat = 26
    var body: some View {
        if key == "app", let icon = Self.appIcon {
            icon.frame(width: side, height: side).clipShape(RoundedRectangle(cornerRadius: side * 0.27, style: .continuous))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.27, style: .continuous).fill(StorageLook.color(key))
                Image(systemName: StorageLook.symbol(key)).font(.system(size: side * 0.5, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: side, height: side)
        }
    }

    private static var appIcon: AnyView? {
        #if os(iOS)
        let icons = (Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let img = (icons?["CFBundleIconFiles"] as? [String])?.last.flatMap { UIImage(named: $0) } ?? UIImage(named: "AppIcon")
        guard let img else { return nil }
        return AnyView(Image(uiImage: img).resizable().scaledToFill())
        #elseif os(macOS)
        return AnyView(Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFill())
        #else
        return nil
        #endif
    }
}

/// 存储空间, as the system's own Storage page (iOS, iPadOS and the Mac): the library's total
/// over a bar of its parts, 推荐 (what can be cleared and how much it frees), and a row for each
/// part that opens its page. Clearing everything is its last row.
struct StorageUsageView: View {
    let links: StorageLinks
    @ObservedObject private var m = StorageModel.shared
    /// The Mac: the part shown in a sheet when the host does not open it itself.
    @State private var sheet: SheetPart?
    @State private var didMeasure = false
    private struct SheetPart: Identifiable { let key: String; var id: String { key } }

    init(links: StorageLinks) { self.links = links }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            summaryCard
            if let e = m.error {
                Text(L("storage.failed", e)).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
            if !m.recommendations.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("storage.recommendations"))
                        .font(StorageLook.isMac ? .system(size: 13, weight: .semibold) : .system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        // on the Mac where the rows of the card start, as the settings headings do
                        .padding(.horizontal, StorageLook.isMac ? 16 : 4)
                    card {
                        ForEach(Array(m.recommendations.enumerated()), id: \.element) { i, key in
                            if i > 0 { Divider().padding(.leading, 56) }
                            recommendationRow(key)
                        }
                    }
                }
            }
            card {
                ForEach(Array(m.parts.enumerated()), id: \.element) { i, key in
                    if i > 0 { Divider().padding(.leading, 56) }
                    partRow(key)
                }
            }
            if let wipe = links.wipe { card { wipeRow(wipe) } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            guard !didMeasure else { return }
            didMeasure = true
            m.measure()
        }
        .sheet(item: $sheet) { p in
            StoragePartView(key: p.key, links: links, close: { sheet = nil })
        }
    }

    private func open(_ key: String) {
        if let o = links.openPart { o(key) } else { sheet = SheetPart(key: key) }
    }

    // MARK: Pieces

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L("common.library"))
                    .font(StorageLook.isMac ? .system(size: 14, weight: .semibold) : .system(size: 17, weight: .semibold))
                Spacer(minLength: 8)
                if StorageLook.isMac && m.measuring { ProgressView().controlSize(.small) }
                Text(m.total > 0 ? StorageReport.bytes(m.total) : L("storage.measuring"))
                    .font(StorageLook.isMac ? .system(size: 13) : .system(size: 15))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
            }
            StorageSegmentedBar(parts: m.parts.filter { m.bytes($0) > 0 }.map { (key: $0, bytes: m.bytes($0)) }, colorOf: StorageLook.color)
                .frame(height: StorageLook.isMac ? 20 : 18)
                .accessibilityHidden(true)
            StorageLegendFlow(hSpacing: 14, vSpacing: 6) {
                ForEach(m.parts.filter { m.bytes($0) > 0 }, id: \.self) { key in
                    HStack(spacing: 5) {
                        Circle().fill(StorageLook.color(key)).frame(width: 8, height: 8)
                        Text(StorageReport.title(key)).font(.system(size: StorageLook.isMac ? 11.5 : 12)).foregroundStyle(.primary).lineLimit(1)
                    }
                }
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private func recommendationRow(_ key: String) -> some View {
        Button { open(key) } label: {
            HStack(alignment: .top, spacing: 0) {
                // its top level with the title's (the text starts 11 pt down, its glyphs a little lower)
                StorageBadge(key: key).padding(.top, 12).frame(width: 56, alignment: .top)
                VStack(alignment: .leading, spacing: 3) {
                    Text(actionTitle(key)).font(.system(size: StorageLook.isMac ? 13.5 : 16)).foregroundStyle(.primary)
                    Text(L("storage.rec.free", StorageReport.bytes(m.bytes(key))) + " " + StorageReport.detail(key))
                        .font(.system(size: StorageLook.isMac ? 12 : 14)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 11)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.tertiary)
                    .padding(.top, 14).padding(.trailing, 16)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("storageRec-" + key)
    }

    private func partRow(_ key: String) -> some View {
        Button { open(key) } label: {
            HStack(spacing: 0) {
                StorageBadge(key: key).frame(width: 56, height: StorageLook.isMac ? 42 : 48)
                Text(StorageReport.title(key)).font(.system(size: StorageLook.isMac ? 13.5 : 16)).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 8)
                if StorageLook.isMac && !m.isFresh(key) && m.measuring { ProgressView().controlSize(.mini).padding(.trailing, 6) }
                Text(m.known(key) ? StorageReport.bytes(m.bytes(key)) : "—")
                    .font(.system(size: StorageLook.isMac ? 13 : 15))
                    .monospacedDigit()
                    .foregroundStyle(m.isFresh(key) || !m.measuring ? .primary : .tertiary)
                    .contentTransition(.numericText())
                #if os(macOS)
                Image(systemName: "info.circle").font(.system(size: 16)).foregroundStyle(.secondary)
                    .frame(width: 32).padding(.leading, 6).padding(.trailing, 10)
                #else
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.tertiary)
                    .padding(.leading, 8).padding(.trailing, 16)
                #endif
            }
            .frame(minHeight: StorageLook.isMac ? 42 : 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("storage-" + key)
    }

    /// Clearing everything: the last thing on the page that measures it.
    private func wipeRow(_ wipe: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: wipe) {
            HStack(spacing: 0) {
                Image(systemName: "trash.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(.red))
                    .frame(width: 56)
                Text(L("settings.wipe.button")).font(.system(size: StorageLook.isMac ? 13.5 : 16)).foregroundStyle(.red)
                Spacer(minLength: 8)
            }
            .frame(minHeight: StorageLook.isMac ? 42 : 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("wipeAll")
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 0) { content() }.background(cardBackground)
    }

    /// Each section on a gray of its own, as System Settings › Storage on the Mac; iOS: white
    /// sections on the grouped gray of every settings page (see StorageViewController).
    @ViewBuilder private var cardBackground: some View {
        #if os(iOS)
        RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground))
        #else
        RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .quaternarySystemFill))
        #endif
    }
}

/// What clearing a part is called (the parts that cannot be cleared: their name).
func actionTitle(_ key: String) -> String {
    switch key {
    case "bin": L("trash.emptyEllipsis")
    case "thumbnails": L("storage.action.thumbnails")
    case "cache": L("storage.action.cache")
    default: StorageReport.title(key)
    }
}

/// A part's own page (iOS: pushed; the Mac: a sheet), as the system's page for an app or a kind
/// of file: how big it is and what it holds, what it is, and what can be done about it — clearing
/// it (asked first, with what clearing means), or the page where it is managed, or why it stays.
struct StoragePartView: View {
    let key: String
    let links: StorageLinks
    /// The Mac's sheet: 完成.
    var close: (() -> Void)?
    @ObservedObject private var m = StorageModel.shared
    @State private var confirming = false

    private var canClear: Bool { StorageReport.clearable.contains(key) }
    private var bytes: UInt64 { m.bytes(key) }
    private var files: UInt64 { m.files(key) }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            form.formStyle(.grouped)
            Divider()
            HStack {
                if m.clearing == key { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("common.done")) { close?() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(width: 520, height: 520)
        .modifier(Confirm(key: key, bytes: bytes, confirming: $confirming) { m.clear(key) })
        .alert(item: $m.result) { r in resultAlert(r) }
        #else
        form
            .navigationTitle(StorageReport.title(key))
            .modifier(Confirm(key: key, bytes: bytes, confirming: $confirming) { m.clear(key) })
            .alert(item: $m.result) { r in resultAlert(r) }
        #endif
    }

    private var form: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    StorageBadge(key: key, side: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(StorageReport.title(key)).font(.headline)
                        HStack(spacing: 6) {
                            Text(m.known(key) ? StorageReport.bytes(bytes) : L("storage.measuring"))
                                .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                            if StorageLook.isMac && m.measuring && !m.isFresh(key) { ProgressView().controlSize(.mini) }
                        }
                    }
                }
                .padding(.vertical, 4)
                fact(L("storage.fact.share"), m.total > 0 ? StorageReport.percent(Double(bytes) / Double(m.total)) : "—")
                if files > 0 && key != "app" {
                    fact(L("storage.fact.files"), "\(files)")
                    if ["photos", "videos", "bin", "previews", "thumbnails"].contains(key) {
                        fact(L("storage.fact.average"), StorageReport.bytes(bytes / max(files, 1)))
                    }
                }
                if key == "database", let st = ActivityCenter.shared.stats {
                    fact(L("common.posts"), "\(st.posts)")
                    fact(L("common.tags"), "\(st.tags)")
                }
            }
            Section(L("storage.section.about")) {
                Text(StorageReport.detail(key)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Section {
                Text(note).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if canClear {
                    Button(role: .destructive) { confirming = true } label: { Text(actionTitle(key)) }
                        .disabled(bytes == 0 || m.clearing != nil)
                        .accessibilityIdentifier("storageClear-" + key)
                }
                if let l = link {
                    Button(l.title, action: l.go)
                }
            } header: {
                Text(L("storage.section.actions"))
            }
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).monospacedDigit().contentTransition(.numericText()) }
    }

    /// What clearing means, or why the part stays.
    private var note: String {
        switch key {
        case "bin": L("storage.after.bin")
        case "thumbnails": L("storage.after.thumbnails")
        case "cache": L("storage.after.cache")
        case "photos", "videos": L("storage.keep.media")
        case "previews": L("storage.keep.previews")
        case "models": L("storage.keep.models")
        case "database": L("storage.keep.database")
        case "libraryOther": L("storage.keep.libraryOther")
        default: L("storage.keep.app")
        }
    }

    /// The page where the part is managed, if it has one.
    private var link: (title: String, go: () -> Void)? {
        switch key {
        case "photos", "videos", "previews": links.optimizeStorage.map { go in (L("offload.title"), { close?(); go() }) }
        case "models": (L("common.aiModels"), { close?(); links.models() })
        case "libraryOther": links.importRecords.map { go in (L("common.importRecords"), { close?(); go() }) }
        default: nil
        }
    }

    private func resultAlert(_ r: StorageModel.ClearResult) -> Alert {
        Alert(title: Text(L("storage.clear.done", StorageReport.bytes(r.freed))),
              message: r.skipped.isEmpty ? nil : Text(L("storage.clear.skipped") + "\n\n" + r.message))
    }

    private struct Confirm: ViewModifier {
        let key: String
        let bytes: UInt64
        @Binding var confirming: Bool
        let clear: () -> Void
        func body(content: Content) -> some View {
            content.confirmationDialog(key == "bin" ? L("trash.emptyTitle") : L("storage.clearGroup.title", StorageReport.title(key)),
                                       isPresented: $confirming, titleVisibility: .visible) {
                Button(L("storage.clear.confirm"), role: .destructive, action: clear)
                Button(L("common.cancel"), role: .cancel) {}
            } message: {
                Text(L("storage.clear.message", StorageReport.bytes(bytes)) + (key == "bin" ? "\n" + L("storage.clear.binWarning") : ""))
            }
        }
    }
}

extension View {
    /// Blue liquid glass, on systems before it a plain blue button of the same shape.
    @ViewBuilder func blueGlassButton() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            buttonStyle(.glassProminent).buttonBorderShape(.capsule).tint(.blue)
        } else {
            buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(.blue)
        }
    }
}

/// Horizontal multi-colour segmented storage bar modeled on Apple System Settings → Storage.
private struct StorageSegmentedBar: View {
    let parts: [(key: String, bytes: UInt64)]
    let colorOf: (String) -> Color

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let gap: CGFloat = parts.count > 1 ? 1.5 : 0
            let totalGap = gap * CGFloat(max(0, parts.count - 1))
            let usable = max(0, w - totalGap)
            let total = max(1.0, Double(parts.reduce(0) { $0 + $1.bytes }))
            let raw = parts.map { max(4.0, usable * CGFloat(Double($0.bytes) / total)) }
            let sum = max(1.0, raw.reduce(0, +))
            let widths = raw.map { $0 * (usable / sum) }

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                HStack(spacing: gap) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                        Rectangle()
                            .fill(colorOf(part.key))
                            .frame(width: widths[i])
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }
}

/// Wrapping horizontal legend layout for the storage bar's category dots.
private struct StorageLegendFlow: Layout {
    var hSpacing: CGFloat = 14
    var vSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW {
                x = 0; y += rowH + vSpacing; rowH = 0
            }
            x += sz.width + hSpacing
            rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW.isFinite ? maxW : x, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX {
                x = bounds.minX; y += rowH + vSpacing; rowH = 0
            }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + hSpacing
            rowH = max(rowH, sz.height)
        }
    }
}
