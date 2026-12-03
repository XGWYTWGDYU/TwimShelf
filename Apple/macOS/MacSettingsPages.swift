import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The settings pages, in SwiftUI: cards, tiles and rings on a soft page (`MacSettingsKit`).
/// Each is pushed on the settings panel by `PaneEnv.open`; the panel's header is the main
/// window's toolbar.
enum MacSettingsPages {
    static func root() -> SettingsHost { SettingsHost { SettingsRootView() } }
    static func download() -> SettingsHost { SettingsHost { DownloadPageView() } }
    static func transfer() -> SettingsHost { SettingsHost { TransferPageView() } }
    static func models() -> SettingsHost { SettingsHost { ModelsPageView() } }
    static func modelHub() -> SettingsHost { SettingsHost { ModelHubPageView() } }
    static func modelHubRepo(_ repo: String) -> SettingsHost { SettingsHost { ModelHubRepoPageView(repo: repo) } }
    static func sync() -> SettingsHost { SettingsHost { SyncPageView() } }
    static func browserExtension(autoCheckUpdate: Bool = false) -> SettingsHost { SettingsHost { ExtensionPageView(autoCheckUpdate: autoCheckUpdate) } }
    static func problems() -> SettingsHost { SettingsHost { ProblemsPageView() } }
    static func about() -> SettingsHost { SettingsHost { AboutPageView() } }
    static func storage() -> SettingsHost { SettingsHost { StoragePageView() } }
    static func optimizeStorage() -> SettingsHost { SettingsHost { OptimizeStoragePageView() } }
    static func display() -> SettingsHost { SettingsHost { DisplayPageView() } }
    static func privacy() -> SettingsHost { SettingsHost { PrivacyPageView() } }
}

// MARK: - Root

