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
    static func importReport(file: String, date: Date? = nil) -> SettingsHost { SettingsHost { ImportReportPageView(file: file, date: date) } }
    static func importDuplicates(file: String) -> SettingsHost { SettingsHost { ImportDuplicatesPageView(file: file) } }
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
                // rows, as in System Settings and on iOS: what the library holds, then what works on it
                Card(spacing: 12) {
                    NavRow(symbol: "arrow.down.circle", color: .blue, mascot: downloading != nil ? "bag" : nil, title: L("common.downloadPosts"),
                           detail: downloading.map { "\($0.title) · \($0.detail)" }, progress: downloading?.progress, id: "nav-download") { env.open(L("common.downloadPosts"), MacSettingsPages.download()) }
                    RowDivider(inset: 38)
                    NavRow(symbol: "shippingbox", color: .brown, title: L("common.importAndBackup"), id: "nav-transfer") { env.open(L("common.importAndBackup"), MacSettingsPages.transfer()) }
                    RowDivider(inset: 38)
                    NavRow(symbol: "tag", color: .indigo, title: L("common.tags"), id: "nav-tags") { env.open(L("common.tags"), MacTagsPage()) }
                }
                Card(spacing: 12) {
                    NavRow(symbol: "sparkles", color: .purple, title: L("common.aiModels"),
                           detail: (ModelStore.shared.activeTaggerId.map { ModelStore.shared.displayName($0) } ?? L("mac.models.none")) + (counts.total > 0 ? L("mac.models.analysed", counts.done, counts.total) : ""),
                           id: "nav-models") { env.open(L("common.aiModels"), MacSettingsPages.models()) }
                    RowDivider(inset: 38)
                    NavRow(symbol: "arrow.triangle.2.circlepath", color: .green, title: L("mac.sync"),
                           detail: svc.hasAccount ? (online > 0 ? L("mac.sync.online", online) : L("mac.sync.noneOnline")) : L("mac.sync.noAccount"),
                           badge: (svc.status?.syncing ?? 0) > 0 ? L("mac.sync.syncing") : nil, badgeColor: .blue, id: "nav-sync") { env.open(L("mac.sync"), MacSettingsPages.sync()) }
                    RowDivider(inset: 38)
                    NavRow(symbol: "puzzlepiece.extension", color: .indigo, title: L("ext.title"), detail: ExtensionReceiver.summary, id: "nav-extension") { env.open(L("ext.title"), MacSettingsPages.browserExtension()) }
                }
            }

            preferences(stats)
            Card(spacing: 12) {
                NavRow(symbol: "eye.fill", color: .blue, title: L("settings.display"), id: "nav-display") {
                    env.open(L("settings.display"), MacSettingsPages.display())
                }
                RowDivider(inset: 38)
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
                RowDivider(inset: 38)
                NavRow(symbol: "internaldrive.fill", color: .gray, title: L("storage.title"), id: "nav-storage") {
                    env.open(L("storage.title"), MacSettingsPages.storage())
                }
                RowDivider(inset: 38)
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
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { CardSurface() }
    }

    private func preferences(_ stats: LibraryStats?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(L("mac.prefs"))
            Card(spacing: 14) {
                groupLabel(L("common.search"))
                VStack(alignment: .leading, spacing: 8) {
                    FlowLayout(spacing: 6) {
                        ForEach(SearchKeyword.all, id: \.key) { kw in Pill(text: kw.info.word, color: .accentColor, symbol: kw.info.symbol) }
                    }
                }
                .padding(.vertical, 2)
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

/// 下载帖子, laid out as on iOS: the running download (and what failed, or waits) first, then the
/// way and the folder as two menu rows (they hold for the batch too), the batch import as rows
/// (choose the file, its options behind the arrow, start), and the account Cookies as rows that
/// open their editor under them.
struct DownloadPageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    @StateObject private var m = DownloadModel.shared
    @State private var dropTargeted = false
    @State private var batchOptionsExpanded = false

    var body: some View {
        let _ = live.count
        let status = Core.downloadStatus()
        SettingsCanvas {
            if let a = ActivityCenter.shared.activities.first(where: { $0.kind == .download }) {
                Card(tint: .accentColor, spacing: 14) {
                    ActivityRow(activity: a)
                    if status?.running == true {
                        RowDivider()
                        actionRow(L("settings.pause"), symbol: "pause", color: .orange) {
                            do { try Core.stopDownload(pause: true) } catch { macAlert(env.window, L("settings.pauseFailed"), error.localizedDescription) }
                        }
                        RowDivider(inset: 38)
                        actionRow(L("settings.cancelDownload"), symbol: "xmark", color: .red, destructive: true) {
                            do { try Core.stopDownload(pause: false) } catch { macAlert(env.window, L("common.couldNotCancel"), error.localizedDescription) }
                        }
                    }
                }
            }

            if let d = status, !d.running, d.paused > 0 {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(L("settings.paused", d.paused), note: L("settings.paused.footer"))
                    Card(spacing: 14) {
                        actionRow(L("settings.resume"), symbol: "play.fill", color: .blue) {
                            do { try Core.resumeDownload() } catch { macAlert(env.window, L("settings.resumeFailed"), error.localizedDescription) }
                        }
                        RowDivider(inset: 38)
                        actionRow(L("settings.cancelJobs"), symbol: "xmark", color: .red, destructive: true) {
                            do { try Core.stopDownload(pause: false) } catch { macAlert(env.window, L("common.couldNotCancel"), error.localizedDescription) }
                        }
                    }
                }
            }

            FailedDownloadsSection(failures: Core.downloadFailures())

            // the way and the folder first and apart: they hold for the batch import below too
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("settings.section.method"), note: L("settings.method.footer"))
                Card(spacing: 14) {
                    CardRow(symbol: "point.3.connected.trianglepath.dotted", color: .indigo, title: L("settings.method")) {
                        Picker("", selection: $m.route) {
                            ForEach(Array(DownloadModel.routes.enumerated()), id: \.offset) { i, r in Text(r.title).tag(i) }
                        }.labelsHidden().pickerStyle(.menu).fixedSize()
                    }
                    RowDivider(inset: 38)
                    CardRow(symbol: "folder.fill", color: .teal, title: L("settings.intoFolder")) {
                        Menu {
                            Picker("", selection: $m.folder) {
                                Text(L("common.notIntoFolder")).tag("")
                                ForEach(Core.folders().map(\.name), id: \.self) { Text($0).tag($0) }
                            }.pickerStyle(.inline).labelsHidden()
                            Divider()
                            Button(L("common.newFolderEllipsis")) { m.newFolder(env.window) }
                        } label: {
                            Text(m.folder.isEmpty ? L("common.notIntoFolder") : m.folder)
                        }.menuStyle(.button).fixedSize()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("settings.batch"))
                Card(spacing: 14) {
                    // the file: the row chooses it (or takes one dropped on it); the arrow shows the options
                    HStack(spacing: 10) {
                        Button { m.chooseBatch(env.window) } label: {
                            CardRow(symbol: "doc.badge.plus", color: .indigo, title: L("settings.batch.pick")) { EmptyView() }
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) { batchOptionsExpanded.toggle() }
                        } label: {
                            Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)).foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(batchOptionsExpanded ? 180 : 0))
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(L("models.expand"))
                    }
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(dropTargeted ? Color.accentColor.opacity(0.12) : .clear))
                    .padding(-4)
                    .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                        guard let p = providers.first else { return false }
                        let window = env.window
                        _ = p.loadObject(ofClass: URL.self) { url, _ in
                            guard let url else { return }
                            DispatchQueue.main.async { m.loadBatch(url, window) }
                        }
                        return true
                    }
                    if let name = m.batchName {
                        RowDivider(inset: 38)
                        CardRow(symbol: "doc.text.fill", color: .green, title: name) {
                            Text(L("mac.batch.count", m.batch.count)).foregroundStyle(.secondary)
                        }
                    }
                    if batchOptionsExpanded {
                        RowDivider(inset: 38)
                        CardRow(symbol: "number", color: .gray, title: L("settings.batch.posts")) {
                            Text(m.batch.isEmpty ? "—" : "\(m.batch.count)").foregroundStyle(.secondary).monospacedDigit()
                        }
                        RowDivider(inset: 38)
                        CardRow(symbol: "arrow.triangle.branch", color: .teal, title: L("settings.batch.concurrency")) {
                            Stepper(value: $m.concurrency, in: 1...16) { Text("\(m.concurrency)").monospacedDigit() }.fixedSize()
                        }
                        RowDivider(inset: 38)
                        CardRow(symbol: "timer", color: .orange, title: L("settings.batch.interval")) {
                            Stepper(value: $m.interval, in: 0...10_000, step: 250) {
                                Text(String(format: L("settings.batch.seconds"), Double(m.interval) / 1000)).monospacedDigit()
                            }.fixedSize()
                        }
                    }
                    RowDivider(inset: 38)
                    actionRow(L("settings.batch.start"), symbol: "square.and.arrow.down.on.square", color: .green, enabled: !m.batch.isEmpty) {
                        m.startBatch(env.window)
                    }
                }
            }

            MacCookiesSection()
        }
        .onAppear { live.start(every: 1) }
        .onDisappear { live.stop() }
    }

    /// A row that is a button, as iOS's: the symbol, the title in the accent colour (red when it
    /// deletes or stops).
    private func actionRow(_ title: String, symbol: String, color: Color, destructive: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                IconTile(symbol: symbol, color: destructive ? .red : color, size: 30)
                Text(title).font(.system(size: 13.5, weight: .medium)).foregroundStyle(destructive ? Color.red : Color.accentColor)
                Spacer(minLength: 10)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }
}

