import SwiftUI

/// 存储空间: styled after Apple System Settings → Storage (iOS, iPadOS and macOS):
/// a top card with a horizontal multi-colour segmented bar and wrapping legend, followed by
/// a full-width breakdown list with selectable clearable categories and expandable details.
struct StorageUsageView: View {
    /// Kept for call-site compatibility (navigation bar already shows the title on iOS and macOS).
    let showsTitle: Bool
    /// Opens the models' page (the page of 模型 is each app's own).
    let manageModels: () -> Void

    @State private var usage: Core.StorageUsage?
    @State private var error: String?
    @State private var selected = StorageReport.selectedAtFirst
    @State private var expanded: Set<String> = []
    @State private var clearing = false
    @State private var confirming = false
    @State private var result: ClearResult?
    /// Went to manage the models: they may be gone when this page shows again.
    @State private var stale = false

    private struct ClearResult: Identifiable {
        let id = UUID()
        let freed: UInt64
        let skipped: [(path: String, reason: String)]
        var message: String { skipped.prefix(10).map { "\($0.path)\n\($0.reason)" }.joined(separator: "\n\n") }
    }

    private static let colors: [Color] = [.indigo, .orange, .red, .brown, .blue, .teal, .purple, .green, .gray, .cyan]
    private static func color(_ key: String) -> Color { colors[(StorageReport.palette[key] ?? 0) % colors.count] }

    private static func symbol(_ key: String) -> String {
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

    private var parts: [Core.StorageGroup] { (usage?.groups ?? []).filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes } }
    private var totalBytes: UInt64 { parts.reduce(0) { $0 + $1.bytes } }
    private var total: Double { max(1, Double(totalBytes)) }
    private var chosen: [Core.StorageGroup] { parts.filter { StorageReport.clearable.contains($0.key) && selected.contains($0.key) } }