/// The front page: the library's numbers, tiles for the places, then preferences and care.
struct SettingsRootView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    private let tiles = [GridItem(.adaptive(minimum: 230), spacing: 14, alignment: .top)]

    var body: some View {
        let _ = live.count
        let stats = ActivityCenter.shared.stats
        let counts = AutoTagger.shared.counts
        let svc = SyncService.shared
        let online = svc.reachablePeers.count
        let downloading = ActivityCenter.shared.activities.first { $0.kind == .download }
        SettingsCanvas {
            // syncing with another device: at the very top
            ActivityCard(kinds: [.sync])
            hero(stats, svc)
            ActivityCard(kinds: [.download, .model, .tagging, .verify, .importing])

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("mac.manage"))
                LazyVGrid(columns: tiles, spacing: 14) {
                    NavTile(title: L("common.downloadPosts"), detail: downloading.map { "\($0.title) · \($0.detail)" }, symbol: "arrow.down", color: .blue, mascot: downloading != nil ? "bag" : nil,
                            progress: downloading?.progress, id: "nav-download") { env.open(L("common.downloadPosts"), MacSettingsPages.download()) }
                    NavTile(title: L("common.importAndBackup"), detail: nil, symbol: "shippingbox.fill", color: .brown, id: "nav-transfer") { env.open(L("common.importAndBackup"), MacSettingsPages.transfer()) }
                    NavTile(title: L("common.tags"), detail: nil, symbol: "tag.fill", color: .indigo, id: "nav-tags") { env.open(L("common.tags"), MacTagsPage()) }
                    NavTile(title: L("common.aiModels"), detail: (ModelStore.shared.activeTaggerId.map { ModelStore.shared.displayName($0) } ?? L("mac.models.none")) + (counts.total > 0 ? L("mac.models.analysed", counts.done, counts.total) : ""),
                            symbol: "sparkles", color: .purple, id: "nav-models") { env.open(L("common.aiModels"), MacSettingsPages.models()) }
                    NavTile(title: L("mac.sync"), detail: svc.hasAccount ? (online > 0 ? L("mac.sync.online", online) : L("mac.sync.noneOnline")) : L("mac.sync.noAccount"), symbol: "arrow.triangle.2.circlepath", color: .green,
                            badge: (svc.status?.syncing ?? 0) > 0 ? L("mac.sync.syncing") : nil, badgeColor: .blue, id: "nav-sync") { env.open(L("mac.sync"), MacSettingsPages.sync()) }
                    NavTile(title: L("ext.title"), detail: ExtensionReceiver.summary, symbol: "puzzlepiece.extension.fill", color: .indigo, id: "nav-extension") { env.open(L("ext.title"), MacSettingsPages.browserExtension()) }
                }
            }

            preferences(stats)
            Card(spacing: 12) {
                NavRow(symbol: "display", color: .blue, title: L("settings.display"), id: "nav-display") {
                    env.open(L("settings.display"), MacSettingsPages.display())
                }
                RowDivider(inset: 42)
                NavRow(symbol: "lock.shield.fill", color: .blue, title: L("applock.section"), id: "nav-privacy") {
                    env.open(L("applock.section"), MacSettingsPages.privacy())
                }
            }
            // GitHub builds only
            if UpdateCheck.repo != nil {
                Card(spacing: 12) {
                    CardRow(symbol: "arrow.down.app.fill", color: .blue, title: L("update.check")) {
                        Button(L("update.check")) { UpdateCheck.run(manual: true) { r in MacUpdate.show(r, window: env.window, manual: true) } }
                    }
                }
            }
            // last: starting with the Mac, what the app takes on this Mac, the app itself, and clearing everything
            Card(spacing: 12) {
                LoginItemRow()
                RowDivider(inset: 42)
                NavRow(symbol: "internaldrive.fill", color: .gray, title: L("storage.title"), id: "nav-storage") {
                    env.open(L("storage.title"), MacSettingsPages.storage())
                }
                RowDivider(inset: 42)
                NavRow(symbol: "icloud.and.arrow.down", color: .blue, title: L("offload.title"),
                       detail: {
                           guard let st = Core.offloadStatus(), st.offloading else { return L("offload.status.off") }
                           return st.offloaded > 0 ? OffloadSupport.formatBytes(st.offloadedBytes) : L("offload.status.on")
                       }(), id: "nav-offload") {
                    env.open(L("offload.title"), MacSettingsPages.optimizeStorage())
                }
                RowDivider(inset: 42)
                NavRow(symbol: "info.circle.fill", color: .gray, title: L("settings.about"), id: "settingsAbout") {
                    env.open(L("settings.about"), MacSettingsPages.about())
                }
            }
            danger
        }
        .onAppear { live.start() }
        .onDisappear { live.stop() }
    }

    // MARK: Blocks

    private func hero(_ stats: LibraryStats?, _ svc: SyncService) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                Text(L("common.library")).font(.system(size: 22, weight: .bold, design: .rounded))
                Spacer(minLength: 8)
                Pill(text: svc.stateText, color: (svc.status?.syncing ?? 0) > 0 ? .blue : .secondary, symbol: "arrow.triangle.2.circlepath")
            }
            StatsStrip(stats: stats)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { CardSurface(radius: 24) }
    }

    private func preferences(_ stats: LibraryStats?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(L("mac.prefs"))
            Card(spacing: 14) {
                groupLabel(L("common.search"))
                ToggleRow(symbol: "sparkle.magnifyingglass", color: .purple, title: L("settings.fuzzy"),
                          isOn: Binding(get: { LibraryPrefs.fuzzySearch }, set: { LibraryPrefs.fuzzySearch = $0; NotificationCenter.default.post(name: .libraryChanged, object: nil) }),
                          disabled: !LibraryPrefs.semanticSearchAvailable)
                VStack(alignment: .leading, spacing: 8) {
                    FlowLayout(spacing: 6) {
                        ForEach(SearchKeyword.all, id: \.key) { kw in Pill(text: kw.info.word, color: .accentColor, symbol: kw.info.symbol) }
                    }
                }
                .padding(12)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    private var danger: some View {
        Card(tint: .red, spacing: 12) {
            CardRow(symbol: "trash.fill", color: .red, title: L("mac.wipe.title")) {
                Button(L("mac.eraseEllipsis"), role: .destructive) { MacWipeFlow.start(env.window) }.accessibilityIdentifier("wipeAll")
            }
        }
    }

    private func groupLabel(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }
}


// MARK: - Download

@MainActor
final class DownloadModel: ObservableObject {
    static let shared = DownloadModel()
    static let routes: [(title: String, detail: String, symbol: String, color: Color)] = [
        (L("common.auto"), L("mac.method.auto"), "wand.and.stars", .blue),
        (L("settings.method.fx"), L("mac.method.fx"), "globe", .teal),
        (L("settings.method.cookie"), L("mac.method.cookie"), "key.fill", .orange),
    ]
    @Published var route = UserDefaults.standard.integer(forKey: "dl.route") { didSet { UserDefaults.standard.set(route, forKey: "dl.route") } }
    @Published var folder = ""      // "" = none; single links and batches
    @Published var links = ""
    @Published var concurrency = UserDefaults.standard.object(forKey: "dl.concurrency") as? Int ?? 3 { didSet { UserDefaults.standard.set(concurrency, forKey: "dl.concurrency") } }
    @Published var interval = UserDefaults.standard.object(forKey: "dl.interval") as? Int ?? 500 { didSet { UserDefaults.standard.set(interval, forKey: "dl.interval") } }
    @Published var batch: [String] = []
    @Published var batchName: String?

    var routeValue: DownloadRoute { DownloadRoute.allCases[min(max(route, 0), DownloadRoute.allCases.count - 1)] }
    var folderValue: String? { folder.isEmpty ? nil : folder }

    /// The links typed so far: how many are recognised and how many are not.
    var parsed: (good: Int, bad: Int) {
        let urls = links.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let good = urls.filter { Core.fxAPIURL(for: $0) != nil }.count
        return (good, urls.count - good)
    }

    func download(_ window: NSWindow?) {
        let urls = links.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !urls.isEmpty else { return macAlert(window, L("settings.links.empty")) }
        let bad = urls.filter { Core.fxAPIURL(for: $0) == nil }
        guard bad.isEmpty else { return macAlert(window, L("settings.links.unrecognized"), bad.prefix(3).joined(separator: "\n")) }
        do { try Core.startDownload(DownloadRequest(urls: urls, concurrency: concurrency, intervalMs: UInt64(interval), route: routeValue, revive: true, folder: folderValue)); links = "" }
        catch { macAlert(window, L("common.couldNotStartDownload"), error.localizedDescription) }
    }

    func startBatch(_ window: NSWindow?) {
        do {
            try Core.startDownload(DownloadRequest(urls: batch, concurrency: concurrency, intervalMs: UInt64(interval), route: routeValue, folder: folderValue, markRecent: true))
            batch = []; batchName = nil
        } catch { macAlert(window, L("common.couldNotStartDownload"), error.localizedDescription) }
    }

    func chooseBatch(_ window: NSWindow?) { macOpenPanel([.json]) { [weak self] u in self?.loadBatch(u, window) } }

    func loadBatch(_ u: URL, _ window: NSWindow?) {
        do { batch = try Core.bookmarkURLs(in: u); batchName = u.lastPathComponent }
        catch { macAlert(window, L("settings.json.unreadable"), error.localizedDescription) }
    }

    func newFolder(_ window: NSWindow?) {
        macPrompt(window, title: L("common.newFolder"), placeholder: L("common.folderName")) { [weak self] n in
            let n = n.trimmingCharacters(in: .whitespaces)
            guard !n.isEmpty else { return }
            _ = try? Core.createFolder(n)
            self?.folder = n
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
    }
}

struct DownloadPageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    @StateObject private var m = DownloadModel.shared
    @State private var dropTargeted = false

    var body: some View {
        let _ = live.count
        let status = Core.downloadStatus()
        let folders = Core.folders().map(\.name)
        let parsed = m.parsed
        SettingsCanvas {
            if status?.running == true, let a = ActivityCenter.shared.activities.first(where: { $0.kind == .download }) {
                Card(tint: .accentColor, spacing: 14) {
                    ActivityRow(activity: a)
                    HStack { Spacer()
                        Button(L("mac.pause")) { do { try Core.stopDownload(pause: true) } catch { macAlert(env.window, L("settings.pauseFailed"), error.localizedDescription) } }
                        Button(L("settings.cancelDownload"), role: .destructive) { do { try Core.stopDownload(pause: false) } catch { macAlert(env.window, L("common.couldNotCancel"), error.localizedDescription) } }
                    }
                }
            }

            if let d = status, !d.running, d.total > 0 { Text(d.outcomeText + L("mac.download.progress", d.done, d.failed)).foregroundStyle(.secondary) }
            if let d = status, !d.running, d.paused > 0 {
                HStack {
                    Text(L("mac.download.paused", d.paused))
                    Button(L("settings.resume")) { do { try Core.resumeDownload() } catch { macAlert(env.window, L("settings.resumeFailed"), error.localizedDescription) } }
                    Button(L("settings.cancelJobs"), role: .destructive) { do { try Core.stopDownload(pause: false) } catch { macAlert(env.window, L("common.couldNotCancel"), error.localizedDescription) } }
                }
            }
            Text(L("settings.paused.footer")).font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("settings.method"), note: L("mac.method.footer"))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 12, alignment: .top)], spacing: 12) {
                    ForEach(Array(DownloadModel.routes.enumerated()), id: \.offset) { i, r in
                        OptionCard(title: r.title, detail: r.detail, symbol: r.symbol, color: r.color, selected: m.route == i) { m.route = i }
                    }
                }
                Card(spacing: 10) {
                    Label(L("mac.saveToFolder"), systemImage: "folder").font(.system(size: 13, weight: .medium))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ChipButton(title: L("mac.noFolder"), selected: m.folder.isEmpty) { m.folder = "" }
                            ForEach(folders, id: \.self) { f in ChipButton(title: f, symbol: "folder", selected: m.folder == f) { m.folder = f } }
                            ChipButton(title: L("common.newFolderEllipsis"), symbol: "plus", dashed: true) { m.newFolder(env.window) }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("common.downloadPosts"), note: L("mac.links.footer"))
                Card(spacing: 12) {
                    PlaceholderEditor(text: $m.links, placeholder: "", minHeight: 120)
                        .accessibilityLabel(L("mac.links.label"))
                    HStack(spacing: 8) {
                        if parsed.good > 0 { Pill(text: L("mac.links.good", parsed.good), color: .green, symbol: "checkmark") }
                        if parsed.bad > 0 { Pill(text: L("mac.links.bad", parsed.bad), color: .orange, symbol: "exclamationmark.triangle.fill") }
                        Spacer()
                        Button { m.download(env.window) } label: { Label(L("common.download"), systemImage: "arrow.down.circle.fill") }
                            .buttonStyle(.borderedProminent).controlSize(.large).disabled(parsed.good == 0)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("settings.batch"))
                Card(spacing: 16) {
                    dropZone
                    VStack(spacing: 12) {
                        sliderRow(L("mac.batch.concurrency"), L("mac.batch.concurrency.detail"), value: Double(m.concurrency), display: "\(m.concurrency)") {
                            Slider(value: Binding(get: { Double(m.concurrency) }, set: { m.concurrency = Int($0.rounded()) }), in: 1...16, step: 1)
                        }
                        sliderRow(L("settings.batch.interval"), L("mac.batch.interval.detail"), value: Double(m.interval), display: String(format: L("settings.batch.seconds"), Double(m.interval) / 1000)) {
                            Slider(value: Binding(get: { Double(m.interval) }, set: { m.interval = Int($0.rounded()) }), in: 0...10000, step: 250)
                        }
                    }
                    HStack { Spacer(); Button { m.startBatch(env.window) } label: { Label(L("settings.batch.start"), systemImage: "square.and.arrow.down.on.square.fill") }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(m.batch.isEmpty) }
                }
            }

            MacCookiesSection()

            FailedDownloadsSection(failures: Core.downloadFailures())
        }
        .onAppear { live.start(every: 1) }
        .onDisappear { live.stop() }
    }

    // MARK: Pieces

    /// The place to drop (or choose) a bookmarks JSON.
    private var dropZone: some View {
        Button { m.chooseBatch(env.window) } label: {
            HStack(spacing: 14) {
                IconTile(symbol: m.batchName == nil ? "tray.and.arrow.down.fill" : "doc.text.fill", color: m.batchName == nil ? .indigo : .green, size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.batchName ?? L("mac.batch.drop")).font(.system(size: 14, weight: .semibold))
                    Text(m.batchName == nil ? L("mac.batch.drop.detail") : L("mac.batch.loaded", m.batch.count)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if m.batchName != nil { Pill(text: L("mac.batch.count", m.batch.count), color: .green, symbol: "checkmark") }
            }
            .padding(14)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(dropTargeted ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(dropTargeted ? Color.accentColor : Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard let p = providers.first else { return false }
            let window = env.window
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async { m.loadBatch(url, window) }
            }
            return true
        }
    }

    private func sliderRow<S: View>(_ title: String, _ note: String, value: Double, display: String, @ViewBuilder slider: () -> S) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13.5, weight: .medium))
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 130, alignment: .leading)
            slider()
            Text(display).font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit().frame(width: 70, alignment: .trailing)
        }
    }
}

