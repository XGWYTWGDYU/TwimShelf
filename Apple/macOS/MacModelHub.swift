import AppKit
import SwiftUI

/// A tier's symbol, as on the iPad (in the text colour; red where it does not fit).
private func tierSymbol(_ tier: String) -> (String, Color) {
    switch tier {
    case "recommended": ("checkmark.seal", .primary)
    case "usable": ("exclamationmark.circle", .primary)
    case "tooLarge": ("xmark.octagon", .red)
    default: ("questionmark.circle", .primary)
    }
}

/// The model store, laid out as on the iPad: the search, this device and the filters, what
/// downloads, the models this app offers, a search of Hugging Face filtered down to what this
/// device can run, and what was left out. Importing, exporting and pulling stay on the models page.
struct ModelHubPageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    @StateObject private var hub = ModelHubModel()
    @State private var showHidden = ModelHubModel.debugQuery != nil

    var body: some View {
        let _ = live.count
        SettingsCanvas {
            searchField
            FormSection(footer: L("hub.device.footer")) {
                CardRow(symbol: "cpu", title: L("hub.device.title")) { ValueText(ModelHub.deviceLine(hub.device)) }
                RowDivider(inset: 38)
                ToggleRow(symbol: "checkmark.seal", title: L("hub.filter.fit"), isOn: $hub.onlyFit)
                RowDivider(inset: 38)
                ToggleRow(symbol: "tag", title: L("hub.filter.uncensored"), isOn: Binding(get: { hub.uncensored }, set: { hub.uncensored = $0; hub.search() }))
            }
            if let a = ActivityCenter.shared.activities.first(where: { $0.kind == .model }) {
                FormSection(title: L("models.inProgress")) {
                    ActivityRow(activity: a)
                    RowDivider(inset: 0)
                    ButtonRow(symbol: "xmark", title: L("models.cancelDownload"), destructive: true) { Core.cancelModelDownload() }
                }
            }
            if let e = ModelHub.lastFailure {
                FormSection {
                    CardRow(symbol: "exclamationmark.octagon", color: .red, title: L("models.downloadFailed")) { ValueText(e, lines: 3) }
                }
            }
            if hub.browsing { curated }
            results
            if !hub.hidden.isEmpty { hidden }
        }
        .onAppear {
            live.start(every: 1)
            hub.refreshDevice()
            if !hub.searched { hub.search() }
        }
        .onDisappear { live.stop() }
    }

    /// The search over the store, as the iPad's search bar.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(L("hub.search.placeholder", ModelHub.sourceName), text: $hub.query)
                .textFieldStyle(.plain)
                .onSubmit { hub.search() }
                .accessibilityIdentifier("hubSearch")
            if !hub.query.isEmpty {
                Button { hub.query = ""; hub.search() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(cardFill, in: Capsule())
    }

    private var curated: some View {
        let store = ModelStore.shared
        return FormSection(title: L("hub.curated"), footer: L("hub.curated.footer")) {
            ForEach(Array(ModelCatalog.all.enumerated()), id: \.element.repo) { i, m in
                if i > 0 { RowDivider(inset: 38) }
                let installed = store.isInstalled(repo: m.repo)
                let state = installed ? L("hub.installed") : ModelHub.isDownloading(m.repo) ? L("models.downloading")
                    : ModelHub.partial(m.repo).map { L("models.partial.resume", ActivityCenter.bytes($0), ActivityCenter.bytes(m.bytes)) }
                    ?? "\(ModelHub.tierTitle(m.tier ?? "unknown")) · \(ActivityCenter.bytes(m.bytes))"
                if installed {
                    CardRow(symbol: "checkmark.circle", title: m.displayName) { ValueText(state) }
                } else {
                    let t = tierSymbol(m.tier ?? "unknown")
                    NavRow(symbol: t.0, color: t.1, title: m.displayName, value: state, id: "c:" + m.repo) { offer(m) }
                }
            }
        }
    }

    private var results: some View {
        FormSection(title: hub.browsing ? L("hub.popular") : L("hub.results"), footer: L("hub.results.footer", ModelHub.sourceName)) {
            ForEach(Array(hub.shown.enumerated()), id: \.element.repo) { i, r in
                if i > 0 { RowDivider(inset: 38) }
                let t = tierSymbol(r.tier)
                NavRow(symbol: t.0, color: t.1, title: ModelHub.shortName(r.repo), value: ModelHub.summary(r), id: "r:" + r.repo) {
                    env.open(ModelHub.shortName(r.repo), MacSettingsPages.modelHubRepo(r.repo))
                }
            }
            let rows = hub.shown.count
            if hub.loading {
                if rows > 0 { RowDivider(inset: 38) }
                CardRow(symbol: "hourglass", title: L("hub.loading")) { ProgressView().controlSize(.small) }
            }
            if let e = hub.error {
                if rows > 0 || hub.loading { RowDivider(inset: 38) }
                CardRow(symbol: "exclamationmark.triangle", title: e) { EmptyView() }
                RowDivider(inset: 38)
                ButtonRow(symbol: "arrow.clockwise", title: L("models.retry"), id: "retry") { hub.search() }
            } else if hub.searched, !hub.loading, rows == 0 {
                CardRow(symbol: "magnifyingglass", title: L("hub.empty")) { EmptyView() }
            }
            if hub.overMemory > 0 {
                RowDivider(inset: 38)
                ButtonRow(symbol: "memorychip", title: L("hub.overMemory", hub.overMemory), id: "over") { hub.onlyFit = false }
            }
            if hub.canLoadMore {
                RowDivider(inset: 38)
                ButtonRow(symbol: "ellipsis.circle", title: L("hub.more"), id: "more") { hub.loadMore() }
            }
        }
    }

    /// Never left out silently: which ones, and why.
    private var hidden: some View {
        FormSection {
            Button { withAnimation(.snappy) { showHidden.toggle() } } label: {
                CardRow(symbol: "eye.slash", title: L("hub.hidden", hub.hidden.count)) {
                    Image(systemName: showHidden ? "chevron.up" : "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, -14).padding(.vertical, -12)
            .accessibilityIdentifier("hidden")
            if showHidden {
                ForEach(hub.hidden, id: \.repo) { h in
                    RowDivider(inset: 38)
                    CardRow(symbol: "", title: h.repo) { ValueText(h.reason, lines: 3) }
                }
            }
        }
    }

    private func offer(_ m: CatalogModel) {
        if ModelHub.isBusy { return macAlert(env.window, L("models.busy")) }
        macChoose(env.window, title: L("models.download.title", m.displayName), message: L("models.download.message", m.note, ActivityCenter.bytes(m.bytes)), options: [L("common.download")]) { _ in
            do { try ModelHub.install(curated: m) } catch { macAlert(env.window, L("models.download.failed"), error.localizedDescription) }
        }
    }
}

/// One repo of the store, as on the iPad: what it is, each version with its real size, and what
/// is not offered.
struct ModelHubRepoPageView: View {
    let repo: String
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    @State private var detail: Core.HubDetail?
    @State private var error: String?

    var body: some View {
        let _ = live.count
        SettingsCanvas {
            about
            if let a = ActivityCenter.shared.activities.first(where: { $0.kind == .model }), ModelHub.isDownloading(repo) {
                FormSection(title: L("models.inProgress")) {
                    CardRow(symbol: "arrow.down.circle", title: a.title) { ValueText(a.detail) }
                    RowDivider(inset: 38)
                    ButtonRow(symbol: "xmark", title: L("models.cancelDownload"), destructive: true) { Core.cancelModelDownload() }
                }
            }
            if let e = ModelHub.lastFailure, Core.modelStatus()?.repo == repo {
                FormSection {
                    CardRow(symbol: "exclamationmark.octagon", color: .red, title: L("models.downloadFailed")) { ValueText(e, lines: 3) }
                }
            }
            if let error {
                FormSection {
                    CardRow(symbol: "exclamationmark.triangle", title: error) { EmptyView() }
                    RowDivider(inset: 38)
                    ButtonRow(symbol: "arrow.clockwise", title: L("models.retry"), id: "retry") { load() }
                }
            } else if let d = detail {
                if let p = d.problem {
                    FormSection {
                        CardRow(symbol: "xmark.octagon", color: .red, title: L("hub.detail.cannotInstall")) { ValueText(p, lines: 3) }
                    }
                }
                if !d.variants.isEmpty { versions(d) }
                if !d.skipped.isEmpty {
                    FormSection(title: L("hub.detail.skipped")) {
                        ForEach(Array(d.skipped.enumerated()), id: \.element.name) { i, s in
                            if i > 0 { RowDivider(inset: 38) }
                            CardRow(symbol: "", title: s.name) { ValueText(s.reason, lines: 3) }
                        }
                    }
                }
            } else {
                FormSection {
                    CardRow(symbol: "hourglass", title: L("hub.loading")) { ProgressView().controlSize(.small) }
                }
            }
        }
        .onAppear {
            live.start(every: 1)
            if detail == nil { load() }
        }
        .onDisappear { live.stop() }
    }

    private func load() {
        error = nil
        let repo = repo
        Task { @MainActor in
            let r = await Task.detached(priority: .userInitiated) { Result { try Core.hubRepo(format: ModelHubModel.format, repo: repo) } }.value
            switch r {
            case .success(let d): detail = d
            case .failure(let e): error = e.localizedDescription
            }
        }
    }

    private var about: some View {
        FormSection(footer: L("hub.unverified.footer")) {
            CardRow(symbol: "shippingbox", title: L("hub.detail.repo")) { ValueText(repo).textSelection(.enabled) }
            if let d = detail {
                if let a = d.repo.architecture { RowDivider(inset: 38); CardRow(symbol: "", title: L("hub.detail.architecture")) { ValueText(a) } }
                if let p = d.repo.params { RowDivider(inset: 38); CardRow(symbol: "", title: L("hub.detail.parameters")) { ValueText(ModelHub.parameters(p)) } }
                RowDivider(inset: 38)
                CardRow(symbol: "", title: L("hub.detail.license")) { ValueText(d.repo.license ?? L("hub.unknown")) }
                RowDivider(inset: 38)
                CardRow(symbol: "", title: L("hub.detail.downloads")) { ValueText("\(d.repo.downloads)") }
                if d.repo.claimsUncensored { RowDivider(inset: 38); CardRow(symbol: "tag", title: L("hub.claim")) { EmptyView() } }
            }
            RowDivider(inset: 38)
            ButtonRow(symbol: "safari", title: L("hub.detail.openPage", ModelHub.sourceName), id: "page") {
                if let u = ModelHub.pageURL(repo) { NSWorkspace.shared.open(u) }
            }
        }
    }

    private func versions(_ d: Core.HubDetail) -> some View {
        let installed = Set(ModelStore.shared.installed.map(\.id))
        return FormSection(title: L("hub.detail.versions"), footer: L("hub.detail.versions.footer")) {
            ForEach(Array(d.variants.enumerated()), id: \.element.folder) { i, v in
                if i > 0 { RowDivider(inset: 38) }
                let title = v.suggested ? L("hub.variant.suggested", v.label) : v.label
                if installed.contains(v.folder) {
                    CardRow(symbol: "checkmark.circle", title: title) { ValueText(L("hub.installed")) }
                } else if !v.enoughSpace {
                    CardRow(symbol: "externaldrive.badge.exclamationmark", color: .red, title: title) { ValueText(L("hub.variant.noSpace", ActivityCenter.bytes(v.bytes))) }
                } else {
                    let t = tierSymbol(v.tier)
                    NavRow(symbol: t.0, color: t.1, title: title, value: "\(ModelHub.tierTitle(v.tier)) · \(ActivityCenter.bytes(v.bytes))", id: "v:" + v.folder) { offer(v, of: d) }
                }
            }
        }
    }

    private func offer(_ v: Core.HubVariant, of d: Core.HubDetail) {
        if ModelHub.isBusy { return macAlert(env.window, L("models.busy")) }
        macChoose(env.window, title: L("models.download.title", ModelHub.shortName(repo)), message: L("hub.download.message", v.label, ActivityCenter.bytes(v.bytes)), options: [L("common.download")]) { _ in
            do { try ModelHub.install(v, of: d) } catch { macAlert(env.window, L("models.download.failed"), error.localizedDescription) }
        }
    }
}
