import AppKit
import SwiftUI
import os

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSToolbarDelegate, NSSearchFieldDelegate, NSMenuItemValidation {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    var window: NSWindow!
    let feed = MacFeedViewController()
    lazy var settings = MacSettingsWindowController()
    /// The search, the same as on iOS: capsules for conditions and text, and an × to end it.
    let tokenSearch = MacTokenSearch()
    private var searchTerms: [String] = []
    /// The window's content: the sidebar, and 浏览 or a collection beside it.
    lazy var root = MacRootViewController(feed: feed)

    /// 开机自启's launch: the library opens and works, the window waits until TwimShelf is opened.
    private var startHidden = false
    /// The window was closed and TwimShelf goes on: the app lock asks again before it shows.
    private var lockWhenShown = false
    /// TwimShelf runs without its window (关闭窗口后继续运行, or started by 开机自启): macOS must not slow it
    /// down then (App Nap); the Mac still sleeps.
    private var withoutWindow: NSObjectProtocol? {
        willSet { if let withoutWindow { ProcessInfo.processInfo.endActivity(withoutWindow) } }
    }
    private func beginWithoutWindow() {
        withoutWindow = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "downloads, sync and tagging without a window")
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        KeepRunning.settle()
        startHidden = LoginItem.launchedByLogin() && LoginItem.isOn
    }

    /// A downloaded update waiting beside the app goes in place as it quits.
    @MainActor func applicationWillTerminate(_ notification: Notification) { MacUpdate.applyOnQuit() }

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        LibraryPrefs.removeRetired()
        if startHidden {
            beginWithoutWindow()
            lockWhenShown = AppLock.enabled
            startOpening()
            return
        }
        // with the app lock on, nothing opens (library, menus, windows) until it is passed
        if AppLock.enabled { showLock() } else { startOpening() }
    }

    /// Opened again (the Dock, Finder, Launchpad) while the window is closed: the window shown (after
    /// the app lock, when it is on).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { if libraryReady, !(window?.isVisible ?? false) { bringBack() } }
        return true
    }

    @MainActor private func bringBack(then act: (() -> Void)? = nil) {
        if lockWhenShown {
            AppLock.authenticate { [weak self] outcome in
                switch outcome {
                case .passed, .unavailable: self?.lockWhenShown = false; self?.showWindowAgain(); act?()
                case .stayed: break
                }
            }
        } else { showWindowAgain(); act?() }
    }

    /// For what needs the main window, or must not show past the app lock: the window comes back first.
    @MainActor private func withWindow(_ act: @escaping () -> Void) {
        if withoutWindow != nil { bringBack(then: act) } else { act() }
    }

    @MainActor private func showWindowAgain() {
        withoutWindow = nil
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// The main window closed: with 关闭窗口后继续运行 on TwimShelf goes on without it, in the Dock.
    @MainActor private func mainWindowClosed() {
        // the settings go with it: the app lock guards both when the window is shown again
        settings.close()
        guard KeepRunning.isOn else { return }
        lockWhenShown = AppLock.enabled
        beginWithoutWindow()
    }

    private var lockWindow: NSWindow?
    private let lockState = AppLockScreen.State()

    /// A small window of its own; closing it quits, as the last window does.
    @MainActor private func showLock() {
        let screen = AppLockScreen(unlock: { [weak self] in self?.askToUnlock() }, openAnyway: { [weak self] in
            AppLock.enabled = false
            self?.unlocked()
        }, state: lockState)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 280), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.title = "TwimShelf"   // the product name, not translated
        w.contentViewController = NSHostingController(rootView: screen)
        w.setContentSize(NSSize(width: 420, height: 280))
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        lockWindow = w
        askToUnlock()
    }

    @MainActor private func askToUnlock() {
        guard !lockState.busy else { return }
        lockState.busy = true
        lockState.message = nil
        AppLock.authenticate { [weak self] outcome in
            guard let self else { return }
            self.lockState.busy = false
            switch outcome {
            case .passed: self.unlocked()
            case .stayed(let reason): self.lockState.message = reason
            case .unavailable: self.lockState.unavailable = true
            }
        }
    }

    /// The lock stays up until the main window is there: with no window left the app would quit.
    @MainActor private func unlocked() {
        lockState.busy = true
        startOpening()
    }

    @MainActor private func startOpening() {
        // Opening the library (the database and its upgrades, removals a quit interrupted, files left
        // without a record, sync records waiting for this version) usually takes a moment; the main
        // window comes when it is done. Only an opening that goes on (a large upgrade) shows a
        // small window saying so, rather than nothing at all.
        var loading: NSWindow?
        let slow = DispatchWorkItem {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
            w.title = L("app.opening")
            w.isReleasedWhenClosed = false
            w.contentView = NSTextField(labelWithString: L("app.checking"))
            w.center(); w.makeKeyAndOrderFront(nil)
            loading = w
        }
        if !startHidden { DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: slow) }
        Task {
            let opened = await Task.detached(priority: .userInitiated) { Core.open() }.value
            slow.cancel()
            guard opened else { macAlert(loading, L("app.openFailed"), Core.libraryDirectory.path); return }
            libraryReady = true
            finishOpening()
            loading?.orderOut(nil)
            let urls = pendingOpenURLs; pendingOpenURLs = []
            if !urls.isEmpty { self.application(NSApp, open: urls) }
        }
    }

    private var libraryReady = false
    /// The main window's last frame at or above its minimum size (see `guardWindowSize`).
    private var lastGoodFrame: NSRect?
    private var pendingOpenURLs: [URL] = []
    @MainActor private func finishOpening() {
        #if DEBUG
        if let out = ProcessInfo.processInfo.environment["TL_MEMORY_AUDIT"],
           let models = ProcessInfo.processInfo.environment["TL_MEMORY_AUDIT_MODELS"],
           ProcessInfo.processInfo.environment["TL_LIBRARY_DIR"] != nil {
            Core.setModelsDirectory(URL(fileURLWithPath: models, isDirectory: true))
            Task {
                await AIEngine.shared.auditIdleMemory(to: URL(fileURLWithPath: out))
                NSApp.terminate(nil)
            }
            return
        }
        if let out = ProcessInfo.processInfo.environment["TL_SETTINGS_LAYOUT_TEST"],
           ProcessInfo.processInfo.environment["TL_LIBRARY_DIR"] != nil {
            runSettingsLayoutAudit(out)
            return
        }
        #endif
        MemoryPressure.start()
        CrashWatch.shared.start()
        Session.applyStoredCookies()
        ModelStore.shared.configure()
        ActivityCenter.shared.start()
        GridThumbnails.keepLibraryWarm { NSScreen.main?.backingScaleFactor ?? 2 }   // grid thumbnails made ahead of time
        #if DEBUG
        SelfTest.runIfRequested()
        #endif
        buildMenu()

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.title = ""
        // kept when closed: a click in the Dock shows it again
        window.isReleasedWhenClosed = false
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mainWindowClosed() }
        }
        // the toolbar shows what is open (title and subtitle), except on Browse and in the viewer
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.contentViewController = root
        // a split view controller sizes the window to its smallest; start at a useful size
        window.setContentSize(NSSize(width: 1180, height: 820))
        window.contentMinSize = NSSize(width: 720, height: 480)
        installDropImport()
        // a grid's viewer lies over the pages and reaches under the sidebar, as they do; 浏览's covers the window
        feed.viewerHost = { [weak self] in self?.root.content.stage ?? NSView() }
        feed.responderAfterViewer = { [weak self] in self?.root.content.page?.grid }
        feed.onViewerReturned = { [weak self] item in self?.root.content.page?.comeBack(to: item) }
        feed.onSearchTag = { [weak self] t in self?.tokenSearch.addTerm(t) }
        feed.onRenameTerm = { [weak self] o, n in self?.tokenSearch.renameTerm(o, to: n) }
        feed.onClearSearch = { [weak self] in self?.tokenSearch.clearSearch() }
        // a search shows its results in 浏览
        tokenSearch.onChange = { [weak self] q in
            guard let self else { return }
            self.feed.applyQuery(q)
            self.searchTerms = q.terms
            if q != TokenQuery(), self.root.content.place != .browse { self.root.go(.browse) }
        }
        tokenSearch.onActiveChanged = { [weak self] _ in self?.refreshChrome() }
        feed.onByAddedChanged = { [weak self] _ in self?.refreshChrome() }
        feed.onSearchKeys = { [weak self] keys, replacing in self?.tokenSearch.search(keys: keys, replacing: replacing) }
        feed.currentKeys = { [weak self] in self?.tokenSearch.keys ?? [] }
        // a tag chosen on the tags page: its media are shown in 浏览
        NotificationCenter.default.addObserver(forName: MacFeedViewController.showLabelNote, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.root.go(.browse); self?.window.makeKeyAndOrderFront(nil) }
        }
        root.content.onChange = { [weak self] in self?.refreshChrome() }
        root.onViewerChanged = { [weak self] open in
            guard let self else { return }
            self.viewerOpen = open
            self.refreshChrome()
        }
        window.setFrameAutosaveName("MainWindow")
        window.toolbarStyle = .unified
        refreshChrome()
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.guardWindowSize(); self?.fitSearchWidth() }
        }
        NotificationCenter.default.addObserver(forName: ActivityCenter.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.root.content.place == .browse || self.root.content.place == .trash { self.refreshChrome() } }
        }
        if !window.setFrameUsingName("MainWindow") { window.center() }
        // a saved frame from before the sidebar (or a broken one) may be narrower than the minimum
        if window.frame.width < 720 || window.frame.height < 480 {
            window.setContentSize(NSSize(width: 1180, height: 820))
            window.center()
        }
        if !startHidden {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        lockWindow?.orderOut(nil)
        lockWindow = nil
        #if DEBUG
        if let dir = ProcessInfo.processInfo.environment["TL_WELCOME_SHOTS"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                MacWelcomeController.shared.debugCaptureAllPages(to: URL(fileURLWithPath: dir, isDirectory: true))
            }
        } else if ProcessInfo.processInfo.environment["TL_SHOW_WELCOME"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                MacWelcomeController.shared.show(relativeTo: self?.window)
            }
        } else if !startHidden && !ProcessInfo.processInfo.environment.keys.contains(where: { $0.hasPrefix("TL_") }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                MacWelcomeController.shared.showIfFirstLaunch(relativeTo: self?.window)
            }
        }
        #else
        if !startHidden {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                MacWelcomeController.shared.showIfFirstLaunch(relativeTo: self?.window)
            }
        }
        #endif
        // GitHub builds: a newer release, at most once a day
        MacUpdate.removeLeftovers()
        UpdateCheck.run { [weak self] r in MacUpdate.show(r, window: self?.window) }
        #if DEBUG
        if let info = Core.fakeUpdate {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in MacUpdate.show(.success(info), window: self?.window) }
        }
        if let dmg = ProcessInfo.processInfo.environment["TL_FAKE_UPDATE_DMG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                MacUpdate.debugFakeUpdate(dmg: dmg, auto: ProcessInfo.processInfo.environment["TL_FAKE_UPDATE_AUTO"] != nil, window: self?.window)
            }
        }
        #endif

        #if DEBUG
        if let out = ProcessInfo.processInfo.environment["TL_FILTER_TEST"], ProcessInfo.processInfo.environment["TL_LIBRARY_DIR"] != nil { runFeedFilterTest(out) }
        if let out = ProcessInfo.processInfo.environment["TL_RESIZE_TEST"] { runResizeBenchmark(out) }
        if let out = ProcessInfo.processInfo.environment["TL_FEED_INSERT_TEST"], ProcessInfo.processInfo.environment["TL_LIBRARY_DIR"] != nil,
           let first = ProcessInfo.processInfo.environment["TL_FEED_FIRST"], let then = ProcessInfo.processInfo.environment["TL_FEED_THEN"] {
            Task { try? await feed.debugInsertTest(first: first, then: then).write(toFile: out, atomically: true, encoding: .utf8); NSApp.terminate(nil) }
        }
        // a search first (typed as in the field: "贴文 猫"): the benchmarks then run over its results
        if let q = ProcessInfo.processInfo.environment["TL_SEARCH"] { let r = TokenQuery.split(q + " ", existing: []); tokenSearch.search(keys: TokenQuery(keys: r?.keys ?? [], text: r?.rest ?? q).keys, replacing: true) }
        if let out = ProcessInfo.processInfo.environment["TL_SCROLL_TEST"] { runScrollBenchmark(out) }
        if let out = ProcessInfo.processInfo.environment["TL_RENDER_CARD"] { renderCard(out) }
        if let dir = ProcessInfo.processInfo.environment["TL_UI_TOUR"] { runUITour(dir) }
        if let out = ProcessInfo.processInfo.environment["TL_GRID_BENCH"] { runGridBench(out) }
        if let base = ProcessInfo.processInfo.environment["TL_EXTERNAL_TEST"] { runExternalTest(base) }
        if let out = ProcessInfo.processInfo.environment["TL_VIEWER_SNAP"] { snapViewer(out) }
        if let dir = ProcessInfo.processInfo.environment["TL_CLOSE_TOUR"], ProcessInfo.processInfo.environment["TL_LIBRARY_DIR"] != nil { Task { await runCloseTour(dir) } }
        if let out = ProcessInfo.processInfo.environment["TL_MOMENTUM_TEST"], ProcessInfo.processInfo.environment["TL_LIBRARY_DIR"] != nil { Task { await runMomentumTest(out) } }
        if let dir = ProcessInfo.processInfo.environment["TL_VIEWER_TOUR"] { Task { await runViewerTour(dir) } }
        if let out = ProcessInfo.processInfo.environment["TL_VIEWER_STRESS"] { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in runViewerStress(out) } }
        if let out = ProcessInfo.processInfo.environment["TL_SWIPE_TEST"] { DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [self] in
            try? feed.debugSwipeTest().write(toFile: out, atomically: true, encoding: .utf8); NSApp.terminate(nil) } }
        #endif
        SyncService.shared.start()
        OffloadSupport.startObserving()
        // the browser extension sends links here while the app is open
        ExtensionReceiver.shared.start()
        NotificationCenter.default.addObserver(forName: ExtensionReceiver.openSettingsRequested, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bringBack { [weak self] in self?.settings.open(L("ext.title"), checkExtension: true) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            ExtensionReceiver.checkUpdateOnLaunch(window: self?.window)
        }
        // Recycle bin: delete what stayed longer than the retention period.
        DispatchQueue.global(qos: .utility).async { if Core.expireTrash() > 0 { DispatchQueue.main.async { NotificationCenter.default.post(name: .libraryChanged, object: nil) } } }
        if ProcessInfo.processInfo.environment["TL_SELFTEST"] == nil { AutoTagger.shared.startIfEnabled() }
        // photos / files shared from Photos or Finder: import as soon as a share completes
        ShareInbox.observe { ShareInbox.importPending() }
        ShareInbox.importPending()
        if CrashWatch.shared.lastRunAbnormal {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.feed.showMessage(L("lastRunAbnormal"))
            }
        }
        NotificationCenter.default.addObserver(forName: ShareInbox.failed, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { if let t = n.object as? String { self?.feed.showMessage(t) } }
        }
        NotificationCenter.default.addObserver(forName: ShareInbox.imported, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let reports = n.object as? [ImportReport] else { return }
                self?.feed.showMessage(ShareInbox.summary(reports))
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) { if libraryReady { ShareInbox.importPending() } }

    /// Closing the last window quits, unless TwimShelf is to go on without it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !KeepRunning.isOn }

    /// 下载帖子 in the Dock's menu: back to 浏览, and the quick download card.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard libraryReady else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: L("shortcut.downloadPosts"), action: #selector(quickDownloadFromDock), keyEquivalent: "").target = self
        return menu
    }

    @MainActor @objc private func quickDownloadFromDock() { withWindow { [weak self] in self?.showQuickDownloadPage() } }

    @MainActor private func showQuickDownloadPage() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        root.go(.browse)
        // after the page has come in, so the card hangs from where the button is
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showQuickDownload(from: self.toolbarItem(ID.quickDownload))
        }
    }

    /// twimshelf://share — the share extension launched the app. (No file opens the app: a
    /// backup is imported only from 导入与备份, never by opening it in Finder.)
    func application(_ application: NSApplication, open urls: [URL]) {
        guard libraryReady else { pendingOpenURLs.append(contentsOf: urls); return }
        if urls.contains(where: { $0.scheme?.hasPrefix("twimshelf") == true }) { ShareInbox.importPending() }
    }

    #if DEBUG
    /// The window a tour step wants pictured (a settings page, a popover), when not the main one.
    var tourSnap: NSWindow?
    #endif

    // MARK: Toolbar

    /// 浏览 has the system's toolbar (search and the feed's own controls). Every other page has the bar
    /// drawn here (`MacTopBar`): title and subtitle, then the page's buttons, greyed while they
    /// have nothing to work on. An open media has neither.
    private enum ToolbarMode: String { case browse, page, viewer }
    private var toolbarMode: ToolbarMode?
    private var viewerOpen = false

    enum ID {
        static let search = NSToolbarItem.Identifier("search")
        static let sortByAdded = NSToolbarItem.Identifier("sortByAdded")
        static let quickDownload = NSToolbarItem.Identifier("quickDownload")
        static let reshuffle = NSToolbarItem.Identifier("reshuffle")
        static let searchExport = NSToolbarItem.Identifier("searchExport")
    }
    private lazy var bar: MacTopBar = {
        let b = MacTopBar()
        b.sidebar = { [weak self] in self?.root.sidebarEdge ?? 0 }
        b[.back].onPress = { [weak self] in self?.goBack() }
        b[.zoomOut].onPress = { [weak self] in self?.page?.zoomOut() }
        b[.zoomIn].onPress = { [weak self] in self?.page?.zoomIn() }
        b[.more].menuMaker = { [weak self] in self?.page?.moreMenu() }
        b[.share].onPress = { [weak self] in self?.shareSelection() }
        b[.favorite].onPress = { [weak self] in self?.page?.toggleFavoriteOfSelection() }
        b[.addTo].menuMaker = { [weak self] in self?.page?.addToFolderMenu() }
        b[.takeOut].onPress = { [weak self] in self?.page?.removeSelectedFromFolder() }
        b[.trash].onPress = { [weak self] in self?.page?.trashSelected() }
        b[.restore].onPress = { [weak self] in self?.page?.restoreSelected() }
        b[.purge].onPress = { [weak self] in self?.page?.purgeSelected() }
        b[.newFolder].onPress = { [weak self] in self?.newFolder() }
        for (name, from) in [(NSWindow.didResizeNotification, window as AnyObject), (NSWindow.didEnterFullScreenNotification, window), (NSWindow.didExitFullScreenNotification, window), (NSSplitView.didResizeSubviewsNotification, root.split.splitView)] {
            NotificationCenter.default.addObserver(forName: name, object: from, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.attachBar() } }
        }
        return b
    }()

    /// The bar lies over the whole title bar (which is another one in full screen).
    private func attachBar() {
        guard let strip = window.standardWindowButton(.closeButton)?.superview else { return }
        if bar.superview !== strip {
            bar.frame = strip.bounds
            bar.autoresizingMask = [.width, .height]
            strip.addSubview(bar)
        }
        bar.needsLayout = true
    }

    private func refreshBar() {
        let c = root.content, bin = page?.bin == true
        var tools: Set<MacTopBar.Tool> = []
        if let page {
            tools = [.zoomOut, .zoomIn, .more]
            tools.formUnion(bin ? [.restore, .purge] : [.share, .favorite, .addTo, .trash])
            // a folder is a level below 文件夹
            if page.folder != nil { tools.formUnion([.back, .takeOut]) }
        } else if c.place == .allFolders { tools = [.newFolder] }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        attachBar()
        bar.isHidden = toolbarMode != .page
        let (title, subtitle) = c.titles
        bar.title.set(title, subtitle)
        bar.set(tools)
        func on(_ t: MacTopBar.Tool, _ yes: Bool) { if bar[t].isEnabled != yes { bar[t].isEnabled = yes } }
        on(.zoomOut, page?.canZoomOut == true)
        on(.zoomIn, page?.canZoomIn == true)
        for t in [MacTopBar.Tool.share, .favorite, .addTo, .takeOut, .trash, .restore, .purge] { on(t, page?.hasSelection == true) }
        let starred = page?.selectionIsFavorite == true
        bar[.favorite].show(starred ? "star.fill" : "star", L(starred ? "common.unfavorite" : "common.favorite"))
        bar.needsLayout = true
        bar.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    private func shareSelection() {
        guard let list = page?.shareURLsFetchingTheRest(), !list.isEmpty else { return }
        let b = bar[.share]
        NSSharingServicePicker(items: list).show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
    }

    private var page: MacMediaGridPage? { root.content.page }

    // MARK: Export of a search

    private var downloadPopover: NSPopover?

    /// A toolbar button's popover works as a toggle: clicking the button again closes it. (A
    /// transient popover closes itself on that click before the button acts, so a popover that
    /// went away a moment ago counts as open.)
    private func togglePopover(_ pop: NSPopover?) -> Bool {
        guard let pop else { return false }
        if pop.isShown { pop.close(); return true }
        if let closed = popoverClosedAt[ObjectIdentifier(pop)], ProcessInfo.processInfo.systemUptime - closed < 0.35 { return true }
        return false
    }
    private var popoverClosedAt: [ObjectIdentifier: TimeInterval] = [:]
    private var popoverCloseObservers: [String: NSObjectProtocol] = [:]
    /// Notes when the popover of a button (`slot`) closes; the previous popover's note goes.
    private func notePopoverCloses(_ pop: NSPopover, slot: String) {
        let id = ObjectIdentifier(pop)
        popoverCloseObservers[slot].map(NotificationCenter.default.removeObserver)
        popoverClosedAt = popoverClosedAt.filter { $0.key == id }
        popoverCloseObservers[slot] = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: pop, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.popoverClosedAt[id] = ProcessInfo.processInfo.systemUptime }
        }
    }
    private weak var searchToolbarItem: NSSearchToolbarItem?
    /// How many turns in a row a toolbar change has waited for the toolbar's view (refreshChrome).
    private var toolbarRetries = 0

    func toolbarItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        window.toolbar?.items.first { $0.itemIdentifier == id }
    }

    private func showQuickDownload(from item: NSToolbarItem?) {
        if togglePopover(downloadPopover) { return }
        let pop = NSPopover()
        pop.behavior = .transient
        let host = NSHostingController(rootView: QuickDownloadView(openSettings: { [weak self, weak pop] in
            pop?.close()
            guard let self else { return }
            self.settings.open(L("common.downloadPosts"))
        }, download: { [weak self, weak pop] in
            MainActor.assumeIsolated {
                DownloadModel.shared.download(self?.window)
                if DownloadModel.shared.links.isEmpty { pop?.close() }
            }
        }))
        host.sizingOptions = .preferredContentSize
        pop.contentViewController = host
        notePopoverCloses(pop, slot: "download")
        downloadPopover = pop
        if let item { pop.show(relativeTo: item) }
        else { pop.show(relativeTo: tokenSearch.field.bounds, of: tokenSearch.field, preferredEdge: .maxY) }
    }

    var exportPopover: NSPopover?

    /// The export button next to the search field: a small popover (two switches and the plain
    /// media switch, then 导出) for exactly the media the search shows now.
    func showSearchExport(from item: NSToolbarItem?) {
        if togglePopover(exportPopover) { return }
        guard feed.resultsAreCurrent else { return macAlert(window, L("search.busy.title"), L("search.busy.message")) }
        let ids = feed.resultMediaIds
        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        let host = NSHostingController(rootView: SearchExportView(count: ids.count) { [weak self, weak pop] in
            pop?.close()
            self?.exportSearchResult(ids)
        })
        host.sizingOptions = .preferredContentSize
        pop.contentViewController = host
        notePopoverCloses(pop, slot: "export")
        exportPopover = pop
        if let item { pop.show(relativeTo: item) }
        else { pop.show(relativeTo: tokenSearch.field.bounds, of: tokenSearch.field, preferredEdge: .maxY) }
    }

    private func exportSearchResult(_ ids: [String]) {
        let name = SearchExportPrefs.fileName(terms: searchTerms)
        let options = SearchExportPrefs.options
        // originals on other devices come back first (or nothing is exported)
        macFetchBeforeExport(window, ids) { [weak self] release in
        guard let self else { return release() }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.beginSheetModal(for: self.window) { [weak self] r in
            guard r == .OK, let url = panel.url, let self else { return release() }
            macRunProgress(self.window, title: L("export.running", ids.count), progress: {
                guard let p = Core.exportStatus(), p.total > 0 else { return nil }
                return L("settings.backup.progress", p.done, p.total, ActivityCenter.bytes(p.bytes))
            }, cancel: { Core.cancelExport() }, { defer { release() }; return try Core.exportMedia(ids, options: options, to: url) }) { [weak self] r in
                let more = r.skippedText
                macAlert(self?.window, more.isEmpty ? L("export.done") : L("export.doneIncomplete"), L("export.summary", r.posts, r.media, ActivityCenter.bytes(r.bytes)) + (more.isEmpty ? "" : "\n\n" + more))
            }
        }
        }
    }

    /// Title, subtitle and toolbar for what the content shows now.
    func refreshChrome() {
        let c = root.content
        // (the window's own title is for the Window menu: the page's stands in the bar)
        window.title = viewerOpen ? "" : c.titles.0
        let mode: ToolbarMode = viewerOpen ? .viewer : c.place == .browse ? .browse : .page
        toolbarMode = mode
        fitSearchWidth()
        // One toolbar for the life of the window: putting in a new toolbar per page rebuilt the
        // title bar and its glass, while toggling item.isHidden runs AppKit's implicit fade/scale
        // animation. Diffing items with removeItem/insertItem switches pages instantaneously.
        if window.toolbar?.identifier != "main" {
            let tb = NSToolbar(identifier: "main")
            tb.delegate = self
            tb.displayMode = .iconOnly
            tb.allowsUserCustomization = false
            window.toolbar = tb
        }
        if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
        window.titlebarSeparatorStyle = (viewerOpen || c.place == .browse) ? .none : .automatic
        if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
        if let tb = window.toolbar {
            let desired = desiredToolbarIdentifiers(mode)
            // An item taken out moments ago can still be in the toolbar's view until the next turn
            // of the run loop. Any change to the items before the view has caught up makes AppKit
            // remove that view a second time, which ends the app (NSRangeException,
            // "itemAccessoryViews"; seen with the search field's item, when two page switches come
            // in one turn). So no change is made while one lingers, and the removals are done
            // first, the insertions a turn later when they leave something behind.
            func lingering() -> Bool { !Set((tb.visibleItems ?? []).map(\.itemIdentifier)).isSubset(of: Set(tb.items.map(\.itemIdentifier))) }
            func later() -> Bool {
                guard toolbarRetries < 10 else { return false }
                toolbarRetries += 1
                DispatchQueue.main.async { [weak self] in self?.refreshChrome() }
                return true
            }
            if tb.items.map(\.itemIdentifier) == desired { toolbarRetries = 0 }
            else if lingering(), later() {}
            else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0
                    ctx.allowsImplicitAnimation = false
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    let keep = Set(desired)
                    for i in stride(from: tb.items.count - 1, through: 0, by: -1) {
                        if !keep.contains(tb.items[i].itemIdentifier) { tb.removeItem(at: i) }
                    }
                    if tb.items.map(\.itemIdentifier) != desired, lingering(), later() {
                        // (the insertions wait for the view)
                    } else {
                        for (i, id) in desired.enumerated() {
                            if i >= tb.items.count || tb.items[i].itemIdentifier != id {
                                tb.insertItem(withItemIdentifier: id, at: i)
                            }
                        }
                        toolbarRetries = 0
                    }
                    window.contentView?.superview?.layoutSubtreeIfNeeded()
                    CATransaction.commit()
                }
            }
        }
        updateToolbarStates()
        refreshBar()
    }

    /// The search field gets about a quarter of the window, so the toolbar's own items (title,
    /// zoom, 选择, More) always fit beside it, down to the narrowest window.
    /// The main window was once found 0 points wide (an invisible window, the app still running),
    /// which its minimum size does not prevent: that applies to resizing by hand, not to frames set
    /// in code or by the system. Such a frame goes back to the last good one, and what set it is
    /// written to the system log (Console: subsystem of the app, category "window") to find it.
    private func guardWindowSize() {
        guard window.isVisible, !window.isMiniaturized, !window.styleMask.contains(.fullScreen) else { return }
        let f = window.frame, min = window.minSize
        if f.width >= min.width - 1, f.height >= min.height - 1 { lastGoodFrame = f; return }
        let stack = Thread.callStackSymbols.prefix(40).joined(separator: "\n")
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "TwimShelf", category: "window")
            .error("main window shrank to \(NSStringFromRect(f), privacy: .public) (minimum \(NSStringFromSize(min), privacy: .public)); restoring. Set by:\n\(stack, privacy: .public)")
        let restore = lastGoodFrame ?? NSRect(origin: f.origin, size: NSSize(width: max(min.width, 1180), height: max(min.height, 820)))
        // after the change that is running now has finished (no frame change inside its notification)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window.frame.width < min.width - 1 || self.window.frame.height < min.height - 1 else { return }
            self.window.setFrame(restore, display: true)
        }
    }

    /// Keeps the toolbar search field proportional to the window width (no scroll/focus resize).
    private func fitSearchWidth() {
        let width = min(max(window.frame.width * 0.36, 180), 480).rounded()
        guard let item = searchToolbarItem, abs(item.preferredWidthForSearchField - width) > 0.5 else { return }
        item.preferredWidthForSearchField = width
    }

    /// (only what changed is set: every set redraws the item's glass)
    private func styleToggleItem(_ item: NSToolbarItem, on: Bool) {
        let style: NSToolbarItem.Style = on ? .prominent : .plain
        if item.style != style { item.style = style }
    }

    private func updateToolbarStates() {
        fitSearchWidth()
        guard let items = window.toolbar?.items else { return }
        for it in items {
            switch it.itemIdentifier {
            case ID.sortByAdded: styleToggleItem(it, on: LibraryPrefs.feedByAdded)
            case ID.reshuffle: if it.isEnabled == LibraryPrefs.feedByAdded { it.isEnabled = !LibraryPrefs.feedByAdded }
            default: break
            }
        }
    }

    /// 浏览's items, in their fixed order.
    private static let browseItems: [NSToolbarItem.Identifier] = [ID.search, ID.searchExport, ID.sortByAdded, ID.quickDownload, ID.reshuffle]

    private func desiredToolbarIdentifiers(_ mode: ToolbarMode) -> [NSToolbarItem.Identifier] {
        guard mode == .browse else { return [.sidebarTrackingSeparator] }
        // while a search is typed: 搜索 beside the field (what Return does)
        // (the same two items while typing and after: the toolbar never moves under the typing)
        let shown = tokenSearch.isActive ? [ID.search, ID.searchExport]
            // the clock stands apart (.space): beside the others it shares their glass, which turned
            // blue as a whole and then split. 随机 stays, disabled, so nothing moves under the pointer.
            : [ID.search, ID.sortByAdded, .space, ID.quickDownload, ID.reshuffle]
        return [.sidebarTrackingSeparator, .flexibleSpace] + shown
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        desiredToolbarIdentifiers(toolbarMode ?? .browse)
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, .flexibleSpace, .space] + Self.browseItems
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        func button(_ symbol: String, _ label: String, _ action: Selector) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.label = label
            item.toolTip = label
            item.target = self
            item.action = action
            return item
        }
        switch id {
        case ID.search:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.searchField = tokenSearch.field
            item.label = L("common.search")
            item.visibilityPriority = .high
            item.resignsFirstResponderWithCancel = true
            item.preferredWidthForSearchField = min(max(window.frame.width * 0.36, 180), 480).rounded()
            searchToolbarItem = item
            return item
        case ID.sortByAdded:
            let item = button("clock", L("feed.sortByAdded"), #selector(toggleSortByAdded))
            item.isBordered = true
            styleToggleItem(item, on: LibraryPrefs.feedByAdded)
            return item
        case ID.quickDownload:
            let item = button("arrow.down", L("search.download"), #selector(quickDownloadToolbarTapped(_:)))
            item.isBordered = true
            return item
        case ID.reshuffle:
            let item = button("shuffle", L("feed.reshuffle"), #selector(reshuffle))
            item.isBordered = true
            item.autovalidates = false
            item.isEnabled = !LibraryPrefs.feedByAdded
            return item
        case ID.searchExport:
            let item = button("square.and.arrow.up", L("search.export"), #selector(searchExportToolbarTapped(_:)))
            item.isBordered = true
            return item
        default: return nil
        }
    }

    /// Back: a folder to all folders.
    @objc private func goBack() {
        if root.content.place.folderName != nil { root.go(.allFolders) }
    }
    @objc private func toggleSortByAdded() { tokenSearch.closeList(); feed.setByAdded(!LibraryPrefs.feedByAdded) }

    @objc private func reshuffle() { feed.reshuffle() }
    @objc private func quickDownloadToolbarTapped(_ sender: Any?) { tokenSearch.closeList(); showQuickDownload(from: sender as? NSToolbarItem ?? toolbarItem(ID.quickDownload)) }
    @objc private func searchExportToolbarTapped(_ sender: Any?) { tokenSearch.closeList(); showSearchExport(from: sender as? NSToolbarItem ?? toolbarItem(ID.searchExport)) }
    @MainActor @objc func openSettings() { withWindow { [weak self] in self?.settings.open() } }
    @objc private func zoomInMenu() { page?.zoomIn() }
    @objc private func zoomOutMenu() { page?.zoomOut() }
    @objc private func newFolder() { MacFolderActions.create(in: window) { [weak self] n in self?.root.go(.folder(n)) } }
    @objc private func goBrowse() { root.go(.browse) }
    @objc private func goFolders() { root.go(.allFolders) }
    @objc private func goPhotos() { root.go(.photos) }
    @objc private func goVideos() { root.go(.videos) }

    // MARK: Menu

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let app = NSMenu()
        app.addItem(withTitle: L("menu.about"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(withTitle: L("menu.welcome"), action: #selector(showWelcome), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: L("menu.manage"), action: #selector(openSettings), keyEquivalent: ",")
        app.addItem(.separator())
        app.addItem(withTitle: L("menu.hide"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: L("menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app

        let fileItem = NSMenuItem(); main.addItem(fileItem)
        let file = NSMenu(title: L("menu.file"))
        file.addItem(withTitle: L("common.newFolderEllipsis"), action: #selector(newFolder), keyEquivalent: "N")
        file.addItem(.separator())
        file.addItem(withTitle: L("menu.closeWindow"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file

        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: L("menu.edit"))
        edit.addItem(withTitle: L("common.undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: L("menu.redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: L("menu.cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L("menu.copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L("menu.paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L("grid.selectAll"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: L("menu.view"))
        view.addItem(withTitle: L("grid.zoomIn"), action: #selector(zoomInMenu), keyEquivalent: "+")
        view.addItem(withTitle: L("grid.zoomOut"), action: #selector(zoomOutMenu), keyEquivalent: "-")
        view.addItem(.separator())
        view.addItem(withTitle: L("feed.reshuffle"), action: #selector(reshuffle), keyEquivalent: "r")
        view.addItem(.separator())
        view.addItem(withTitle: L("menu.fullScreen"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f").keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = view

        let goItem = NSMenuItem(); main.addItem(goItem)
        let go = NSMenu(title: L("menu.go"))
        go.addItem(withTitle: L("place.browse"), action: #selector(goBrowse), keyEquivalent: "1")
        go.addItem(withTitle: L("place.folders"), action: #selector(goFolders), keyEquivalent: "2")
        go.addItem(withTitle: L("place.photos"), action: #selector(goPhotos), keyEquivalent: "3")
        go.addItem(withTitle: L("place.videos"), action: #selector(goVideos), keyEquivalent: "4")
        goItem.submenu = go

        let winItem = NSMenuItem(); main.addItem(winItem)
        let win = NSMenu(title: L("menu.window"))
        win.addItem(withTitle: L("menu.minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        win.addItem(withTitle: L("grid.zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winItem.submenu = win
        NSApp.windowsMenu = win
        NSApp.mainMenu = main
    }

    @MainActor @objc private func showWelcome() {
        withWindow { [weak self] in MacWelcomeController.shared.show(relativeTo: self?.window) }
    }

    /// The items this object answers itself (the rest belong to the window in front).
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if withoutWindow != nil, ![#selector(openSettings), #selector(showWelcome), #selector(quickDownloadFromDock)].contains(item.action) { return false }
        switch item.action {
        case #selector(zoomInMenu): return page?.canZoomIn ?? false
        case #selector(zoomOutMenu): return page?.canZoomOut ?? false
        case #selector(reshuffle): return root.content.place == .browse && !LibraryPrefs.feedByAdded
        default: return true
        }
    }
}