/// Multi-account X Cookie management, modeled after the expandable AI model / prompt cards:
/// all accounts are equal (no default/primary) and synced across devices via the Rust core.
private struct MacCookiesSection: View {
    @EnvironmentObject private var env: PaneEnv
    @State private var accounts: [Core.CookieAccount] = Core.cookiesList()
    @State private var expanded: Set<String> = []
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(
                L("mac.cookie"),
                note: L("cookie.multi.footer"),
                trailing: AnyView(Pill(
                    text: accounts.isEmpty ? L("mac.notSet") : L("cookie.count", "\(accounts.count)"),
                    color: accounts.isEmpty ? .secondary : .green,
                    symbol: accounts.isEmpty ? "lock.open" : "lock.fill"
                ))
            )
            VStack(spacing: 12) {
                if accounts.isEmpty && !adding {
                    Card { Text(L("cookie.noneAdded")).foregroundStyle(.secondary) }
                }
                ForEach(accounts) { acc in
                    Card(spacing: 12) {
                        HStack(alignment: .center, spacing: 12) {
                            IconTile(symbol: "key.fill", color: .orange, size: 36)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(acc.displayName).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                HStack(spacing: 5) {
                                    if let sn = acc.screenName, !sn.isEmpty {
                                        Pill(text: "@\(sn)", color: .blue)
                                    }
                                    Pill(text: acc.authToken.count > 4 ? "••••\(acc.authToken.suffix(4))" : "••••", color: .secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            Button {
                                withAnimation(.snappy) { if !expanded.insert(acc.id).inserted { expanded.remove(acc.id) } }
                            } label: {
                                Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold))
                                    .rotationEffect(.degrees(expanded.contains(acc.id) ? 180 : 0))
                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel(L("models.expand"))
                        }
                        if expanded.contains(acc.id) {
                            Divider()
                            MacCookieEditor(account: acc, onSaved: { saved in
                                reload()
                                expanded.insert(saved.id)
                            }, onDelete: {
                                confirmDelete(acc)
                            }, onCancel: nil)
                        }
                    }
                }
                if adding {
                    Card(spacing: 12) {
                        Text(L("cookie.add")).font(.system(size: 14, weight: .semibold))
                        MacCookieEditor(account: nil, onSaved: { saved in
                            adding = false
                            reload()
                            expanded.insert(saved.id)
                        }, onDelete: nil, onCancel: { adding = false })
                    }
                } else {
                    Button { withAnimation(.snappy) { adding = true } } label: {
                        Card(spacing: 0) {
                            HStack(spacing: 12) {
                                IconTile(symbol: "plus.circle.fill", color: .blue, size: 32)
                                Text(L("cookie.add")).font(.system(size: 13.5, weight: .semibold))
                                Spacer()
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: SyncService.changed)) { _ in reload() }
    }

    private func reload() { accounts = Core.cookiesList() }

    private func confirmDelete(_ acc: Core.CookieAccount) {
        macChoose(env.window, title: L("cookie.delete.title", acc.displayName), message: L("cookie.delete.message"), options: [L("common.delete")]) { _ in
            do {
                _ = try Core.deleteCookie(acc.id)
                expanded.remove(acc.id)
                reload()
            } catch {
                macAlert(env.window, L("mac.deleteFailed"), error.localizedDescription)
            }
        }
    }
}

private struct MacCookieEditor: View {
    let account: Core.CookieAccount?
    let onSaved: (Core.CookieAccount) -> Void
    let onDelete: (() -> Void)?
    let onCancel: (() -> Void)?
    @EnvironmentObject private var env: PaneEnv
    @State private var label: String
    @State private var authToken: String
    @State private var ct0: String
    @State private var screenName: String?

    init(account: Core.CookieAccount?, onSaved: @escaping (Core.CookieAccount) -> Void, onDelete: (() -> Void)?, onCancel: (() -> Void)?) {
        self.account = account
        self.onSaved = onSaved
        self.onDelete = onDelete
        self.onCancel = onCancel
        _label = State(initialValue: account?.label ?? "")
        _authToken = State(initialValue: account?.authToken ?? "")
        _ct0 = State(initialValue: account?.ct0 ?? "")
        _screenName = State(initialValue: account?.screenName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text(L("cookie.label")).font(.system(size: 13, weight: .medium)).frame(width: 110, alignment: .leading)
                TextField("", text: $label).labelsHidden().accessibilityLabel(L("cookie.label")).textFieldStyle(.roundedBorder)
            }
            HStack(spacing: 12) {
                Text("auth_token").font(.system(size: 13, weight: .medium, design: .monospaced)).frame(width: 110, alignment: .leading)
                TextField("", text: $authToken).labelsHidden().accessibilityLabel("auth_token").textFieldStyle(.roundedBorder)
            }
            HStack(spacing: 12) {
                Text("ct0").font(.system(size: 13, weight: .medium, design: .monospaced)).frame(width: 110, alignment: .leading)
                TextField("", text: $ct0).labelsHidden().accessibilityLabel("ct0").textFieldStyle(.roundedBorder)
            }
            HStack(spacing: 8) {
                if let onDelete {
                    Button(L("common.delete"), role: .destructive, action: onDelete)
                }
                if let onCancel {
                    Button(L("common.cancel"), action: onCancel)
                }
                Spacer()
                Button(L("settings.cookie.check")) {
                    let a = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    let c = ct0.trimmingCharacters(in: .whitespacesAndNewlines)
                    let w = env.window
                    macRun(w, { Core.checkCookies(authToken: a, ct0: c) }) { r in
                        if r.ok, let sn = r.screenName, !sn.isEmpty {
                            screenName = sn
                            if let existing = account, let updated = try? Core.saveCookie(id: existing.id, label: label, authToken: a, ct0: c, screenName: sn) {
                                onSaved(updated)
                            }
                        }
                        macAlert(w, r.title, r.detail)
                    }
                }
                Button(L("common.save")) { save() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func save() {
        let a = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = ct0.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !c.isEmpty else {
            macAlert(env.window, L("cookie.fillBoth"))
            return
        }
        do {
            let saved = try Core.saveCookie(id: account?.id, label: label, authToken: a, ct0: c, screenName: screenName)
            onSaved(saved)
        } catch {
            macAlert(env.window, L("settings.cookie.notSaved"), error.localizedDescription)
        }
    }
}

// MARK: - Import and backup

struct TransferPageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()

    var body: some View {
        let _ = live.count
        let reports = Array(Core.importReports().prefix(8))
        let df: DateFormatter = { let f = DateFormatter(); f.dateFormat = L("date.monthDayTime"); return f }()
        SettingsCanvas {
            ActivityCard(kinds: [.importing])

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("common.import"), note: L("mac.import.footer"))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 14, alignment: .top)], spacing: 14) {
                    NavTile(title: L("mac.import.legacy"), detail: L("mac.import.legacy.detail"), symbol: "archivebox.fill", color: .brown) {
                        importFile([.zip]) { try Core.importLegacyZip($0, folder: $1) }
                    }
                    NavTile(title: L("mac.import.loose"), detail: L("mac.import.loose.detail"), symbol: "square.dashed", color: .indigo) {
                        importFile([.zip]) { try Core.importLooseZip($0, folder: $1) }
                    }
                    NavTile(title: L("mac.import.pack"), detail: L("mac.import.pack.detail"), symbol: "shippingbox.fill", color: .blue) {
                        importFile([.tlpack, .zip]) { try Core.importPack($0, folder: $1) }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("common.backup"))
                Card(tint: .purple, spacing: 14) {
                    HStack(alignment: .top, spacing: 14) {
                        IconTile(symbol: "externaldrive.fill.badge.timemachine", color: .purple, size: 44)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("mac.backup.title")).font(.system(size: 15, weight: .semibold))
                            Text(L("mac.backup.detail"))
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button { backup() } label: { Label(L("mac.backup.button"), systemImage: "arrow.down.doc.fill") }.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
            }

            if !reports.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(L("common.importRecords"), note: L("mac.importHistory.footer"),
                                   trailing: AnyView(Button(L("mac.deleteAll")) { let all = Core.importReports(); deleteReports(all.map(\.file), what: L("mac.importHistory.all", all.count)) }.buttonStyle(.borderless).foregroundStyle(.red)))
                    Card(spacing: 12) {
                        ForEach(Array(reports.enumerated()), id: \.element.file) { i, r in
                            if i > 0 { RowDivider() }
                            HStack(spacing: 12) {
                                IconTile(symbol: r.issues == 0 ? "checkmark" : "exclamationmark", color: r.issues == 0 ? .green : .orange, size: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(URL(fileURLWithPath: r.source).lastPathComponent).font(.system(size: 13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                                    Text(df.string(from: r.date)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Pill(text: r.issues == 0 ? L("mac.importHistory.ok") : L("mac.importHistory.issues", r.issues), color: r.issues == 0 ? .green : .orange)
                                Button(L("mac.viewEllipsis")) { MacImportReportWindowController.show(reportFile: r.file) }
                                Button(L("common.delete")) { deleteReports([r.file], what: L("mac.importHistory.this")) }
                            }
                        }
                    }
                }
            }
        }
        .onAppear { live.start() }
        .onDisappear { live.stop() }
    }

    private func importFile(_ types: [UTType], _ work: @escaping (URL, String?) throws -> ImportReport) {
        let window = env.window
        macOpenPanel(types) { url in
            DispatchQueue.main.async {
                macChooseFolder(window, title: L("common.importToFolder"), suggested: url.deletingPathExtension().lastPathComponent) { folder in
                    macRun(window, { try work(url, folder) }) { r in
                        NotificationCenter.default.post(name: .libraryChanged, object: nil)
                        macShowImportResult(window, r)
                        live.poke()
                    }
                }
            }
        }
    }

    /// Deletes import records; a share's leftover problem files go with them (they are the app's
    /// own copies). Files you imported from elsewhere on this Mac are never touched.
    private func deleteReports(_ files: [String], what: String) {
        guard !files.isEmpty else { return }
        let window = env.window
        macChoose(window, title: L("mac.importHistory.deleteTitle", what), message: L("mac.importHistory.deleteMessage"), options: [L("common.delete")]) { _ in
            do {
                let r = try Core.deleteImportReports(files, owned: ShareInbox.ownedRoots)
                live.poke()
                macAlert(window, L("mac.importHistory.deleted", r.reports), r.sources > 0 ? L("mac.importHistory.freed", r.sources, ActivityCenter.bytes(r.bytes)) : nil)
            } catch { macAlert(window, L("mac.deleteFailed"), error.localizedDescription) }
        }
    }

    private func backup() {
        let window = env.window
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"
        macSavePanel(L("mac.backup.fileName", f.string(from: Date()))) { url in
            macRunProgress(window, title: L("settings.backup.running"), progress: {
                guard let p = Core.exportStatus(), p.total > 0 else { return nil }
                return L("settings.backup.progress", p.done, p.total, ActivityCenter.bytes(p.bytes))
            }, cancel: { Core.cancelExport() }, { try Core.exportBackup(to: url) }) { r in
                var t = L("mac.backup.result", r.posts, r.media, r.trashed ?? 0, ActivityCenter.bytes(r.bytes))
                let skipped = r.skipped ?? []
                if !skipped.isEmpty {
                    t += L("settings.backup.skipped", skipped.count)
                    for s in skipped.prefix(15) { t += L("export.skip.line", s.postId.hasPrefix("loose:") ? L("card.loose") : L("common.post", s.postId), s.mediaId.prefix(10), s.reason) }
                    if skipped.count > 15 { t += L("export.skip.more", skipped.count - 15) }
                }
                macAlert(window, skipped.isEmpty ? L("settings.backup.done") : L("settings.backup.doneIncomplete"), t)
            }
        }
    }
}

// MARK: - Problems and rename rules

struct ProblemsPageView: View {
    @StateObject private var live = LiveTick()
    var body: some View {
        let _ = live.count
        let list = AppLog.recentProblems()
        let df: DateFormatter = { let f = DateFormatter(); f.dateFormat = L("date.monthDayTimeSeconds"); return f }()
        SettingsCanvas {
            if list.isEmpty {
                emptyState(symbol: "checkmark.seal.fill", color: .green, title: L("mac.problems.none"), detail: L("mac.problems.footer"))
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(L("mac.problems.recent", list.count), note: Diagnostics.contents)
                    Card(padding: 4, spacing: 0) {
                        ForEach(Array(list.prefix(200).enumerated()), id: \.offset) { i, e in
                            if i > 0 { RowDivider() }
                            HStack(alignment: .top, spacing: 12) {
                                Capsule().fill(e.level == .error ? Color.red : Color.orange).frame(width: 4)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Pill(text: e.cat, color: e.level == .error ? .red : .orange)
                                        Text(df.string(from: e.date)).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(e.msg).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 14).padding(.vertical, 10)
                        }
                    }
                }
            }
        }
        .onAppear { live.start() }
        .onDisappear { live.stop() }
    }
}

/// 显示: card density and mascot settings.
struct DisplayPageView: View {
    @StateObject private var live = LiveTick()

    var body: some View {
        let _ = live.count
        SettingsCanvas {
            Card(spacing: 14) {
                CardRow(symbol: "rectangle.split.3x1", color: .teal, title: L("cards.section")) {
                    Picker("", selection: Binding(get: { LibraryPrefs.cardDensityLandscape }, set: { LibraryPrefs.cardDensityLandscape = $0 })) {
                        ForEach(0..<3, id: \.self) { Text(LibraryPrefs.densityNames[$0]).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
            }
            Card(spacing: 14) {
                ToggleRow(symbol: "pawprint.fill", color: .orange, mascot: "settings", alwaysMascot: true, title: L("mascot.toggle"),
                          isOn: Binding(get: { Mascot.isOn }, set: { Mascot.isOn = $0 }))
                RowDivider(inset: 42)
                CardRow(symbol: "doc.text", color: .gray, title: L("mascot.licenses")) {
                    Button(L("common.view")) {
                        let a = NSAlert()
                        a.messageText = L("mascot.licenses")
                        a.informativeText = "\(L("mascot.footer"))\n\n\(Mascot.license)"
                        a.runModal()
                    }
                }
            }
        }
        .onAppear { live.start() }
        .onDisappear { live.stop() }
    }
}

/// 隐私: biometric lock settings.
struct PrivacyPageView: View {
    var body: some View {
        SettingsCanvas {
            Card(spacing: 14) { AppLockRow() }
        }
    }
}

/// 应用锁: both ways ask first, whoever turns it off has to be able to pass it.
private struct AppLockRow: View {
    @State private var on = AppLock.enabled
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ToggleRow(symbol: "lock.fill", color: .blue, title: L("applock.toggle", AppLock.methodName),
                      isOn: Binding(get: { on }, set: { ask($0) }), disabled: !AppLock.available && !on)
                .accessibilityIdentifier("appLockToggle")
            if let problem { Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func ask(_ wanted: Bool) {
        problem = nil
        AppLock.authenticate { outcome in
            switch outcome {
            case .passed: AppLock.enabled = wanted
            case .unavailable: AppLock.enabled = false
            case .stayed(let reason): problem = reason
            }
            on = AppLock.enabled
        }
    }
}

/// 存储空间: the shared page, in the settings' canvas.
struct StoragePageView: View {
    @EnvironmentObject private var env: PaneEnv
    var body: some View {
        SettingsCanvas { StorageUsageView(showsTitle: false) { env.open(L("common.aiModels"), MacSettingsPages.models()) } }
    }
}

/// Optimize Storage settings page for macOS.
struct OptimizeStoragePageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    @State private var runningPolicy = false
    @State private var lastRunNote: String?

    var body: some View {
        let _ = live.count
        let status = Core.offloadStatus()
        let isOn = status?.offloading == true
        SettingsCanvas {
            Card(spacing: 12) {
                CardRow(symbol: "icloud.and.arrow.down", color: .blue, title: L("offload.toggle")) {
                    Toggle("", isOn: Binding(get: { isOn }, set: { switchRole($0) }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                if let status, isOn || status.offloaded > 0 {
                    RowDivider(inset: 42)
                    CardRow(symbol: "internaldrive", color: .teal, title: status.offloaded > 0
                        ? L("offload.summary.saved", status.offloaded, OffloadSupport.formatBytes(status.offloadedBytes))
                        : L("offload.summary.none")) {
                        EmptyView()
                    }
                }
            }
            Text(L("offload.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            if let status, isOn {
                let isTarget: Bool = {
                    if case .target = status.policy { return true }
                    return false
                }()
                let currentBytes: UInt64 = {
                    switch status.policy {
                    case .lowDisk(let n): return n
                    case .target(let n): return n
                    }
                }()
                let presets = isTarget ? OffloadSupport.targetPresets : OffloadSupport.lowDiskPresets

                SectionHeading(L("offload.section.policy"))
                Card(spacing: 12) {
                    CardRow(symbol: "slider.horizontal.3", color: .indigo, title: L("offload.policy.mode")) {
                        Picker("", selection: Binding(
                            get: { isTarget ? 1 : 0 },
                            set: { v in applyPolicy(v == 1 ? .target(bytes: OffloadSupport.targetPresets[2]) : .lowDisk(minFree: OffloadSupport.lowDiskPresets[1])) }
                        )) {
                            Text(L("offload.policy.lowDisk")).tag(0)
                            Text(L("offload.policy.target")).tag(1)
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                    RowDivider(inset: 42)
                    CardRow(symbol: "externaldrive", color: .orange, title: isTarget ? L("offload.policy.maxBytes") : L("offload.policy.minFree")) {
                        Picker("", selection: Binding(
                            get: { currentBytes },
                            set: { bytes in applyPolicy(isTarget ? .target(bytes: bytes) : .lowDisk(minFree: bytes)) }
                        )) {
                            ForEach(presets, id: \.self) { bytes in
                                Text(OffloadSupport.formatBytes(bytes)).tag(bytes)
                            }
                        }
                        .labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                    RowDivider(inset: 42)
                    CardRow(symbol: "play.circle", color: .green, title: runningPolicy ? L("offload.policy.running") : L("offload.policy.runNow")) {
                        Button(L("offload.policy.runNow")) { runPolicyNow() }
                            .disabled(runningPolicy)
                    }
                    if let note = lastRunNote {
                        RowDivider(inset: 42)
                        Text(note).font(.caption).foregroundStyle(.secondary).padding(.leading, 42)
                    }
                }
            }

            SectionHeading(L("offload.section.devices"))
            Card(spacing: 12) {
                CardRow(symbol: "laptopcomputer", color: isOn ? .blue : .green, title: SyncService.shared.status?.deviceName ?? L("offload.thisDevice")) {
                    Text(isOn ? L("offload.role.offloading") : L("offload.role.full"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                let peers = SyncService.shared.status?.peers ?? []
                ForEach(peers, id: \.device) { p in
                    RowDivider(inset: 42)
                    let kind = SyncService.shared.kinds[p.device]
                    let sym = p.server == true ? "server.rack" : SyncService.Peer.symbol(for: kind)
                    let keeps = p.keepsOriginals == true || p.server == true
                    CardRow(symbol: sym, color: keeps ? .green : .gray, title: p.name) {
                        Text(OffloadSupport.roleText(keepsOriginals: p.keepsOriginals, server: p.server))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Text(L("offload.devices.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
        }
        .onAppear { live.start() }
        .onDisappear { live.stop() }
    }

    private func switchRole(_ on: Bool) {
        do {
            let res = try Core.offloadSwitch(on)
            if let refusal = OffloadSupport.refusalMessage(for: res) {
                macAlert(env.window, refusal.title, refusal.message)
                return
            }
            if res.didSwitch {
                SyncService.shared.reannounceRole()
                NotificationCenter.default.post(name: OffloadSupport.changed, object: nil)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                if on { runPolicyNow() }
            }
        } catch {
            macAlert(env.window, L("common.notDone"), error.localizedDescription)
        }
    }

    private func applyPolicy(_ policy: Core.OffloadPolicy) {
        do {
            try Core.offloadSetPolicy(policy)
            NotificationCenter.default.post(name: OffloadSupport.changed, object: nil)
            runPolicyNow()
        } catch {
            macAlert(env.window, L("common.notDone"), error.localizedDescription)
        }
    }

    private func runPolicyNow() {
        guard !runningPolicy else { return }
        runningPolicy = true
        lastRunNote = nil
        OffloadSupport.ensureVideoPosters(thenRunPolicy: false) { _ in
            DispatchQueue.global(qos: .utility).async {
                let result = Result { try Core.offloadRun() }
                DispatchQueue.main.async {
                    runningPolicy = false
                    switch result {
                    case .success(let r):
                        lastRunNote = r.removed > 0
                            ? L("offload.policy.done", r.removed, OffloadSupport.formatBytes(r.freedBytes))
                            : L("offload.policy.doneNone")
                    case .failure(let e):
                        lastRunNote = e.localizedDescription
                    }
                    NotificationCenter.default.post(name: OffloadSupport.changed, object: nil)
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                }
            }
        }
    }
}

/// A page with nothing to show: a big symbol and a sentence.
func emptyState(symbol: String, color: Color, title: String, detail: String) -> some View {
    VStack(spacing: 10) {
        Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(color.gradient)
        Text(title).font(.system(size: 17, weight: .semibold))
        Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 70)
}

struct QuickDownloadView: View {
    @ObservedObject var model = DownloadModel.shared
    var openSettings: () -> Void
    var download: () -> Void

    var body: some View {
        QuickDownloadCard(links: $model.links, width: 380, openSettings: openSettings, download: download)
    }
}

/// 关于: the app's icon, name and version. Ten clicks on the icon bring out what is only for looking
/// into a problem (checking the media, the problem log, exporting the diagnostics) until ten more
/// put it away.
struct AboutPageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    @State private var clicks = 0
    @State private var extras = LibraryPrefs.aboutExtras

    private var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return L("about.version", info["CFBundleShortVersionString"] as? String ?? "") + " · " + L("about.build", info["CFBundleVersion"] as? String ?? "")
    }

    var body: some View {
        let _ = live.count
        SettingsCanvas {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 128, height: 128)
                    .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        clicks += 1
                        guard clicks == 10 else { return }
                        clicks = 0
                        extras.toggle()
                        LibraryPrefs.aboutExtras = extras
                    }
                    .accessibilityIdentifier("aboutIcon")
                    .padding(.bottom, 12)
                Text(L10n.appName).font(.system(size: 26, weight: .bold))
                Text(L("about.tagline")).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Text(version).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .accessibilityIdentifier("aboutVersion")
                    .padding(.top, 8)
                Button(L("menu.welcome")) {
                    MacWelcomeController.shared.show(relativeTo: env.window)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .padding(.top, 10)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            VStack(alignment: .leading, spacing: 10) {
                Card {
                    CardRow(symbol: "globe", color: .gray, title: "GitHub") {
                        Button(UpdateCheck.projectURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) {
                            NSWorkspace.shared.open(UpdateCheck.projectURL)
                        }
                        .buttonStyle(.link)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("about.acknowledgments"))
                Card {
                    CardRow(symbol: "sparkles", color: .purple, title: "Claude · ChatGPT · Gemini", detail: L("about.acknowledgments.ai")) { EmptyView() }
                }
            }
            if extras {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(L("settings.section.maintenance"), note: L("settings.maintenance.footer"))
                    Card(spacing: 14) {
                        CardRow(symbol: "checkmark.shield.fill", color: .green, mascot: Core.integritySummary().map { $0.last != nil && $0.bad == 0 && $0.unchecked == 0 } == true ? "shield" : nil, title: L("mac.integrity")) {
                            HStack(spacing: 10) {
                                Pill(text: Core.integritySummary()?.text ?? L("settings.checkUnreadable"), color: (ActivityCenter.shared.stats?.bad ?? 0) > 0 ? .red : .secondary)
                                if Core.verifyStatus()?.running == true {
                                    Button(L("settings.stopCheck")) { Core.cancelVerify() }
                                } else {
                                    Button(L("settings.check")) {
                                        do { try Core.startVerify() } catch { macAlert(env.window, L("settings.checkFailed"), error.localizedDescription) }
                                    }
                                }
                            }
                        }
                        RowDivider(inset: 42)
                        CardRow(symbol: "exclamationmark.triangle.fill", color: .orange, title: L("common.problemLog")) {
                            Button(L("common.view")) { env.open(L("common.problemLog"), MacSettingsPages.problems()) }
                        }
                        RowDivider(inset: 42)
                        CardRow(symbol: "stethoscope", color: .teal, title: L("mac.diagnostics")) {
                            Button(L("mac.exportEllipsis")) { macExportDiagnostics(env.window) }
                        }
                    }
                }
            }
        }
        .onAppear { live.start() }
    }
}

/// The links that failed (kept in the library until retried or deleted): why, what can be done
/// (for a private post: the cookie of an account that can see it, in 账号 Cookie above), the link
/// and the core's message, each retried or deleted on its own or all at once.
struct FailedDownloadsSection: View {
    @EnvironmentObject private var env: PaneEnv
    let failures: [FailedLink]
    @State private var expanded = false
    private static let dates: DateFormatter = { let f = DateFormatter(); f.dateFormat = L("date.monthDayTimeSeconds"); return f }()
    /// Shown before "show all".
    private let first = 8

    var body: some View {
        if !failures.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("download.failed.summary", failures.count), note: L("download.failed.footer"), trailing: AnyView(HStack(spacing: 8) {
                    Button { retry(nil) } label: { Label(L("download.failed.retryAll"), systemImage: "arrow.clockwise") }
                    Button(role: .destructive) { confirmRemoveAll() } label: { Label(L("download.failed.removeAll"), systemImage: "trash") }
                }.controlSize(.small)))
                Card(tint: .orange, spacing: 0) {
                    let shown = expanded ? failures : Array(failures.prefix(first))
                    ForEach(Array(shown.enumerated()), id: \.element.url) { i, f in
                        if i > 0 { Divider().padding(.vertical, 12) }
                        row(f)
                    }
                    if failures.count > first {
                        Divider().padding(.vertical, 12)
                        Button(expanded ? L("download.failed.showLess") : L("download.failed.showAll", failures.count)) { withAnimation { expanded.toggle() } }
                            .buttonStyle(.link)
                    }
                }
            }
        }
    }

    private func row(_ f: FailedLink) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: f.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(f.needsCookie ? Color.purple : Color.orange)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 4) {
                Text(f.title).font(.system(size: 13, weight: .semibold))
                Text(f.hint).font(.callout).fixedSize(horizontal: false, vertical: true)
                Text(f.url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Text(L("download.failed.details", f.message) + " · " + Self.dates.string(from: f.date))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Button(L("download.failed.retry")) { retry([f.url]) }
                Menu {
                    if let url = URL(string: f.url), url.scheme?.hasPrefix("http") == true {
                        Button(L("download.failed.openPost")) { NSWorkspace.shared.open(url) }
                    }
                    Button(L("download.failed.copyLink")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(f.url, forType: .string)
                    }
                    Divider()
                    Button(L("download.failed.remove"), role: .destructive) { remove([f.url]) }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(L("grid.more"))
            }
            .controlSize(.small)
        }
    }

    private func retry(_ urls: [String]?) {
        do { try Core.retryDownloads(urls) } catch { macAlert(env.window, L("common.couldNotStartDownload"), error.localizedDescription) }
    }

    private func remove(_ urls: [String]?) {
        do { try Core.forgetDownloads(urls) } catch { macAlert(env.window, L("models.error"), error.localizedDescription) }
    }

    private func confirmRemoveAll() {
        let a = NSAlert()
        a.messageText = L("download.failed.removeAll")
        a.informativeText = L("download.failed.removeAll.confirm", failures.count)
        a.addButton(withTitle: L("download.failed.removeAll")).hasDestructiveAction = true
        a.addButton(withTitle: L("common.cancel"))
        let done: (NSApplication.ModalResponse) -> Void = { r in if r == .alertFirstButtonReturn { remove(nil) } }
        if let w = env.window { a.beginSheetModal(for: w, completionHandler: done) } else { done(a.runModal()) }
    }
}