    var body: some View {
        VStack(spacing: 16) {
            if usage != nil {
                summaryBarCard
                breakdownCard
                #if os(iOS)
                Button(L("storage.refresh")) { measure() }
                    .disabled(clearing)
                    .padding(.top, 4)
                #endif
            } else {
                VStack(spacing: 12) {
                    if error == nil { ProgressView() }
                    Text(error.map { L("storage.failed", $0) } ?? L("storage.measuring")).foregroundStyle(.secondary)
                    if error != nil { Button(L("storage.refresh")) { measure() } }
                }
                .frame(maxWidth: .infinity, minHeight: 320)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            if usage == nil || stale { measure() }
            stale = false
        }
        .confirmationDialog(L("storage.clear.title"), isPresented: $confirming, titleVisibility: .visible) {
            Button(L("storage.clear.confirm"), role: .destructive) { clear() }
            Button(L("common.cancel"), role: .cancel) {}
        } message: {
            let freed = StorageReport.bytes(chosen.reduce(0) { $0 + $1.bytes })
            Text(L("storage.clear.message", freed) + (selected.contains("bin") ? "\n" + L("storage.clear.binWarning") : ""))
        }
        .alert(item: $result) { r in
            Alert(title: Text(L("storage.clear.done", StorageReport.bytes(r.freed))),
                  message: r.skipped.isEmpty ? nil : Text(L("storage.clear.skipped") + "\n\n" + r.message))
        }
    }

    // MARK: - Top Summary Bar Card (Apple System Settings style)

    private var summaryBarCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L("common.library"))
                    .font(isMac ? .system(size: 14, weight: .semibold) : .system(size: 17, weight: .semibold))
                Spacer(minLength: 8)
                Text(StorageReport.bytes(totalBytes))
                    .font(isMac ? .system(size: 13) : .system(size: 15))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                #if os(macOS)
                Button(L("storage.refresh")) { measure() }
                    .controlSize(.small)
                    .disabled(clearing)
                #endif
            }

            StorageSegmentedBar(parts: parts, colorOf: Self.color)
                .frame(height: isMac ? 20 : 18)
                .accessibilityHidden(true)

            StorageLegendFlow(hSpacing: 14, vSpacing: 6) {
                ForEach(parts, id: \.key) { part in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Self.color(part.key))
                            .frame(width: 8, height: 8)
                        Text(StorageReport.title(part.key))
                            .font(.system(size: isMac ? 11.5 : 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(isMac ? 16 : 16)
        .background(cardBackground)
    }

    // MARK: - Breakdown List Card

    private var breakdownCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.element.key) { i, part in
                if i > 0 { Divider().padding(.leading, 56) }
                row(part)
            }

            let size = chosen.reduce(0) { $0 + $1.bytes }
            #if os(macOS)
            Divider()
            HStack(spacing: 10) {
                if size > 0 {
                    Text(StorageReport.bytes(size))
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { confirming = true } label: {
                    Text(L("storage.clear.selected"))
                }
                .buttonStyle(.borderedProminent)
                .disabled(size == 0 || clearing)
                .accessibilityIdentifier("storageClear")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            #else
            Button { confirming = true } label: {
                HStack(spacing: 8) {
                    Text(L("storage.clear.selected")).font(.system(size: 17, weight: .semibold))
                    if size > 0 { Text(StorageReport.bytes(size)).font(.system(size: 17)).opacity(0.75) }
                }
                .frame(maxWidth: .infinity, minHeight: 50)
                .contentShape(Rectangle())
            }
            .blueGlassButton()
            .disabled(size == 0 || clearing)
            .accessibilityIdentifier("storageClear")
            .padding(16)
            #endif
        }
        .background(cardBackground)
    }

    private var isMac: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    @ViewBuilder private var cardBackground: some View {
        #if os(iOS)
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(Color(uiColor: .secondarySystemGroupedBackground))
        #else
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
        #endif
    }

    private func row(_ part: Core.StorageGroup) -> some View {
        let open = expanded.contains(part.key)
        let canClear = StorageReport.clearable.contains(part.key)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                leadingBadge(part)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if open { expanded.remove(part.key) } else { expanded.insert(part.key) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(StorageReport.title(part.key))
                            .font(.system(size: isMac ? 13.5 : 16))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(StorageReport.percent(Double(part.bytes) / total))
                            .font(.system(size: isMac ? 12 : 14))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Text(StorageReport.bytes(part.bytes))
                            .font(.system(size: isMac ? 13 : 15))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        #if os(macOS)
                        Image(systemName: open ? "info.circle.fill" : "info.circle")
                            .font(.system(size: 14))
                            .foregroundStyle(open ? Color.accentColor : Color.secondary)
                            .padding(.leading, 4)
                        #else
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(open ? 180 : 0))
                            .padding(.leading, 4)
                        #endif
                    }
                    .frame(minHeight: isMac ? 42 : 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("storage-" + part.key)
                .padding(.trailing, (part.key == "models" || canClear) ? 6 : 16)
                if canClear {
                    clearCheckbox(part)
                }
                if part.key == "models" {
                    Button(L("storage.manage")) { stale = true; manageModels() }
                        .font(.system(size: 13))
                        .accessibilityIdentifier("storageManageModels")
                        .padding(.trailing, 16)
                }
            }
            if open {
                Text(StorageReport.detail(part.key) + (part.files > 0 && part.key != "app" ? " · " + L("storage.files", Int(part.files)) : ""))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 56)
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder private func leadingBadge(_ part: Core.StorageGroup) -> some View {
        let color = Self.color(part.key)
        Group {
            if part.key == "app", let icon = Self.appIconView {
                icon
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(color)
                        .frame(width: 26, height: 26)
                    Image(systemName: Self.symbol(part.key))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: 56, height: isMac ? 42 : 48)
    }

    @ViewBuilder private func clearCheckbox(_ part: Core.StorageGroup) -> some View {
        let color = Self.color(part.key)
        let on = selected.contains(part.key)
        Button {
            withAnimation(.spring(duration: 0.3)) {
                if on { selected.remove(part.key) } else { selected.insert(part.key) }
            }
        } label: {
            ZStack {
                Circle().fill(on ? color : .clear)
                Circle().strokeBorder(on ? color : Color.secondary.opacity(0.5), lineWidth: 1.5)
                if on { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white) }
            }
            .frame(width: 22, height: 22)
            .frame(width: 38, height: isMac ? 42 : 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(clearing)
        .accessibilityLabel(StorageReport.title(part.key))
        .accessibilityValue(L(on ? "a11y.selected" : "a11y.notSelected"))
        .accessibilityIdentifier("storageCheck-" + part.key)
        .padding(.trailing, 8)
    }

    private static var appIconView: AnyView? {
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

    private func measure() {
        usage = nil; error = nil
        StorageReport.measure { r in
            switch r {
            case .success(let u): usage = u
            case .failure(let e): error = e.localizedDescription
            }
        }
    }

    private func clear() {
        let before = usage?.total ?? 0
        clearing = true
        StorageReport.clear(Set(chosen.map(\.key))) { skipped in
            StorageReport.measure { r in
                clearing = false
                switch r {
                case .success(let u):
                    withAnimation(.spring(duration: 0.4)) { usage = u }
                    result = ClearResult(freed: before > u.total ? before - u.total : 0, skipped: skipped)
                case .failure(let e):
                    error = e.localizedDescription
                    usage = nil
                }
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
    let parts: [Core.StorageGroup]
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
                    ForEach(Array(parts.enumerated()), id: \.element.key) { i, part in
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
