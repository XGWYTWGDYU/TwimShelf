import AppKit
import SettingsKit
import SwiftUI

/// A page of the settings, by value: those in the window's sidebar, and those opened from them.
enum SettingsPane: Hashable {
    case library, download, transfer, tags, models, sync, browserExtension(autoCheckUpdate: Bool)
    case display, privacy, storage, about
    // opened from another page
    case modelHub, modelHubRepo(String), optimizeStorage, report, reportFile(DiagnosticFile), problems
    case importReport(file: String, date: Date?), importDuplicates(file: String)

    @MainActor @ViewBuilder var page: some View {
        switch self {
        case .library: SettingsRootView()
        case .download: DownloadPageView()
        case .transfer: TransferPageView()
        case .tags: TagsPageView()
        case .models: ModelsPageView()
        case .sync: SyncPageView()
        case .browserExtension(let check): ExtensionPageView(autoCheckUpdate: check)
        case .display: DisplayPageView()
        case .privacy: PrivacyPageView()
        case .storage: StoragePageView()
        case .about: AboutPageView()
        case .modelHub: ModelHubPageView()
        case .modelHubRepo(let repo): ModelHubRepoPageView(repo: repo)
        case .optimizeStorage: OptimizeStoragePageView()
        case .report: ReportPageView()
        case .reportFile(let file): DiagnosticFileText(file: file)
        case .problems: ProblemsPageView()
        case .importReport(let file, let date): ImportReportPageView(file: file, date: date)
        case .importDuplicates(let file): ImportDuplicatesPageView(file: file)
        }
    }
}

/// A page opened from another one, with the title it is opened under.
struct SettingsRoute: Hashable {
    let title: String
    let pane: SettingsPane
}

/// What a page needs from the window it is in: dialogs and sheets belong to that window, and the
/// pages it opens go on top of it there.
@MainActor
final class PaneEnv: ObservableObject {
    weak var window: NSWindow?
    var push: (SettingsRoute) -> Void = { _ in }
    func open(_ title: String, _ pane: SettingsPane) { push(SettingsRoute(title: title, pane: pane)) }
}

/// What the app asks of the settings window: which page of the sidebar to show.
@MainActor
final class SettingsWindowModel: ObservableObject {
    @Published fileprivate(set) var request: SettingsNavigationRequest?
    /// The page to open on top of the one asked for, once that one is shown.
    fileprivate var then: SettingsRoute?
    /// The extension page is asked to look for an update when the extension itself opened it.
    @Published fileprivate(set) var checkExtension = false

    func show(_ title: String, then route: SettingsRoute? = nil) {
        then = route
        request = SettingsNavigationRequest(groupTitles: [title])
    }
}

/// The settings: which pages there are and what finds them in the search. SettingsKit keeps the
/// index, the search and where the window is; the pages and their look are the app's own.
struct MacSettings: SettingsContainer {
    @ObservedObject var model: SettingsWindowModel
    let env: PaneEnv

    var settingsBody: some SettingsContent {
        SettingsPage(L("common.library"), systemImage: "photo.stack") { SettingsPane.library.page }
            .settingsTags([L("update.check"), L("mac.wipe.title")])
        SettingsSection(L("settings.section.content")) {
            SettingsPage(L("common.downloadPosts"), systemImage: "arrow.down.circle") { SettingsPane.download.page }
                .settingsTags(["Cookie", L("settings.batch")])
            SettingsPage(L("common.importAndBackup"), systemImage: "shippingbox") { SettingsPane.transfer.page }
                .settingsTags([L("mac.import.loose"), L("mac.import.pack"), L("mac.backup.title"), L("common.importRecords")])
            SettingsPage(L("common.tags"), systemImage: "tag") { SettingsPane.tags.page }
        }
        SettingsSection(L("settings.section.smart")) {
            SettingsPage(L("common.aiModels"), systemImage: "sparkles") { SettingsPane.models.page }
                .settingsTags(["AI", L("hub.title")])
            SettingsPage(L("mac.sync"), systemImage: "arrow.triangle.2.circlepath") { SettingsPane.sync.page }
            SettingsPage(L("ext.title"), systemImage: "puzzlepiece.extension") { SettingsPane.browserExtension(autoCheckUpdate: model.checkExtension).page }
        }
        SettingsSection(L("common.view")) {
            SettingsPage(L("settings.display"), systemImage: "eye") { SettingsPane.display.page }
            SettingsPage(L("applock.section"), systemImage: "lock.shield") { SettingsPane.privacy.page }
        }
        SettingsSection(L("sidebar.app")) {
            SettingsPage(L("storage.title"), systemImage: "internaldrive") { SettingsPane.storage.page }
                .settingsTags([L("offload.title")])
            SettingsPage(L("settings.about"), systemImage: "info.circle") { SettingsPane.about.page }
                .settingsTags([L("common.problemLog")])
        }
    }