/// The account Cookies, as on iOS: one card, a row for each account and one for 添加账号 Cookie;
/// a row opens its editor under it (one at a time).
private struct MacCookiesSection: View {
    @EnvironmentObject private var env: PaneEnv
    @State private var accounts: [Core.CookieAccount] = Core.cookiesList()
    /// The open editor: an account's id, "" for a new one, nil when every row is closed.
    @State private var open: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeading(L("settings.cookie.header"), note: L("cookie.multi.footer"))
            Card(spacing: 14) {
                ForEach(accounts) { acc in
                    expanderRow(symbol: "key.fill", color: .orange, title: acc.displayName, detail: acc.detailLine, isOpen: open == acc.id) { toggle(acc.id) }
                    if open == acc.id {
                        MacCookieEditor(account: acc, onChanged: reload, onDone: { open = nil; reload() }, onDelete: { confirmDelete(acc) })
                            .id(acc.id)
                    }
                    RowDivider(inset: 38)
                }
                expanderRow(symbol: "plus.circle.fill", color: .blue, title: L("cookie.add"), detail: nil, isOpen: open == "") { toggle("") }
                if open == "" {
                    MacCookieEditor(account: nil, onChanged: reload, onDone: { open = nil; reload() }, onDelete: nil)
                        .id("new")
                }
            }
        }
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: SyncService.changed)) { _ in reload() }
    }

    private func expanderRow(symbol: String, color: Color, title: String, detail: String?, isOpen: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CardRow(symbol: symbol, color: color, title: title, detail: detail) {
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .bold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toggle(_ id: String) {
        withAnimation(.snappy) { open = open == id ? nil : id }
    }

    private func reload() {
        accounts = Core.cookiesList()
        // removed meanwhile (on another device): its editor goes with it
        if let o = open, !o.isEmpty, !accounts.contains(where: { $0.id == o }) { open = nil }
    }

    private func confirmDelete(_ acc: Core.CookieAccount) {
        macChoose(env.window, title: L("cookie.delete.title", acc.displayName), message: L("cookie.delete.message"), options: [L("common.delete")]) { _ in
            do {
                _ = try Core.deleteCookie(acc.id)
                open = nil
                reload()
            } catch {
                macAlert(env.window, L("mac.deleteFailed"), error.localizedDescription)
            }
        }
    }
}

/// The editor under a Cookie row, as on iOS: the three fields with their names above them, what
/// the last check found (in place), and 检查 Cookie on the left (gray, not the accent colour),
/// 取消 or 删除 and 保存 on the right. 保存 waits for both tokens.
private struct MacCookieEditor: View {
    let account: Core.CookieAccount?
    let onChanged: () -> Void
    let onDone: () -> Void
    let onDelete: (() -> Void)?
    @EnvironmentObject private var env: PaneEnv
    @State private var current: Core.CookieAccount?
    @State private var label: String
    @State private var authToken: String
    @State private var ct0: String
    @State private var screenName: String?
    @State private var checking = false
    @State private var result: (ok: Bool, text: String)?

    init(account: Core.CookieAccount?, onChanged: @escaping () -> Void, onDone: @escaping () -> Void, onDelete: (() -> Void)?) {
        self.account = account
        self.onChanged = onChanged
        self.onDone = onDone
        self.onDelete = onDelete
        _current = State(initialValue: account)
        _label = State(initialValue: account?.label ?? "")
        _authToken = State(initialValue: account?.authToken ?? "")
        _ct0 = State(initialValue: account?.ct0 ?? "")
        _screenName = State(initialValue: account?.screenName)
    }

    private var tokens: (String, String)? {
        let a = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = ct0.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty || c.isEmpty ? nil : (a, c)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            field(L("cookie.label"), monospaced: false, text: $label)
            field("auth_token", monospaced: true, text: $authToken)
            field("ct0", monospaced: true, text: $ct0)
            if let r = result {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(r.ok ? Color.green : Color.red)
                    Text(r.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                Button { check() } label: {
                    HStack(spacing: 5) {
                        if checking { ProgressView().controlSize(.small) } else { Image(systemName: "checkmark.shield") }
                        Text(checking ? L("settings.cookie.checking") : L("settings.cookie.check"))
                    }
                }
                .disabled(checking)
                Spacer()
                if let onDelete {
                    Button(L("common.delete"), role: .destructive, action: onDelete).disabled(checking)
                } else {
                    Button(L("common.cancel"), action: onDone).disabled(checking)
                }
                Button(L("common.save")) { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(checking || tokens == nil)
            }
            .padding(.top, 4)
        }
        .padding(.leading, 42)
        .padding(.bottom, 4)
        .onChange(of: authToken) { _, _ in tokensChanged() }
        .onChange(of: ct0) { _, _ in tokensChanged() }
    }

    private func field(_ title: String, monospaced: Bool, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 12, design: monospaced ? .monospaced : .default)).foregroundStyle(.secondary)
            TextField("", text: text).labelsHidden().accessibilityLabel(title).textFieldStyle(.roundedBorder)
                .font(.system(size: 13, design: monospaced ? .monospaced : .default))
        }
    }

    /// What was checked is not what is typed now.
    private func tokensChanged() {
        guard result != nil else { return }
        result = nil
        screenName = current?.screenName
    }

    private func check() {
        guard let t = tokens else { return macAlert(env.window, L("cookie.fillBoth")) }
        let (a, c) = t
        checking = true
        result = nil
        // a network request of up to ~30 s: never on the main thread
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Core.checkCookies(authToken: a, ct0: c)
            DispatchQueue.main.async {
                checking = false
                if r.ok, let sn = r.screenName, !sn.isEmpty {
                    screenName = sn
                    result = (true, L("cookie.signedIn", sn))
                    // a saved account learns whom it signs in as right away
                    if let acc = current, let updated = try? Core.saveCookie(id: acc.id, label: label, authToken: a, ct0: c, screenName: sn) {
                        current = updated
                        onChanged()
                    }
                } else {
                    result = (false, r.detail.isEmpty ? r.title : "\(r.title)\n\(r.detail)")
                }
            }
        }
    }

    private func save() {
        guard let t = tokens else { return macAlert(env.window, L("cookie.fillBoth")) }
        let (a, c) = t
        do {
            _ = try Core.saveCookie(id: current?.id, label: label, authToken: a, ct0: c, screenName: screenName)
            onDone()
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
        let reports = Core.importReports()
        let df: DateFormatter = { let f = DateFormatter(); f.dateFormat = L("date.monthDayTime"); return f }()
        SettingsCanvas {
            ActivityCard(kinds: [.importing])

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("common.import"), note: L("mac.import.footer"))
                Card(spacing: 12) {
                    NavRow(symbol: "archivebox", color: .brown, title: L("mac.import.legacy"), detail: L("mac.import.legacy.detail")) {
                        importFile([.zip]) { try Core.importLegacyZip($0, folder: $1) }
                    }
                    RowDivider(inset: 38)
                    NavRow(symbol: "square.dashed", color: .indigo, title: L("mac.import.loose"), detail: L("mac.import.loose.detail")) {
                        importFile([.zip]) { try Core.importLooseZip($0, folder: $1) }
                    }
                    RowDivider(inset: 38)
                    NavRow(symbol: "shippingbox", color: .blue, title: L("mac.import.pack"), detail: L("mac.import.pack.detail")) {
                        importFile([.tlpack, .zip]) { try Core.importPack($0, folder: $1) }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("common.backup"))
                Card(tint: .purple, spacing: 14) {
                    HStack(alignment: .center, spacing: 12) {
                        IconTile(symbol: "externaldrive.fill.badge.timemachine", color: .purple, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("mac.backup.title")).font(.system(size: 13, weight: .semibold))
                            Text(L("mac.backup.detail"))
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            // a backup holds every original: not while some are only on other devices
                            if let why = OffloadSupport.backupBlocked() {
                                Label(why, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 8)
                        Button { backup() } label: { Label(L("mac.backup.button"), systemImage: "arrow.down.doc.fill") }.buttonStyle(.borderedProminent)
                            .disabled(OffloadSupport.backupBlocked() != nil)
                    }
                }
            }

            if !reports.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeading(L("common.importRecords"), note: L("import.history.footer"),
                                   trailing: AnyView(Button(L("mac.deleteAll")) { let all = Core.importReports(); deleteReports(all.map(\.file), what: L("mac.importHistory.all", all.count)) }.buttonStyle(.borderless).foregroundStyle(.red)))
                    Card(spacing: 12) {
                        ForEach(Array(reports.enumerated()), id: \.element.file) { i, r in
                            if i > 0 { RowDivider() }
                            HStack(spacing: 12) {
                                IconTile(symbol: r.issues == 0 ? "checkmark" : "exclamationmark", color: r.issues == 0 ? .green : .orange, size: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? L("import.source.unknown") : URL(fileURLWithPath: r.source).lastPathComponent).font(.system(size: 13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                                    Text(df.string(from: r.date)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Pill(text: r.issues == 0 ? L("mac.importHistory.ok") : L("mac.importHistory.issues", r.issues), color: r.issues == 0 ? .green : .orange)
                                Button(L("mac.viewEllipsis")) { env.open(L("import.details"), MacSettingsPages.importReport(file: r.file, date: r.date)) }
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
        macChoose(window, title: L("mac.importHistory.deleteTitle", what), message: L("import.deleteAll.message"), options: [L("common.delete")]) { _ in
            do {
                let r = try Core.deleteImportReports(files, owned: ShareInbox.ownedRoots)
                live.poke()
                macAlert(window, L("mac.importHistory.deleted", r.reports), r.sources > 0 ? L("mac.importHistory.freed", r.sources, ActivityCenter.bytes(r.bytes)) : nil)
            } catch { macAlert(window, L("mac.deleteFailed"), error.localizedDescription) }
        }
    }

    private func backup() {
        let window = env.window
        if let why = OffloadSupport.backupBlocked() { return macAlert(window, L("export.failed"), why) }
        saveBackup()
    }

    private func saveBackup() {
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
            VStack(alignment: .leading, spacing: 10) {
            SectionHeading(L("cards.title"))
            Card(spacing: 14) {
                CardRow(symbol: "rectangle.split.3x1", color: .teal, title: L("cards.section")) {
                    Picker("", selection: Binding(get: { LibraryPrefs.cardDensityLandscape }, set: { LibraryPrefs.cardDensityLandscape = $0 })) {
                        ForEach(0..<3, id: \.self) { Text(LibraryPrefs.densityNames[$0]).tag($0) }
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
            }
            }
            VStack(alignment: .leading, spacing: 10) {
            SectionHeading(L("mascot.title"))
            Card(spacing: 14) {
                ToggleRow(symbol: "pawprint.fill", color: .orange, mascot: "settings", alwaysMascot: true, title: L("mascot.toggle"),
                          isOn: Binding(get: { Mascot.isOn }, set: { Mascot.isOn = $0 }))
                RowDivider(inset: 38)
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
        }
        .onAppear { live.start() }
        .onDisappear { live.stop() }
    }
}

/// 隐私: biometric lock settings.
struct PrivacyPageView: View {
    var body: some View {
        SettingsCanvas {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("settings.section.lock"))
                Card(spacing: 14) { AppLockRow() }
            }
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
        // a part opens as a sheet over the page (its ⓘ), as in System Settings › Storage
        SettingsCanvas {
            StorageUsageView(links: StorageLinks(
                models: { env.open(L("common.aiModels"), MacSettingsPages.models()) },
                optimizeStorage: { env.open(L("offload.title"), MacSettingsPages.optimizeStorage()) },
                importRecords: { env.open(L("common.importAndBackup"), MacSettingsPages.transfer()) }))
        }
    }
}

/// Optimize Storage settings page for macOS.
struct OptimizeStoragePageView: View {
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()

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
            }
            if let warning = OffloadSupport.fewFullWarning(status) {
                Banner(text: warning, symbol: "exclamationmark.triangle.fill", color: .orange)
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
                    // the limit belongs to 原图总量上限 only: free space on the device needs no number
                    if isTarget {
                        RowDivider(inset: 38)
                        CardRow(symbol: "externaldrive", color: .orange, title: L("offload.policy.maxBytes")) {
                            Picker("", selection: Binding(
                                get: { currentBytes },
                                set: { bytes in applyPolicy(.target(bytes: bytes)) }
                            )) {
                                ForEach(OffloadSupport.targetPresets, id: \.self) { bytes in
                                    Text(OffloadSupport.formatBytes(bytes)).tag(bytes)
                                }
                            }
                            .labelsHidden().pickerStyle(.menu).fixedSize()
                        }
                    }
                    // (no 立即整理: a pass runs on its own after syncing)
                }
            }

            SectionHeading(L("offload.section.devices"))
            Card(spacing: 12) {
                CardRow(symbol: "laptopcomputer", color: isOn ? .blue : .green, title: L("offload.thisDeviceNamed", SyncService.shared.status?.deviceName ?? SyncService.deviceName)) {
                    Text(isOn ? L("offload.role.offloading") : L("offload.role.full"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                let peers = SyncService.shared.status?.peers ?? []
                ForEach(peers, id: \.device) { p in
                    RowDivider(inset: 38)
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
        // (the counts also change without a notification: a pass after a sync)
        .onAppear { live.start(every: 5) }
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
                if on { OffloadSupport.runPassSoon() }
            }
        } catch {
            macAlert(env.window, L("common.notDone"), error.localizedDescription)
        }
    }

    private func applyPolicy(_ policy: Core.OffloadPolicy) {
        do {
            try Core.offloadSetPolicy(policy)
            NotificationCenter.default.post(name: OffloadSupport.changed, object: nil)
            OffloadSupport.runPassSoon()
        } catch {
            macAlert(env.window, L("common.notDone"), error.localizedDescription)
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
                Text(version).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .accessibilityIdentifier("aboutVersion")
                    .padding(.top, 8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            VStack(alignment: .leading, spacing: 10) {
                Card {
                    NavRow(title: L("menu.welcome"), id: "aboutWelcome") {
                        MacWelcomeController.shared.show(relativeTo: env.window)
                    }
                    RowDivider(inset: 0)
                    NavRow(title: "GitHub", id: "aboutGitHub") {
                        NSWorkspace.shared.open(UpdateCheck.projectURL)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                SectionHeading(L("about.acknowledgments"))
                Card {
                    CardRow(title: "Claude · ChatGPT · Gemini") { EmptyView() }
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
                        RowDivider(inset: 38)
                        CardRow(symbol: "exclamationmark.triangle.fill", color: .orange, title: L("common.problemLog")) {
                            Button(L("common.view")) { env.open(L("common.problemLog"), MacSettingsPages.problems()) }
                        }
                        RowDivider(inset: 38)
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
