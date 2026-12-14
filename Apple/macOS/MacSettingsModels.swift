import AppKit
import SwiftUI

// MARK: - State

private struct ExternalDraft: Identifiable {
    var model: ExternalModel
    var isNew: Bool
    var id: String { model.id }
}

/// A model's prompt, in its card. Saved, it applies from now on or to everything right away.
private struct ModelPromptEditor: View {
    let model: String
    let retag: () -> Void
    @EnvironmentObject private var env: PaneEnv
    @State private var field = PromptField.system
    @State private var saved: AIEngine.Prompt?
    @State private var texts: [PromptField: String] = [:]

    private func fill(_ p: AIEngine.Prompt) {
        texts = [.system: p.system, .question: p.prompt, .existing: p.existing, .vocabulary: p.vocabulary, .context: p.context]
    }
    private var edited: AIEngine.Prompt {
        AIEngine.Prompt(system: texts[.system], prompt: texts[.question], context: texts[.context], existing: texts[.existing], vocabulary: texts[.vocabulary])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("models.promptSection")).font(.system(size: 13, weight: .semibold))
            // five names do not fit a narrow pane side by side
            ViewThatFits(in: .horizontal) {
                fieldPicker.pickerStyle(.segmented)
                fieldPicker.pickerStyle(.menu).fixedSize()
            }
            PlaceholderEditor(text: Binding(get: { texts[field] ?? "" }, set: { texts[field] = $0 }), placeholder: field.title, minHeight: 130)
                .id(field)
            Text(field.note).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Spacer()
                Button(L("mac.prompt.reset")) { fill(AIEngine.Prompt.defaults) }
                Button(L("mac.prompt.save")) { save() }.buttonStyle(.borderedProminent).accessibilityIdentifier("promptSave-" + model)
            }
        }
        .onAppear {
            let p = ModelPrompts.prompt(forModel: model)
            saved = p
            fill(p)
        }
    }

    private var fieldPicker: some View {
        Picker("", selection: $field) {
            ForEach(PromptField.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .labelsHidden()
    }

    private func save() {
        let p = edited
        guard p != saved else { return }
        saved = p
        ModelPrompts.save(p, forModel: model)
        macChoose(env.window, title: L("prompt.saved"), message: L("prompt.saved.retag"), options: [L("prompt.saved.later"), L("prompt.saved.now")]) { i in
            if i == 1 { retag() }
        }
    }
}

private enum PromptField: CaseIterable {
    case system, question, existing, vocabulary, context
    var title: String {
        switch self {
        case .system: L("prompt.system")
        case .question: L("prompt.question")
        case .existing: L("prompt.existing")
        case .vocabulary: L("prompt.libraryTags")
        case .context: L("prompt.postText")
        }
    }
    var note: String {
        switch self {
        case .system: L("mac.prompt.system.detail")
        case .question: L("mac.prompt.question.detail")
        case .existing: L("mac.prompt.existing.detail")
        case .vocabulary: L("mac.prompt.tags.detail")
        case .context: L("mac.prompt.text.detail")
        }
    }
}

@MainActor
final class ModelsModel: ObservableObject {
    /// The model cards that are open.
    @Published var expanded: Set<String> = debugOpenAll ? Set(ModelStore.shared.installed.map(\.id) + ExternalModels.all.map(\.id)) : []
    /// The debug tour's picture of an open card.
    nonisolated(unsafe) static var debugOpenAll = false
    @Published fileprivate var externalTests: [String: String] = [:]
    @Published fileprivate var draft: ExternalDraft?
    @Published var remote: [SyncService.RemoteModel] = []
    @Published var remoteError: String?
    private var remotePeers = ""
    @Published var remoteState = "idle"     // idle | loading | done
    /// Where models come from (`Core.modelSource`).
    @Published var source = Core.modelSource()
    private var wasDownloading = false

    /// A model download that ended: a failure is said (the list is re-read elsewhere).
    func tick(_ window: NSWindow?) {
        let d = Core.modelStatus()
        if wasDownloading, d?.running == false, d?.finished != true, let e = d?.error, e != L("models.cancelled") { macAlert(window, L("models.downloadFailed"), e) }
        wasDownloading = d?.running ?? false
        let peers = SyncService.shared.reachablePeers.map { $0.device + ($0.host ?? "") + String($0.port ?? 0) }.joined(separator: "|")
        if peers != remotePeers {
            remotePeers = peers
            if !peers.isEmpty, remoteState != "loading" { loadRemote() }
        }
    }

    func loadRemote() {
        guard remoteState != "loading" else { return }
        remoteError = nil
        remoteState = "loading"
        SyncService.shared.remoteModels { [weak self] result in
            switch result {
            case .success(let list): self?.remote = list; self?.remoteState = "done"
            case .failure(let error): self?.remote = []; self?.remoteError = error.localizedDescription; self?.remoteState = "error"
            }
        }
    }

    // MARK: Tagging and models

    func retagAll(_ window: NSWindow?) {
        let store = ModelStore.shared
        let ids = store.taggerIds
        guard !ids.isEmpty else { return }
        macChoose(window, title: L("models.retagAll"), message: L("models.retagAll.message"), options: ids.map { store.displayName($0) }) { i in
            let model = ids[i]
            macChoose(window, title: L("models.retag.oldTitle"), message: L("models.retag.oldMessage"),
                      options: [L("models.retag.keep"), L("models.retag.replace")]) { j in
                AutoTagger.shared.retagAll(model: model, replaceOld: j == 1)
            }
        }
    }

    func delete(_ m: Core.ModelInfo, _ window: NSWindow?) {
        macChoose(window, title: L("models.delete.title", ModelStore.shared.displayName(m.id)), message: L("models.delete.message"), options: [L("common.delete")]) { _ in
            // stop using it, release it, then delete the files (gigabytes) off the main thread
            AutoTagger.shared.stop()
            Task {
                await AIEngine.shared.unloadAll()
                await MainActor.run {
                    macRun(window, { try Core.deleteModel(m.id) }) { _ in ModelStore.shared.reload(); AutoTagger.shared.startIfEnabled() }
                }
            }
        }
    }

    // MARK: External models

    func test(_ e: ExternalModel) {
        externalTests[e.id] = L("mac.models.testing", e.title)
        Task { @MainActor [weak self] in
            let r: String
            do { let t = try await ExternalAI.test(e); r = L("mac.models.testOK") + (t.isEmpty ? L("models.external.noTags") : t.joined(separator: L("list.separator"))) }
            catch { r = L("mac.models.testFailed") + error.localizedDescription }
            self?.externalTests[e.id] = r
        }
    }

    func edit(_ e: ExternalModel) { draft = ExternalDraft(model: e, isNew: ExternalModels.find(e.id) == nil) }

    func deleteExternal(_ e: ExternalModel, _ window: NSWindow?) {
        macChoose(window, title: L("mac.models.external.delete.title", e.title), message: L("mac.models.external.delete.message"), options: [L("common.delete")]) { [weak self] _ in
            ExternalModels.remove(e.id); ModelStore.shared.adoptInstalled(); self?.objectWillChange.send()
        }
    }
}

// MARK: - Page

/// AI 模型, laid out as on the iPad: what runs, tagging, the default model, the installed and
/// external models (each a row that opens to its prompt and actions), where models come from,
/// and models on the account's other devices.
struct ModelsPageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    @StateObject private var m = ModelsModel()

    var body: some View {
        let _ = live.count
        let store = ModelStore.shared
        SettingsCanvas {
            running
            tagging(store)
            defaultModel(store)
            installed(store)
            external(store)
            available
            remote(store)
        }
        .onAppear {
            live.onTick = { [weak m] in m?.tick(env.window) }
            live.start(every: 1)
            if m.remoteState == "idle", !SyncService.shared.reachablePeers.isEmpty { m.loadRemote() }
        }
        .onDisappear { live.stop() }
        .sheet(item: $m.draft) { d in ExternalEditor(draft: d) { m.draft = nil } }
    }

    private func section<C: View>(_ title: String?, footer: String? = nil, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { SectionHeading(title) }
            Card(spacing: 12) { content() }
            if let footer { SectionFooter(footer) }
        }
    }

    // MARK: Sections

    /// What is running (tagging, a model download), with the rows that stop it.
    @ViewBuilder private var running: some View {
        let acts = ActivityCenter.shared.activities.filter { $0.kind == .tagging || $0.kind == .model }
        if !acts.isEmpty {
            section(L("models.inProgress")) {
                ForEach(acts) { a in
                    ActivityRow(activity: a)
                    RowDivider(inset: 0)
                }
                if acts.contains(where: { $0.kind == .tagging }) {
                    ButtonRow(symbol: "stop", title: L("models.stopTagging"), destructive: true) { AutoTagger.shared.stop() }
                }
                if acts.contains(where: { $0.kind == .tagging }), acts.contains(where: { $0.kind == .model }) { RowDivider(inset: 38) }
                if acts.contains(where: { $0.kind == .model }) {
                    ButtonRow(symbol: "xmark", title: L("models.cancelDownload"), destructive: true) { Core.cancelModelDownload() }
                }
            }
        }
    }

    private func tagging(_ store: ModelStore) -> some View {
        let c = AutoTagger.shared.counts
        let failures = Core.aiFailures()
        return section(L("models.tagging")) {
            ToggleRow(symbol: "wand.and.stars", title: L("models.autoTag"),
                      isOn: Binding(get: { store.autoTag }, set: { store.autoTag = $0; if $0 { AutoTagger.shared.startIfEnabled() } }))
            RowDivider(inset: 38)
            CardRow(symbol: "photo.stack", title: L("models.analysed")) { ValueText("\(c.done) / \(c.total)") }
            if let e = AutoTagger.shared.lastError {
                RowDivider(inset: 38)
                CardRow(symbol: "exclamationmark.octagon", color: .red, title: L("models.error"), detail: e) { EmptyView() }
            }
            if !failures.isEmpty {
                RowDivider(inset: 38)
                // shown, never dropped silently: which media, why, and a way to try again
                NavRow(symbol: "exclamationmark.triangle", title: L("models.failures"), value: L("common.count", failures.count), id: "n:aifail") {
                    let lines = failures.prefix(30).map { L("models.failure.line", $0.mediaId.prefix(12), $0.attempts, $0.reason) }
                    macChoose(env.window, title: L("models.failures.title"),
                              message: (lines + (failures.count > 30 ? [L("models.failures.more", failures.count - 30)] : [])).joined(separator: "\n") + L("models.failures.footer"),
                              options: [L("models.retry")]) { _ in
                        Core.aiFailuresClear(); AutoTagger.shared.startIfEnabled(); NotificationCenter.default.post(name: AutoTagger.progressChanged, object: nil)
                    }
                }
            }
            if !store.taggerIds.isEmpty {
                RowDivider(inset: 38)
                ButtonRow(symbol: "arrow.clockwise", title: L("models.retagAllEllipsis"), id: "retagAll") { m.retagAll(env.window) }
            }
        }
    }

    private func defaultModel(_ store: ModelStore) -> some View {
        section(L("models.defaultModel")) {
            CardRow(symbol: "eye", title: L("models.tagging")) {
                if store.taggerIds.isEmpty { ValueText(L("common.notInstalled")) }
                else {
                    Picker("", selection: Binding(get: { store.activeTaggerId ?? "" }, set: { if !$0.isEmpty { store.activeTaggerId = $0 } })) {
                        if store.activeTaggerId == nil { Text(L("mac.notChosen")).tag("") }
                        ForEach(store.taggerIds, id: \.self) { Text(store.displayName($0)).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    .accessibilityIdentifier("defaultTagger")
                }
            }
        }
    }

    @ViewBuilder private func installed(_ store: ModelStore) -> some View {
        section(L("models.installed", store.installed.count)) {
            if store.installed.isEmpty {
                CardRow(symbol: "tray", title: L("models.noneInstalled")) { EmptyView() }
            }
            ForEach(Array(store.installed.enumerated()), id: \.element.id) { i, mi in
                if i > 0 { RowDivider(inset: 38) }
                let card = "m:" + mi.id
                ExpanderRow(symbol: "eye", title: store.displayName(mi.id),
                            detail: (mi.id == store.activeTaggerId ? L("models.defaultPrefix") : "") + ActivityCenter.bytes(mi.bytes),
                            expanded: m.expanded.contains(card), id: card) { toggle(card) }
                if m.expanded.contains(card) {
                    ModelPromptEditor(model: mi.id) { m.retagAll(env.window) }.padding(.leading, 38)
                    if store.activeTaggerId != mi.id {
                        RowDivider(inset: 38)
                        ButtonRow(symbol: "star", title: L("models.setDefaultTagger"), id: "d:" + mi.id) { store.activeTaggerId = mi.id }
                    }
                    RowDivider(inset: 38)
                    ButtonRow(symbol: "folder", title: L("mac.showInFinder")) { NSWorkspace.shared.activateFileViewerSelecting([mi.url]) }
                    RowDivider(inset: 38)
                    ButtonRow(symbol: "trash", title: L("common.delete"), destructive: true, id: "x:" + mi.id) { m.delete(mi, env.window) }
                }
            }
        }
    }

    /// External models: used exactly like the built-in ones.
    private func external(_ store: ModelStore) -> some View {
        section(L("models.external")) {
            ForEach(ExternalModels.all, id: \.id) { e in
                let card = "x:" + e.id
                ExpanderRow(symbol: e.isLocal ? "server.rack" : "cloud", title: e.title,
                            detail: (e.id == store.activeTaggerId ? L("models.defaultPrefix") : "") + e.kindLabel,
                            expanded: m.expanded.contains(card), id: card) { toggle(card) }
                if m.expanded.contains(card) {
                    ModelPromptEditor(model: e.id) { m.retagAll(env.window) }.padding(.leading, 38)
                    if store.activeTaggerId != e.id {
                        RowDivider(inset: 38)
                        ButtonRow(symbol: "star", title: L("models.setDefaultTagger"), id: "d:" + e.id) { store.activeTaggerId = e.id }
                    }
                    RowDivider(inset: 38)
                    NavRow(symbol: "network", title: L("models.external.connection"), value: e.host, id: "c:" + e.id) { m.edit(e) }
                    RowDivider(inset: 38)
                    ButtonRow(symbol: "checkmark.circle", title: L("mac.models.test")) { m.test(e) }
                    if let r = m.externalTests[e.id] {
                        Text(r).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.leading, 38)
                    }
                    RowDivider(inset: 38)
                    ButtonRow(symbol: "trash", title: L("mac.deleteEllipsis"), destructive: true) { m.deleteExternal(e, env.window) }
                }
                RowDivider(inset: 38)
            }
            ButtonRow(symbol: "plus.circle", title: L("models.addExternalEllipsis"), id: "b:addExternal") { m.edit(.new()) }
        }
    }

    private var available: some View {
        section(L("models.available"), footer: L("models.source.footer")) {
            NavRow(symbol: "square.grid.2x2", title: L("hub.title"), detail: L("hub.entry.detail"), id: "openModelHub") {
                env.open(L("hub.title"), MacSettingsPages.modelHub())
            }
            RowDivider(inset: 38)
            CardRow(symbol: "arrow.down.circle", title: L("models.source")) {
                Picker("", selection: Binding(get: { m.source }, set: { m.source = $0; Core.setModelSource($0) })) {
                    ForEach(ModelHub.sources, id: \.0) { Text($0.1).tag($0.0) }
                }
                .labelsHidden().fixedSize()
                .accessibilityIdentifier("modelSource")
            }
        }
    }

    @ViewBuilder private func remote(_ store: ModelStore) -> some View {
        if SyncService.shared.hasAccount {
            section(L("models.peers.title"), footer: L("models.appleOnly")) {
                if m.remoteState == "loading" {
                    CardRow(symbol: "hourglass", title: L("models.peers.querying")) { ProgressView().controlSize(.small) }
                    RowDivider(inset: 38)
                } else if m.remote.isEmpty {
                    CardRow(symbol: "laptopcomputer.and.iphone", title: m.remoteError ?? (SyncService.shared.reachablePeers.isEmpty ? (SyncService.shared.discoveredAccountPeers.isEmpty ? L("models.peers.none") : L("models.peers.connecting")) : (m.remoteState == "done" ? L("models.peers.nothing") : L("mac.models.peers.tap")))) { EmptyView() }
                    RowDivider(inset: 38)
                }
                ForEach(m.remote, id: \.info.id) { r in
                    NavRow(symbol: "arrow.down.to.line.circle", title: store.displayName(r.info.id), detail: "\(r.peer.name) · \(ActivityCenter.bytes(r.info.bytes))") { pull(r) }
                    RowDivider(inset: 38)
                }
                ButtonRow(symbol: "arrow.clockwise", title: L("models.peers.query"), disabled: m.remoteState == "loading") { m.loadRemote() }
            }
        }
    }

    // MARK: Actions

    private func toggle(_ id: String) {
        withAnimation(.snappy) { if !m.expanded.insert(id).inserted { m.expanded.remove(id) } }
    }

    private func pull(_ r: SyncService.RemoteModel) {
        if Core.modelStatus()?.running == true { return macAlert(env.window, L("models.busy")) }
        macChoose(env.window, title: L("models.pull.title", r.peer.name), message: L("models.pull.message", ModelStore.shared.displayName(r.info.id), ActivityCenter.bytes(r.info.bytes)),
                  options: [L("models.pull")]) { _ in
            do { try SyncService.shared.pull(r); m.remote.removeAll { $0 == r } }
            catch { macAlert(env.window, L("models.pull.failed"), error.localizedDescription) }
        }
    }
}