    var body: some View {
        SettingsKit.SettingsHost(container: self, title: L("place.settings"), navigationRequest: model.request, onNavigationResult: { _, _ in }) { context in
            MacSettingsLayout(context: context, model: model)
        }
        .environmentObject(env)
    }
}

/// The window: the pages in a sidebar with the search above them, the page shown beside it.
private struct MacSettingsLayout: View {
    let context: SettingsPresentationContext
    @ObservedObject var model: SettingsWindowModel
    @EnvironmentObject private var env: PaneEnv
    @StateObject private var live = LiveTick()
    @AppStorage(Mascot.key) private var mascotOn = false

    var body: some View {
        NavigationSplitView {
            List(selection: selection) {
                if context.isSearching { results } else { pages }
            }
            .listStyle(.sidebar)
            .searchable(text: context.searchText, placement: .sidebar)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 280)
        } detail: {
            NavigationStack(path: context.navigationPath) {
                Group {
                    if let page = context.selectedGroup.wrappedValue {
                        page.content.id(page.id).navigationTitle(page.title)
                    } else { Color.clear }
                }
                .settingsNavigationControls()
                .navigationDestination(for: SettingsRoute.self) { route in
                    route.pane.page.navigationTitle(route.title).settingsNavigationControls()
                }
            }
        }
        .onAppear {
            let path = context.navigationPath
            env.push = { path.wrappedValue.append($0) }
            if context.selectedGroup.wrappedValue == nil, model.request == nil { model.show(L("common.library")) }
            live.start()
        }
        .onDisappear { live.stop() }
        // the page asked for is shown: now what goes on top of it
        .onChange(of: context.selectedGroup.wrappedValue?.id) { openThen() }
        .onChange(of: model.request?.id) { openThen() }
    }

    private func openThen() {
        guard let route = model.then else { return }
        model.then = nil
        DispatchQueue.main.async { env.push(route) }
    }

    @ViewBuilder private var pages: some View {
        ForEach(context.nodes) { node in
            if node.kind == .page { row(node) } else {
                Section(node.title) { ForEach(node.children ?? []) { row($0) } }
            }
        }
    }

    private func row(_ node: SettingsNode) -> some View {
        Label { Text(node.title) } icon: {
            if mascotOn, node.title == L("common.downloadPosts"), ActivityCenter.shared.activities.contains(where: { $0.kind == .download }) {
                Image(nsImage: Mascot.icon("bag", side: 18))
            } else { Image(systemName: node.systemImage ?? "gearshape") }
        }
        .tag(node.id)
    }

    @ViewBuilder private var results: some View {
        if context.searchResults.isEmpty {
            Text(L("tags.noMatch")).foregroundStyle(.secondary)
        }
        ForEach(context.searchResults) { r in
            Label(r.entry.title, systemImage: r.entry.systemImage ?? "magnifyingglass").tag(r.entry.id)
        }
    }

    /// The page chosen in the sidebar: what was open on top of the last one goes.
    private var selection: Binding<UUID?> {
        Binding { context.selectedGroup.wrappedValue?.id } set: { id in
            guard let id else { return }
            if let r = context.searchResults.first(where: { $0.entry.id == id }), context.isSearching {
                context.open(r.destination, style: .split)
                return
            }
            let all = context.nodes.flatMap { [$0] + ($0.children ?? []) }
            guard let node = all.first(where: { $0.id == id }), let page = context.groupConfiguration(for: node) else { return }
            context.navigationPath.wrappedValue = NavigationPath()
            context.selectedGroup.wrappedValue = page
        }
    }
}

/// The settings window: one, of its own, beside the main one. It keeps its size and place, and
/// closes with the main window (whose app lock then guards both).
final class MacSettingsWindowController: NSWindowController {
    let model = SettingsWindowModel()
    private let env = PaneEnv()

    init() {
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 660),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: true)
        w.title = L("place.settings")
        w.toolbarStyle = .unified
        w.isReleasedWhenClosed = false
        w.isRestorable = false
        host.sizingOptions = []
        host.sceneBridgingOptions = [.toolbars, .title]
        host.rootView = AnyView(MacSettings(model: model, env: env))
        w.contentViewController = host
        w.setContentSize(NSSize(width: 900, height: 660))
        w.contentMinSize = NSSize(width: 740, height: 460)
        super.init(window: w)
        env.window = w
        // (not "SettingsWindow": that one was a narrow panel)
        if !w.setFrameUsingName("SettingsPages") { w.center() }
        w.setFrameAutosaveName("SettingsPages")
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows the window, at a page when one is named, with `route` on top of it.
    func open(_ title: String? = nil, then route: SettingsRoute? = nil, checkExtension: Bool = false) {
        if checkExtension { model.checkExtension = true }
        if let title { model.show(title, then: route) }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}