/// A row that opens and closes what belongs to it (a model's prompt and actions) under it.
private struct ExpanderRow: View {
    let symbol: String
    let title: String
    var detail: String?
    let expanded: Bool
    var id: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            CardRow(symbol: symbol, title: title, detail: detail) {
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -14).padding(.vertical, -12)
        .accessibilityIdentifier("card-" + id)
    }
}

// MARK: - External model editor

/// Add or edit an external model: name, address, key, model name.
private struct ExternalEditor: View {
    let draft: ExternalDraft
    let close: () -> Void
    @State private var name: String
    @State private var url: String
    @State private var key: String
    @State private var model: String
    @State private var error: String?

    init(draft: ExternalDraft, close: @escaping () -> Void) {
        self.draft = draft
        self.close = close
        _name = State(initialValue: draft.model.name)
        _url = State(initialValue: draft.model.url)
        _key = State(initialValue: draft.model.apiKey ?? "")
        _model = State(initialValue: draft.model.model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                IconTile(symbol: "network", color: .accentColor, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text(draft.isNew ? L("models.addExternal") : L("mac.models.edit", draft.model.title)).font(.system(size: 17, weight: .semibold))
                    Text(L("mac.models.external.hint")).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(spacing: 10) {
                TextField(L("models.external.name"), text: $name).accessibilityIdentifier("extName")
                TextField(L("mac.models.external.urlPlaceholder"), text: $url).accessibilityIdentifier("extURL")
                SecureField(L("models.external.key"), text: $key).accessibilityIdentifier("extKey")
                TextField(L("models.external.model"), text: $model).accessibilityIdentifier("extModel")
            }
            .textFieldStyle(.roundedBorder)
            if let error { Banner(text: error, symbol: "exclamationmark.triangle.fill", color: .accentColor) }
            HStack {
                Spacer()
                Button(L("common.cancel"), role: .cancel) { close() }.keyboardShortcut(.cancelAction)
                Button(L("common.save")) { save() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 460)
    }

    private func save() {
        var m = draft.model
        m.name = name.trimmingCharacters(in: .whitespaces)
        m.url = url.trimmingCharacters(in: .whitespaces)
        m.model = model.trimmingCharacters(in: .whitespaces)
        let k = key.trimmingCharacters(in: .whitespaces)
        guard !m.url.isEmpty, ExternalAI.endpoint(m.url, "models") != nil else { error = L("models.external.needURL"); return }
        if !k.isEmpty, m.model.isEmpty { error = L("models.external.needModel"); return }
        m.apiKey = k.isEmpty ? nil : k
        ExternalModels.save(m)
        if ModelStore.shared.activeTaggerId == nil { ModelStore.shared.activeTaggerId = m.id }
        close()
    }
}
