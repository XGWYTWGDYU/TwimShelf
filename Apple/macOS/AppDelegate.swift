import AppKit
import SwiftUI
import os

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSToolbarDelegate, NSSearchFieldDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    var window: NSWindow!
    private let feed = MacFeedViewController()
    private lazy var main = MacSettingsWindowController()
    /// The search, the same as on iOS: capsules for conditions and text, and an × to end it.
    private let tokenSearch = MacTokenSearch()
    private var searchTerms: [String] = []
    /// The window's content: the sidebar, and 浏览 or a collection beside it.
    private lazy var root = MacRootViewController(feed: feed)

    /// 开机自启's launch: the library opens and works, the window waits until TwimShelf is opened.
    private var startHidden = false
    /// The window was closed with 开机自启 on: the app lock asks again before it shows.
    private var lockWhenShown = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        startHidden = LoginItem.launchedByLogin() && LoginItem.isOn
    }

    /// A downloaded update waiting beside the app goes in place as it quits.
    @MainActor func applicationWillTerminate(_ notification: Notification) { MacUpdate.applyOnQuit() }

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        LibraryPrefs.removeRetired()
        if startHidden {
            NSApp.setActivationPolicy(.accessory)
            lockWhenShown = AppLock.enabled
            startOpening()
            return
        }
        // with the app lock on, nothing opens (library, menus, windows) until it is passed
        if AppLock.enabled { showLock() } else { startOpening() }
    }

    /// Opened again (Finder, Launchpad, the Dock) while the window is closed: back in the Dock, the
    /// window shown (after the app lock, when it is on).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { if libraryReady, !(window?.isVisible ?? false) { bringBack() } }
        return true
    }

    @MainActor private func bringBack() {
        if lockWhenShown {
            AppLock.authenticate { [weak self] outcome in
                switch outcome {
                case .passed, .unavailable: self?.lockWhenShown = false; self?.showWindowAgain()
                case .stayed: break
                }
            }
        } else { showWindowAgain() }
    }

    @MainActor private func showWindowAgain() {
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// The main window closed: with 开机自启 on TwimShelf goes on without it, out of the Dock.
    @MainActor private func mainWindowClosed() {
        guard LoginItem.isOn else { return }
        lockWhenShown = AppLock.enabled
        NSApp.setActivationPolicy(.accessory)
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
        // kept when closed: 开机自启 shows it again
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
        // the viewer covers the whole window, the sidebar too
        feed.viewerHost = { [weak self] in self?.root.view ?? NSView() }
        feed.responderAfterViewer = { [weak self] in self?.root.content.page?.grid }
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
            MainActor.assumeIsolated { self?.root.go(.browse) }
        }
        root.content.onChange = { [weak self] in self?.refreshChrome() }
        root.onViewerChanged = { [weak self] open in
            guard let self else { return }
            self.viewerOpen = open
            self.refreshChrome()
        }
        // settings live in the sidebar (设置); ⌘, and the toolbar button go there and back
        root.content.settingsPanel = main.panel
        main.onEmbed = { [weak self] open in
            guard let self else { return }
            self.main.embeddedOpen = open
            if open { self.root.go(.settings) } else if self.root.content.place == .settings { self.root.go(.browse) }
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
        if let dmg = ProcessInfo.processInfo.environment["TL_FAKE_UPDATE_DMG"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                MacUpdate.debugFakeUpdate(dmg: dmg, auto: ProcessInfo.processInfo.environment["TL_FAKE_UPDATE_AUTO"] != nil, window: self?.window)
            }
        }
        #endif

        #if DEBUG
        if let out = ProcessInfo.processInfo.environment["TL_FILTER_TEST"], ProcessInfo.processInfo.environment["TL_LIBRARY_DIR"] != nil { runFeedFilterTest(out) }
        if let out = ProcessInfo.processInfo.environment["TL_RESIZE_TEST"] { runResizeBenchmark(out) }
        // a search first (typed as in the field: "贴文 猫"): the benchmarks then run over its results
        if let q = ProcessInfo.processInfo.environment["TL_SEARCH"] { let r = TokenQuery.split(q + " ", existing: []); tokenSearch.search(keys: TokenQuery.keys(r?.keys ?? [], text: r?.rest ?? q), replacing: true) }
        if let out = ProcessInfo.processInfo.environment["TL_SCROLL_TEST"] { runScrollBenchmark(out) }
        if let out = ProcessInfo.processInfo.environment["TL_RENDER_CARD"] { renderCard(out) }
        if let out = ProcessInfo.processInfo.environment["TL_PANE_TEST"] { runPaneBenchmark(out) }
        if let out = ProcessInfo.processInfo.environment["TL_PANEL_TEST"] { runPanelTest(out) }
        if let dir = ProcessInfo.processInfo.environment["TL_UI_TOUR"] { runUITour(dir) }
        if let out = ProcessInfo.processInfo.environment["TL_GRID_BENCH"] { runGridBench(out) }
        if let base = ProcessInfo.processInfo.environment["TL_EXTERNAL_TEST"] { runExternalTest(base) }
        if let out = ProcessInfo.processInfo.environment["TL_VIEWER_SNAP"] { snapViewer(out) }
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
                let open = {
                    self.main.setPanel(open: true, animated: false)
                    self.main.panel.popToRoot()
                    self.main.panel.push(MacSettingsPages.browserExtension(autoCheckUpdate: true), title: L("ext.title"))
                }
                if self.lockWhenShown {
                    AppLock.authenticate { [weak self] outcome in
                        switch outcome {
                        case .passed, .unavailable:
                            self?.lockWhenShown = false
                            self?.showWindowAgain()
                            open()
                        case .stayed: break
                        }
                    }
                } else {
                    self.showWindowAgain()
                    open()
                }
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
                self?.feed.showMessage(L("mac.lastRunAbnormal"))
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

    /// Closing the last window quits, unless 开机自启 keeps TwimShelf running in the background.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !LoginItem.isOn }

    /// 下载帖子 in the Dock's menu: back to 浏览, and the quick download card.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard libraryReady else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: L("shortcut.downloadPosts"), action: #selector(quickDownloadFromDock), keyEquivalent: "").target = self
        return menu
    }

    @objc private func quickDownloadFromDock() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        main.setPanel(open: false, animated: false)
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
    @MainActor private func runFeedFilterTest(_ out: String) {
        Task {
            var log: [String] = []
            func waitForFeed() async -> Bool {
                for _ in 0..<200 {
                    if feed.resultsAreCurrent { return true }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                return false
            }
            guard let seed = ProcessInfo.processInfo.environment["TL_FILTER_SEED"] else { return }
            _ = try? await Task.detached { try Core.importLooseDir(URL(fileURLWithPath: seed), folder: "test-folder", consume: false) }.value
            feed.reload()
            _ = await waitForFeed()
            let filters: [(String, FeedFilter)] = [
                ("folder", FeedFilter(folder: "test-folder")),
                ("photos", FeedFilter(kind: .photo)),
                ("loose", FeedFilter(looseOnly: true)),
                ("recent", FeedFilter(recentOnly: true)),
                ("author", FeedFilter(author: "test-author")),
                ("review", FeedFilter(review: .unreviewed)),
            ]
            for (name, filter) in filters {
                feed.showFromFolders(filter, title: name)
                let ready = await waitForFeed()
                log.append("\(name): \(ready && feed.debugSections == 1 ? "PASS" : "FAIL") sections=\(feed.debugSections)")
                feed.reload(keepPosition: true)
                _ = await waitForFeed()
                log.append("\(name) incremental: \(feed.debugSections == 1 ? "PASS" : "FAIL")")
            }
            feed.showFromFolders(FeedFilter(), title: "browse")
            _ = await waitForFeed()
            log.append("unfiltered browse: \(feed.debugSections == 1 ? "PASS" : "FAIL")")
            try? log.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    /// Renders one card with a very long synthetic text off-screen to a PNG (layout check).
    private func renderCard(_ out: String) {
        let longText = String(repeating: "这是一段非常长的测试正文，用来检查卡片在帖子内容过长时标签是否还能正常显示。", count: 12)
        let item = FeedItem(mediaId: "test", postId: "p", ordinal: 0, kind: .photo, path: "/nonexistent.jpg", text: longText,
                            authorName: "测试作者", screenName: "tester", url: "https://x.com/tester/status/9990001",
                            tags: [TagView(label: "白墙", origin: 2, models: ["m"]), TagView(label: "收藏", origin: 1), TagView(label: "认可", origin: 3)])
        let card = FeedCard()
        card.loadView()
        let w: CGFloat = 320
        card.view.frame = NSRect(x: 0, y: 0, width: w, height: MacCardLayout(item: item, width: w).height)
        card.configure([item])
        card.view.layoutSubtreeIfNeeded()
        guard let rep = card.view.bitmapImageRepForCachingDisplay(in: card.view.bounds) else { return }
        card.view.cacheDisplay(in: card.view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
    }

    /// This process's physical footprint (what Activity Monitor calls Memory), for the benchmarks.
    static func debugFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Scrolls the feed in 240 steps of 60 pt (≈ fast trackpad scrolling), forcing layout +
    /// display each step, then shuffles; records per-step times.
    /// Scrolls like a fast fling (TL_SCROLL_STEP points per frame, default 60) and records the
    /// time per frame, visible cards still without a picture (what looks like flicker) and how
    /// often the inline video was swapped.
    private func runScrollBenchmark(_ out: String) {
        let step = CGFloat(Double(ProcessInfo.processInfo.environment["TL_SCROLL_STEP"] ?? "") ?? 60)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [self] in
            guard let scroll = feed.view.subviews.compactMap({ $0 as? NSScrollView }).first else { return }
            var times: [Double] = []
            var gaps: [Double] = []
            var blank = 0, i = 0, turned = 0
            let searching = ProcessInfo.processInfo.environment["TL_SEARCH"] != nil
            var last = CACurrentMediaTime()
            var scrollT = 0.0, layoutT = 0.0, displayT = 0.0
            // main-thread time outside the scroll step (CA commits, image completions…): from
            // the end of a wait to the start of the next wait, minus the step itself
            var busyBetween = 0.0, wake = CACurrentMediaTime(), stepTime = 0.0
            let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, act in
                let now = CACurrentMediaTime()
                if act == .afterWaiting { wake = now } else { busyBetween += max(0, now - wake - stepTime); stepTime = 0 }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
            let swaps0 = feed.debugInlineSwaps
            // one step per timer tick (≈120 Hz), so image completions on the main queue run in between, as in real scrolling
            Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { [self] timer in
                MainActor.assumeIsolated {
                    let t = CACurrentMediaTime()
                    gaps.append((t - last) * 1000); last = t
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(i) * step))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    let t1 = CACurrentMediaTime()
                    window.contentView?.layoutSubtreeIfNeeded()
                    let t2 = CACurrentMediaTime()
                    window.displayIfNeeded()
                    scrollT += t1 - t; layoutT += t2 - t1; displayT += CACurrentMediaTime() - t2
                    stepTime += CACurrentMediaTime() - t
                    times.append((CACurrentMediaTime() - t) * 1000)
                    if i > 0 { blank += feed.debugBlankCards() }
                    // over a search: the pages of the cards turned as well, every few frames
                    if searching, i % 6 == 3 { turned += feed.debugTurnPages() }
                    i += 1
                    guard i == 240 else { return }
                    timer.invalidate()
                    let s = times.sorted(), g = gaps.dropFirst().sorted()
                    let lat = MacMediaLoader.shared.debugLatency.sorted()
                    let report = String(format: "step=%.0f frames=%d work avg=%.2fms p95=%.2fms max=%.2fms | frame gap p95=%.1fms max=%.1fms gaps>17ms=%d | blankCardsPerFrame=%.2f inlineSwaps=%d decodes=%d done=%d latency p50=%.0fms p95=%.0fms",
                                        step, times.count, times.reduce(0, +) / Double(times.count), s[228], s.last!,
                                        g[g.count * 95 / 100], g.last ?? 0, g.filter { $0 > 17 }.count,
                                        Double(blank) / 239, feed.debugInlineSwaps - swaps0, MacMediaLoader.shared.debugRequests, lat.count,
                                        lat.isEmpty ? 0 : lat[lat.count / 2] * 1000, lat.isEmpty ? 0 : lat[lat.count * 95 / 100] * 1000)
                    let split = String(format: " | per frame: scroll %.2fms layout %.2fms display %.2fms images %.2fms; cards filled %d, %.2fms each; between frames %.2fms",
                                       scrollT * 1000 / 240, layoutT * 1000 / 240, displayT * 1000 / 240, MacMediaLoader.shared.debugFinishTime * 1000 / 240, feed.debugConfigures,
                                       feed.debugConfigureTime * 1000 / Double(max(feed.debugConfigures, 1)), busyBetween * 1000 / 240)
                    let extra = searching ? String(format: " | search results %d, pages turned %d, footprint %.0f MB", self.feed.resultMediaIds.count, turned, Double(Self.debugFootprint()) / 1_048_576) : ""
                    try? (report + split + extra).write(toFile: out, atomically: true, encoding: .utf8)
                    NSApp.terminate(nil)
                }
            }
        }
    }

    /// Steps the window through 120 sizes, forcing a full layout + display each time, and records timings.
    /// Opens the management window and switches through every tab twice, timing each switch
    /// (layout + display), with TL_TAG_SEED tags seeded first.
    /// What is really on screen for this window (toolbar and title bar included).
    static func windowSnapshot(_ w: NSWindow, to url: URL) {
        // the frame view (content's superview) also draws the title bar and the toolbar
        guard let v = w.contentView?.superview ?? w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// Opens the first post with several media in the viewer and turns `steps` pages.
    private func debugOpenMixed(steps: Int) {
        root.go(.browse)
        let items = (try? Core.feed(FeedRequest())) ?? []
        guard let post = Dictionary(grouping: items, by: \.postId).first(where: { $0.value.count > 2 })?.value.sorted(by: { $0.ordinal < $1.ordinal }) else { return }
        feed.openMedia(post[0], in: post)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard let v = Self.firstView(MacPhotoView.self, in: self.window.contentView!) else { return }
            for _ in 0..<steps { v.goNext() }
        }
    }

    /// The viewer under a storm of trackpad swipes (TL_VIEWER_STRESS = report file): quick and
    /// slow ones, flicks with momentum, swipes that catch the strip mid-way, past both ends, and
    /// arrow keys between them, over every media of the library (TL_TOUR_POSTS imported first).
    /// After each step the window must still be on screen with the viewer in it, the strip
    /// settled on a page; the first failure is reported, then the app quits.
    private func runViewerStress(_ out: String) {
        if let posts = ProcessInfo.processInfo.environment["TL_TOUR_POSTS"] {
            _ = try? Core.importLegacyDirectory(URL(fileURLWithPath: posts))
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
        let rounds = Int(ProcessInfo.processInfo.environment["TL_VIEWER_STRESS_ROUNDS"] ?? "") ?? 300
        var log: [String] = []
        var rng = SystemRandomNumberGenerator()
        // large imports finish in the background: wait until the library stops growing
        func settledItems(_ last: Int = -1, _ done: @escaping ([FeedItem]) -> Void) {
            let now = (try? Core.feed(FeedRequest())) ?? []
            if now.count == last { return done(now) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { settledItems(now.count, done) }
        }
        settledItems { [self] all in
            let items = all.sorted { ($0.postId, $0.ordinal) < ($1.postId, $1.ordinal) }
            guard let first = items.first else { try? "no media".write(toFile: out, atomically: true, encoding: .utf8); NSApp.terminate(nil); return }
            feed.openMedia(first, in: items)
            log.append("media=\(items.count) videos=\(items.filter { $0.kind == .video }.count)")
            var failures = 0
            func check(_ step: Int, _ what: String, settled: Bool = false) {
                guard let w = window, let content = w.contentView else { failures += 1; log.append("\(step) \(what): NO WINDOW"); return }
                let v = Self.firstView(MacPhotoView.self, in: content)
                var problems: [String] = []
                if !w.isVisible { problems.append("window not visible") }
                if w.alphaValue < 0.99 { problems.append("window alpha \(w.alphaValue)") }
                if NSApp.windows.first(where: { $0.isVisible && $0 === w }) == nil { problems.append("window not in app's visible windows") }
                if let s = w.screen, !s.frame.intersects(w.frame) { problems.append("window off screen \(w.frame)") }
                if v == nil { problems.append("viewer gone") }
                if let v, v.alphaValue < 0.99 { problems.append("viewer alpha \(v.alphaValue)") }
                if let v, v.isHiddenOrHasHiddenAncestor { problems.append("viewer hidden") }
                if let v, v.debugPageCount == 0 || v.debugPageCount > 3 { problems.append("pages \(v.debugPageCount)") }
                // after a pause the strip rests on a page (no swipe holds it)
                if settled, let v, abs(v.debugOffset) > 0.5 { problems.append("strip left between pages at \(Int(v.debugOffset))") }
                if !problems.isEmpty { failures += 1; log.append("\(step) \(what): " + problems.joined(separator: ", ")) }
            }
            func step(_ i: Int) {
                guard i < rounds, failures < 5 else {
                    if let v = Self.firstView(MacPhotoView.self, in: self.window.contentView!) { log.append("end index=\(v.index) offset=\(Int(v.debugOffset)) pages=\(v.debugPageCount)") }
                    log.append("rounds=\(min(i, rounds)) failures=\(failures)")
                    try? log.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
                    NSApp.terminate(nil); return
                }
                guard let v = Self.firstView(MacPhotoView.self, in: self.window.contentView!) else { check(i, "lookup"); return step(rounds) }
                let kind = Int.random(in: 0..<10, using: &rng)
                let sign: CGFloat = Bool.random(using: &rng) ? 1 : -1
                var what = ""
                switch kind {
                case 0...4: what = "swipe"; _ = v.debugSwipe(dx: sign * CGFloat.random(in: 120...900, using: &rng), steps: Int.random(in: 2...10, using: &rng), end: true, momentum: Int.random(in: 0...12, using: &rng))
                case 5: what = "tiny"; _ = v.debugSwipe(dx: sign * CGFloat.random(in: 5...60, using: &rng), steps: 2, end: true)
                case 6: what = "vertical"; _ = v.debugSwipe(dx: 0, dy: sign * 300, steps: 5, end: true, momentum: 5)
                case 7: what = "key"; v.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: self.window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: sign > 0 ? 124 : 123)!)
                case 8: what = "held"; _ = v.debugSwipe(dx: sign * 400, steps: 6, end: false); _ = v.debugSwipe(dx: -sign * 200, steps: 3, end: true)
                default: what = "flick"; _ = v.debugSwipe(dx: sign * 1600, steps: 3, end: true, momentum: 20)
                }
                // sometimes the next one comes while the strip still moves
                let wait = Bool.random(using: &rng) ? Double.random(in: 0.01...0.12, using: &rng) : Double.random(in: 0.7...0.9, using: &rng)
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { check(i, what, settled: wait > 0.65); step(i + 1) }
            }
            // a quick short flick released as a real trackpad releases (the last event moves
            // nothing) must still turn the page: its speed counts, not where the strip stands
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                check(-1, "open")
                guard let v = Self.firstView(MacPhotoView.self, in: self.window.contentView!) else { return step(0) }
                let before = v.index
                _ = v.debugSwipe(dx: 150, steps: 3, end: false)
                _ = v.debugSwipe(dx: 0, steps: 1, end: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    let ok = v.index == before + 1 && abs(v.debugOffset) < 0.5
                    if !ok { failures += 1 }
                    log.append("short flick released with no movement: index \(before) -> \(v.index) offset \(Int(v.debugOffset)) \(ok ? "OK" : "FAILED")")
                    step(0)
                }
            }
        }
    }

    static func firstView<T: NSView>(_ t: T.Type, in v: NSView) -> T? {
        if let m = v as? T { return m }
        for s in v.subviews { if let m = firstView(t, in: s) { return m } }
        return nil
    }

    /// External models end to end against a mock server (TL_EXTERNAL_TEST = its base URL):
    /// cloud (Grok-style, key + model), local (URL only), a wrong key, prompt sets, and a real
    /// auto-tagging run with the external model as the default. Writes external.txt to TL_UI_TOUR.
    private func runExternalTest(_ base: String) {
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TL_UI_TOUR"] ?? NSTemporaryDirectory()).appendingPathComponent("external.txt")
        if let seed = ProcessInfo.processInfo.environment["TL_TOUR_SEED"] { _ = try? Core.importLooseDir(URL(fileURLWithPath: seed), folder: nil, consume: false) }
        Task { @MainActor in
            var log: [String] = []
            var grok = ExternalModel.new(); grok.name = "Grok"; grok.url = base + "/v1"; grok.model = "grok-2-vision-1212"
            ExternalModels.save(grok); grok.apiKey = "xai-TESTKEY123"
            var local = ExternalModel.new(); local.url = base + "/local"
            ExternalModels.save(local)
            ModelPrompts.save(AIEngine.Prompt(prompt: "PROMPT-SET-B：给出标签"), forModel: grok.id)
            log.append("models: \(ModelStore.shared.taggerIds.filter(ExternalModels.isExternal).map { ModelStore.shared.displayName($0) })")
            do { log.append("grok test: \(try await ExternalAI.test(grok))") } catch { log.append("grok test FAILED: \(error.localizedDescription)") }
            do { log.append("local test: \(try await ExternalAI.test(local))") } catch { log.append("local test FAILED: \(error.localizedDescription)") }
            var bad = grok; bad.id = "ext:bad"; ExternalModels.save(bad); bad.apiKey = "wrong"
            do { _ = try await ExternalAI.test(bad); log.append("wrong key: unexpectedly OK") } catch { log.append("wrong key error: \(error.localizedDescription)") }
            ExternalModels.remove(bad.id)
            // a real run: grok is the default, auto-tag the (synthetic) library
            ModelStore.shared.activeTaggerId = grok.id
            ModelStore.shared.autoTag = true
            AutoTagger.shared.startIfEnabled()
            for _ in 0..<60 { try? await Task.sleep(nanoseconds: 250_000_000); if AutoTagger.shared.counts.done == AutoTagger.shared.counts.total, !AutoTagger.shared.running { break } }
            let items = (try? Core.feed(FeedRequest())) ?? []
            log.append("auto-tag: analysed \(AutoTagger.shared.counts.done)/\(AutoTagger.shared.counts.total), error: \(AutoTagger.shared.lastError ?? "none")")
            log.append("tags of first media: \(items.first.map { Core.mediaTags($0.mediaId) } ?? [])")
            // retag one media with the local model (as the long-press menu does)
            if let it = items.first {
                AutoTagger.shared.retag([Core.MediaRef(mediaId: it.mediaId, path: it.path, kind: it.kind.rawValue, text: it.text)], model: local.id, replaceOld: false)
                for _ in 0..<40 { try? await Task.sleep(nanoseconds: 250_000_000); if !AutoTagger.shared.running { break } }
                log.append("after local retag: \(Core.mediaTags(it.mediaId))")
            }
            try? log.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    static func allLabels(in v: NSView) -> [NSTextField] {
        (v as? NSTextField).map { [$0] } ?? [] + v.subviews.flatMap { allLabels(in: $0) }
    }

    /// The folder grid under load (TL_GRID_BENCH = report file): TL_TOUR_SEED is imported into a
    /// folder (first launch), the grid opens, and the benchmark scrolls and zooms fast; again
    /// after TL_GRID_BENCH_WAIT seconds (the disk cache warmed up), then the app quits.
    private func runGridBench(_ out: String) {
        let url = URL(fileURLWithPath: out)
        let env = ProcessInfo.processInfo.environment
        if let seed = env["TL_TOUR_SEED"], Core.folders().first(where: { $0.name == "压力测试" }) == nil {
            _ = try? Core.importLooseDir(URL(fileURLWithPath: seed), folder: "压力测试", consume: false)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
        UserDefaults.standard.set(1, forKey: "mac.grid.level")    // every run starts at the middle level
        let wait = Double(env["TL_GRID_BENCH_WAIT"] ?? "") ?? 0
        let label = env["TL_GRID_BENCH_LABEL"] ?? "run"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
            root.go(.allFolders)
            root.go(.folder("压力测试"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                guard let g = root.content.page?.grid else { try? "no grid".write(to: url, atomically: true, encoding: .utf8); NSApp.terminate(nil); return }
                g.debugBench(out: url, label: "\(label) (\(g.tiles.count) tiles, \(g.columns) columns, \(Int(g.bounds.width))×\(Int(g.bounds.height)) pt)") {
                    guard wait > 0 else { NSApp.terminate(nil); return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                        g.debugBench(out: url, label: "\(label) after \(Int(wait)) s (disk cache warmed)") { NSApp.terminate(nil) }
                    }
                }
            }
        }
    }

    /// The window a tour step wants pictured (a settings page, a popover), when not the main one.
    private var tourSnap: NSWindow?

    private func runUITour(_ dir: String) {
        let d = URL(fileURLWithPath: dir)
        var log: [String] = []
        // TL_TOUR_SEED: a folder of synthetic photos, imported as loose media into a folder first
        if let seed = ProcessInfo.processInfo.environment["TL_TOUR_SEED"] {
            _ = try? Core.importLooseDir(URL(fileURLWithPath: seed), folder: "测试文件夹", consume: false)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
        // TL_TOUR_POSTS: a folder of legacy post folders (pictures + 推文内容.txt), imported as posts
        if let posts = ProcessInfo.processInfo.environment["TL_TOUR_POSTS"] {
            _ = try? Core.importLegacyDirectory(URL(fileURLWithPath: posts))
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
        var steps: [(String, () -> Void)] = [
            ("C1-card-pages", {
                self.main.setPanel(open: false, animated: false)
                var f = self.window.frame; f.size.width = 760; self.window.setFrame(f, display: true)
                self.root.go(.browse)
                self.feed.debugCardPages { log.append("narrow: \($0)") }
            }),
            ("C2-card-pages-wide", {
                var f = self.window.frame; f.size.width = 1500; self.window.setFrame(f, display: true)
                self.feed.debugCardPages { log.append("wide: \($0)") }
            }),
            ("M1-settings", { self.main.setPanel(open: true, animated: false); self.tourSnap = self.main.window }),
            ("M2-models", {
                var e = ExternalModel.new(); e.name = "Grok"; e.url = "https://api.x.ai/v1"; e.model = "grok-2-vision"; ExternalModels.save(e)
                var l = ExternalModel.new(); l.url = "http://127.0.0.1:11434"; ExternalModels.save(l)
                self.main.panel.push(MacSettingsPages.models(), title: "AI 模型"); self.tourSnap = self.main.window }),
            ("M2b-models-external", {
                if let sc = Self.firstView(NSScrollView.self, in: self.main.panel.view), let doc = sc.documentView {
                    let target = Self.allLabels(in: doc).first { $0.stringValue == "外部模型" }
                    if let t = target { doc.scroll(NSPoint(x: 0, y: max(0, t.convert(t.bounds, to: doc).minY - 20))) }
                }
                self.tourSnap = self.main.window }),
            ("M2c-models-open", {
                self.main.panel.pop()
                ModelsModel.debugOpenAll = true
                ExternalModels.save(ExternalModel(id: "tour", name: "测试模型", url: "http://127.0.0.1:9/v1", model: "demo"))
                self.main.panel.push(MacSettingsPages.models(), title: "AI 模型"); self.tourSnap = self.main.window }),
            ("M2d-model-hub", { self.main.panel.pop(); MainActor.assumeIsolated { self.main.panel.push(MacSettingsPages.modelHub(), title: L("hub.title")) }; self.tourSnap = self.main.window }),
            ("M2e-model-hub-repo", { self.main.panel.pop(); self.main.panel.push(MacSettingsPages.modelHubRepo("EZCon/Huihui-Qwen3-VL-4B-Instruct-abliterated-4bit-mlx"), title: "Qwen3-VL 4B"); self.tourSnap = self.main.window }),
            ("M2f-model-hub-search", { self.main.panel.pop(); ModelHubModel.debugQuery = "qwen2.5-vl"; MainActor.assumeIsolated { self.main.panel.push(MacSettingsPages.modelHub(), title: L("hub.title")) }; self.tourSnap = self.main.window }),
            ("A1-about", { self.main.panel.pop(); self.main.panel.push(MacSettingsPages.about(), title: L("settings.about")); self.tourSnap = self.main.window }),
            ("A2-about-extras", { LibraryPrefs.aboutExtras = true; self.main.panel.pop(); self.main.panel.push(MacSettingsPages.about(), title: L("settings.about")); self.tourSnap = self.main.window }),
            ("A3-settings-end", {
                LibraryPrefs.aboutExtras = false; self.main.panel.pop()
                if let sc = Self.firstView(NSScrollView.self, in: self.main.panel.view), let doc = sc.documentView {
                    doc.scroll(NSPoint(x: 0, y: doc.isFlipped ? doc.frame.height : 0))
                }
                self.tourSnap = self.main.window }),
            ("M3-trash-from-folders", { self.main.panel.pop(); self.root.go(.allFolders); self.root.go(.trash); self.tourSnap = self.main.window }),
            ("M4-feed-highlight", {
                self.main.setPanel(open: false, animated: false); self.root.go(.browse); self.feed.showFromFolders(FeedFilter(), title: "")
                if let items = try? Core.feed(FeedRequest()) { for (i, it) in items.enumerated() { try? Core.addTag(i % 2 == 0 ? "灰猫" : "白墙", to: it.mediaId, ai: i % 3 == 0) } }
                self.tokenSearch.debugType("猫 ") }),
            ("M5-search-list", { self.tokenSearch.debugType("灰"); self.tourSnap = self.tokenSearch.debugPopoverWindow }),
            ("M6-tag-picker", { self.window.makeFirstResponder(nil); self.tourSnap = self.feed.debugShowTagPicker() }),
            // from a folder's grid to the 文件夹 page: no glass may linger on it (pictures taken right after the switch)
            ("0a0-glass-switch", {
                self.root.go(.folder("测试文件夹"))
                // (the switch happens 6 s in, so a screen recording can watch it)
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.root.go(.allFolders) }
            }),
            ("0a-folders-overview", { self.root.go(.allFolders) }),
            ("0b-folder-grid", {
                self.root.go(.folder("测试文件夹"))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard let g = self.root.content.page?.grid else { return log.append("grid: none") }
                    log.append("grid: tiles=\(g.tiles.count) columns=\(g.columns) tile0=\(g.debugTileFrame(0).map { "\($0)" } ?? "-") tile\(g.columns)=\(g.debugTileFrame(g.columns).map { "\($0)" } ?? "-")")
                }
            }),
            ("0b2-grid-mid-pinch", {
                guard let g = self.root.content.page?.grid else { return }
                g.debugPinch(at: CGPoint(x: 200, y: 150), scales: (1...30).map { 1 - 0.012 * CGFloat($0) })
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { log.append("mid pinch: \(g.debugInfo)") }
            }),
            ("0b3-grid-settled", {
                guard let g = self.root.content.page?.grid else { return }
                g.debugRelease()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { log.append("settled: \(g.debugInfo)") }
            }),
            ("0b3a-grid-zoom-in", {
                guard let g = self.root.content.page?.grid else { return }
                g.debugPinch(at: CGPoint(x: 300, y: 200), scales: (1...40).map { 1 + 0.02 * CGFloat($0) })
            }),
            ("0b3b-grid-zoom-in-settled", { self.root.content.page?.grid.debugRelease() }),
            ("0b3d-grid-scrolled", { self.root.content.page?.grid.debugScrollBy(420) }),
            // a folder scrolled so tiles pass under the toolbar (the blur band across the top)
            ("0h-grid-under-toolbar", {
                self.root.go(.folder("测试文件夹"))
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.root.content.page?.grid.debugScrollBy(520) }
            }),
            ("0b3c-grid-delete", {
                guard let p = self.root.content.page, let id = p.grid.tiles.dropFirst(2).first?.item.mediaId else { return }
                _ = try? Core.trash(media: [id])
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
            }),
            ("0b4-grid-select", { self.root.content.page?.setSelecting(true); self.root.content.page?.grid.selectAll(true) }),
            ("0b5-folders-back", { self.root.content.page?.setSelecting(false); self.root.go(.allFolders) }),
            ("0c0-search-click", {
                self.root.go(.browse)
                let f = self.tokenSearch.field
                let p = f.convert(NSPoint(x: 40, y: f.bounds.midY), to: nil)
                func ev(_ t: NSEvent.EventType) -> NSEvent? { NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: self.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) }
                // the release is queued first, so the field's click tracking ends as with a real click
                if let up = ev(.leftMouseUp) { NSApp.postEvent(up, atStart: false) }
                if let down = ev(.leftMouseDown) { self.window.sendEvent(down) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.tourSnap = self.tokenSearch.debugPopoverWindow; log.append("popover after click: \(self.tokenSearch.debugPopoverWindow?.isVisible == true) \(self.tokenSearch.debugSuggestions)") }
            }),
            ("0c1-search-click-away", {
                // a real click in the content, through the event queue: the list must close
                func click(_ p: NSPoint) {
                    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: self.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(e, atStart: false) }
                    }
                }
                let before = self.tokenSearch.debugPopoverWindow?.isVisible == true
                click(NSPoint(x: self.window.frame.width / 2, y: 200))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let afterAway = self.tokenSearch.debugPopoverWindow?.isVisible == true
                    // open it again with a click in the field, then a second click in the field closes it
                    let f = self.tokenSearch.field
                    let mid = f.convert(NSPoint(x: f.bounds.midX, y: f.bounds.midY), to: nil)
                    click(mid)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        let afterFirst = self.tokenSearch.debugPopoverWindow?.isVisible == true
                        click(mid)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                            log.append("search list: open before=\(before) after click away=\(afterAway) after click in field=\(afterFirst) after second click=\(self.tokenSearch.debugPopoverWindow?.isVisible == true)")
                        }
                    }
                }
            }),
            ("0d1-settings", { self.openSettings() }),
            ("0d2-settings-page", { self.main.panel.push(MacSettingsPages.transfer(), title: "导入与备份") }),
            ("0e-trash", { self.window.makeFirstResponder(nil); self.root.go(.trash) }),
            ("0f-narrow", {
                self.root.go(.folder("测试文件夹"))
                var f = self.window.frame; f.size.width = 760; self.window.setFrame(f, display: true)
            }),
            ("0g-wide", { var f = self.window.frame; f.size.width = 1500; self.window.setFrame(f, display: true); self.root.go(.allFolders) }),
            ("0c-search-list", { self.root.go(.browse); self.window.makeFirstResponder(self.tokenSearch.field); self.tokenSearch.debugType("文件")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { log.append("after typing: \(self.tokenSearch.debugSuggestions)") } }),
            ("0d-search-term", { self.tokenSearch.debugType("文件夹 "); }),
            ("0d0-search-capsules", { self.tokenSearch.debugType("用户 猫 灰"); }),
            ("1-feed", { log.append("settings window visible at launch: \(self.main.window?.isVisible == true)") }),
            ("1b-scrolled-down", { self.feed.debugScroll(toFraction: 1) }),
            ("1c-scrolled-back", { self.feed.debugScroll(toFraction: 0) }),
            ("2-viewer", { log.append("cards without image after scrolling back: \(self.feed.debugBlankCards())"); if let v = self.feed.debugOpenGroupPhoto() { log.append("viewer opened, counter=\(v.index + 1)") } else { log.append("no group photo") } }),
            ("3-viewer-next", { (self.feed.view.subviews.last as? MacPhotoView)?.goNext(); log.append("after →: \((self.feed.view.subviews.last as? MacPhotoView)?.index ?? -1)") }),
            ("4-feed-again", { self.feed.debugCloseViewer() }),
            ("5a-tags-seeded", {
                // synthetic tags (yours, AI's and both) on the synthetic media, then the page in the main window
                let items = (try? Core.feed(FeedRequest())) ?? []
                let names = ["风景", "城市夜景", "猫", "白墙", "室内", "插画", "截图", "人物", "食物", "蓝天", "一个名字特别长的测试标签用来看换行", "x"]
                for (i, it) in items.enumerated() {
                    for (k, n) in names.enumerated() where (i + k) % 3 != 2 {
                        try? Core.addTag(n, to: it.mediaId, ai: k % 2 == 0)
                        if k % 4 == 0 { try? Core.addTag(n, to: it.mediaId, ai: k % 2 != 0) }
                    }
                }
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self.root.go(.settings)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.main.panel.push(MacTagsPage(), title: "标签") }
            }),
            ("E1-search-export", {
                let items = (try? Core.feed(FeedRequest())) ?? []
                let names = ["风景", "猫", "白墙"]
                for (i, it) in items.enumerated() { for (k, n) in names.enumerated() where (i + k) % 2 == 0 { try? Core.addTag(n, to: it.mediaId, ai: k == 1) } }
                try? Core.addToFolder("旅行", media: Array(items.prefix(3).map(\.mediaId)))
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self.root.go(.browse)
                self.window.makeFirstResponder(self.tokenSearch.field)
                self.tokenSearch.debugType("标签 猫 ")
                log.append("export button hidden before? \(!self.tokenSearch.isActive)")
            }),
            ("E2-search-export-popover", {
                log.append("export button hidden: \(!self.tokenSearch.isActive); current: \(self.feed.resultsAreCurrent); results: \(self.feed.resultMediaIds.count)")
                self.showSearchExport(from: self.toolbarItem(ID.searchExport))
            }),
            ("E3-search-export-run", {
                self.exportPopover?.close()
                let ids = self.feed.resultMediaIds
                let out = d.appendingPathComponent("search.tlpack")
                let outZip = d.appendingPathComponent("search.zip")
                do {
                    let a = try Core.exportMedia(ids, options: ExportOptions(), to: out)
                    let b = try Core.exportMedia(ids, options: ExportOptions(tags: false, folders: false, mediaOnly: true), to: outZip)
                    log.append("exported \(a.media) media / \(a.posts) posts as tlpack, \(b.media) as zip for \(ids.count) results")
                } catch { log.append("export failed: \(error)") }
            }),
            ("E4-tag-card-click", {
                self.tokenSearch.field.objectValue = []
                self.root.go(.settings)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    NotificationCenter.default.post(name: MacFeedViewController.showLabelNote, object: "猫")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        log.append("after tag card click: place=\(self.root.content.place) search=\(self.tokenSearch.keys) exportShown=\(self.tokenSearch.isActive) results=\(self.feed.resultMediaIds.count)")
                    }
                }
            }),
            ("K1-kind-video", {
                self.tokenSearch.field.objectValue = []; self.root.go(.browse)
                self.window.makeFirstResponder(self.tokenSearch.field)
                self.tokenSearch.debugType("视频 ")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    let items = (try? Core.feed(FeedRequest())) ?? []
                    log.append("视频: results=\(self.feed.resultMediaIds.count) of \(items.count); expected videos=\(items.filter { $0.kind == .video }.count); exportShown=\(self.tokenSearch.isActive)")
                }
            }),
            ("K2-kind-photo", {
                self.tokenSearch.field.objectValue = []
                self.tokenSearch.debugType("图片 ")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    let items = (try? Core.feed(FeedRequest())) ?? []
                    log.append("图片(照片): results=\(self.feed.resultMediaIds.count); expected photos=\(items.filter { $0.kind == .photo }.count)")
                }
            }),
            ("K3-kind-both", {
                self.tokenSearch.field.objectValue = []
                self.tokenSearch.debugType("视频 照片 ")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { log.append("视频+照片: results=\(self.feed.resultMediaIds.count)") }
            }),
            ("5-tags", { self.main.setPanel(open: true, animated: false); self.main.panel.push(MacTagsPage(), title: "标签") }),
            ("6-problems", { self.main.panel.pop(); self.main.panel.push(MacSettingsPages.problems(), title: "问题记录") }),
            ("6b-settings-root", { self.main.panel.pop() }),
            ("V1-photo-viewer", {
                self.root.go(.browse)
                let items = (try? Core.feed(FeedRequest())) ?? []
                let photos = items.filter { $0.kind == .photo }
                if let it = photos.dropFirst().first { self.feed.openMedia(it, in: photos) }
                log.append("viewer: \(photos.count) photos")
            }),
            ("V2-player", {
                self.feed.debugCloseViewer()
                let items = (try? Core.feed(FeedRequest())) ?? []
                if let v = items.first(where: { $0.kind == .video }) { self.feed.openMedia(v, in: items) } else { log.append("no video") }
            }),
            ("V4-folder-back", {
                self.root.go(.allFolders); self.root.go(.folder("测试文件夹"))
                log.append("folder toolbar: \(self.window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? [])")
            }),
            ("V5-back-pressed", {
                if let back = self.window.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == "back" }), let a = back.action { NSApp.sendAction(a, to: back.target, from: back) }
                log.append("after back: \(self.root.content.place)")
            }),
            ("V6-trash", { self.root.go(.trash) }),
            // a post of photo, video, photo (TL_TOUR_POSTS): the video is a page of the viewer
            ("0i1-viewer-photo", { self.debugOpenMixed(steps: 0) }),
            ("0i2-viewer-video", { self.debugOpenMixed(steps: 1) }),
            ("0i3-viewer-photo-after", { self.debugOpenMixed(steps: 2) }),
            // switching between grid pages and others again and again: the main thread must keep up
            ("Y-switch-stress", {
                let seq: [MacPlace] = [.photos, .browse, .folder("测试文件夹"), .trash, .allFolders, .photos]
                var worst = 0.0, last = Date()
                let lag = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in let n = Date(); worst = max(worst, n.timeIntervalSince(last)); last = n }
                for i in 0..<42 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25 * Double(i)) {
                        self.root.go(seq[i % seq.count])
                        if case .photos = seq[i % seq.count] { self.root.content.page?.grid.debugScrollBy(300) }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 11) { lag.invalidate(); log.append("switch stress: 42 switches, longest main-thread stall \(Int(worst * 1000)) ms") }
            }),
            ("X-switch-frames", {
                // browse → 图片 → 设置 → 回收站: pictures of the window right after each switch
                let seq: [MacPlace] = [.photos, .settings, .trash, .browse, .allFolders, .browse]
                var f = self.window.frame; f.size.width = 1300; self.window.setFrame(f, display: true)
                self.root.split.splitViewItems[0].isCollapsed = false
                log.append("window=\(Int(self.window.frame.width)) collapsed=\(self.root.split.splitViewItems[0].isCollapsed)")
                func shoot(_ i: Int) {
                    guard i < seq.count else { return }
                    self.root.go(seq[i])
                    for (n, t) in [0.0, 0.03, 0.08, 0.2, 0.5].enumerated() {
                        DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                            Self.windowSnapshot(self.window, to: d.appendingPathComponent("X\(i)-\(seq[i].title)-\(n).png"))
                            let tb = self.window.toolbar?.items.first { $0.itemIdentifier == .sidebarTrackingSeparator }
                            log.append("\(seq[i].title) t=\(t) toolbar=\(self.window.toolbar.map { String(UInt(bitPattern: ObjectIdentifier($0).hashValue), radix: 16) } ?? "-") visible=\(self.window.toolbar?.items.filter { !$0.isHidden }.map(\.itemIdentifier.rawValue).filter { !$0.hasPrefix("NS") }.joined(separator: ",") ?? "") split=\(Int(self.root.split.splitViewItems[0].viewController.view.frame.width)) tbItems=\(self.window.toolbar?.items.count ?? 0) sep=\(tb != nil) collapsed=\(self.root.split.splitViewItems[0].isCollapsed) divider=\(Int(self.root.split.splitView.subviews[0].frame.width))")
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { shoot(i + 1) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { shoot(0) }
            }),
            ("9-tag-row", { self.feed.debugScroll(toFraction: 0); log.append("tag row: " + self.feed.debugTagScrollTest(step: 1)) }),
            ("9a-tag-row-scrolled", { log.append("tag row: " + self.feed.debugTagScrollTest(step: 2)) }),
            ("9a2-feed", { log.append("tag row: " + self.feed.debugTagScrollTest(step: 3)) }),
            // ---- this round: cards, search with minus, tag picker, viewer caption and swipe, reveal
            ("W1-cards", { self.tokenSearch.field.objectValue = []; self.root.go(.browse); self.feed.debugScroll(toFraction: 0) }),
            ("W2-search-user", {
                self.window.makeFirstResponder(self.tokenSearch.field)
                self.tokenSearch.debugType("用户 al ")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { log.append("用户 al: results=\(self.feed.resultMediaIds.count) marks=\(self.feed.query.marks)") }
            }),
            ("W3-search-minus", {
                self.tokenSearch.field.objectValue = []
                self.tokenSearch.debugType("墙 -猫 ")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { log.append("墙 -猫: results=\(self.feed.resultMediaIds.count) query=\(self.feed.query.terms) minus=\(self.feed.query.excludedTerms)") }
            }),
            ("W3b-search-minus-list", { self.tokenSearch.debugType("-"); self.tourSnap = self.tokenSearch.debugPopoverWindow }),
            ("W3c-search-minus-field", {
                self.tokenSearch.field.objectValue = []
                self.tokenSearch.debugType("cat -用户 ")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { log.append("cat -用户: results=\(self.feed.resultMediaIds.count) fields=\(self.feed.query.searchFields)") }
            }),
            ("W4-tag-picker", {
                self.tokenSearch.field.objectValue = []; self.window.makeFirstResponder(nil)
                for (i, it) in ((try? Core.feed(FeedRequest())) ?? []).enumerated() { for n in ["猫", "白墙", "风景", "城市夜景", "插画"] where (i + n.count) % 2 == 0 { try? Core.addTag(n, to: it.mediaId, ai: n.count > 2) } }
                _ = self.feed.debugShowTagPicker()
                log.append("tag picker shown right away: \(self.feed.debugTagPopoverShown) app active: \(NSApp.isActive)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.tourSnap = self.feed.debugTagPopoverWindow; log.append("tag picker window: \(self.tourSnap?.frame.size ?? .zero) shown: \(self.feed.debugTagPopoverShown)") }
            }),
            ("W5-viewer-caption", {
                self.window.makeFirstResponder(nil)
                let items = (try? Core.feed(FeedRequest())) ?? []
                let post = items.filter { ($0.text ?? "").count > 200 }.sorted { $0.ordinal < $1.ordinal }
                if let first = post.first { self.feed.openMedia(first, in: Dictionary(grouping: items, by: \.postId)[first.postId]!.sorted { $0.ordinal < $1.ordinal }) }
            }),
            ("W5b-viewer-caption-open", {
                guard let v = Self.firstView(MacPhotoView.self, in: self.window.contentView!) else { return log.append("no viewer") }
                v.debugExpandCaption()
            }),
            ("W6-viewer-midswipe", {
                guard let v = Self.firstView(MacPhotoView.self, in: self.window.contentView!) else { return log.append("no viewer") }
                v.goNext()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    // half a swipe: both pages side by side, the strip following the fingers
                    let seen = v.debugSwipe(dx: 300, steps: 6, end: false)
                    log.append("mid-swipe offsets=\(seen.map { Int($0) }) pages=\(v.debugPageCount) index=\(v.index)")
                }
            }),
            ("W6b-viewer-settled", {
                guard let v = Self.firstView(MacPhotoView.self, in: self.window.contentView!) else { return }
                _ = v.debugSwipe(dx: 0, steps: 1, end: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { log.append("after release: index=\(v.index) offset=\(Int(v.debugOffset))") }
            }),
            ("W7-reveal-from-folder", {
                self.feed.debugCloseViewer()
                self.root.go(.photos)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard let g = self.root.content.page, let it = g.debugFirstItem else { return log.append("no grid") }
                    log.append("reveal \(it.postId)")
                    g.onRevealPost?(it)
                }
            }),
            ("0b9-trash", {
                // bin a post with several media and a loose one: the bin must show each post once
                let items = (try? Core.feed(FeedRequest())) ?? []
                let multi = Dictionary(grouping: items, by: \.postId).first { $0.value.count > 2 }
                if let p = multi?.key { _ = try? Core.trash(post: p) } else { for it in items.prefix(5) { _ = try? Core.trash(media: [it.mediaId]) } }
                let bin = Core.trashList()
                log.append("bin: \(bin.count) media in \(TrashGroups.group(bin).count) groups")
                self.root.go(.trash)
            }),
        ]
        // the round buttons of the search row, off and on; the storage page with its glass button
        steps += [
            // the shuffle button leaving and coming back: a picture of the toolbar along the way
            ("SR0-shuffle-frames", {
                self.main.setPanel(open: false, animated: false); self.root.go(.browse)
                NSApp.activate(ignoringOtherApps: true)
                self.feed.setByAdded(false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    self.feed.setByAdded(true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        self.feed.setByAdded(false)
                    }
                }
            }),
            ("SR1-search-row-off", {
                self.main.setPanel(open: false, animated: false); self.root.go(.browse); self.feed.setByAdded(false)
                self.feed.grouped = false; self.refreshChrome() }),
            ("SR2-search-row-on", { self.feed.setByAdded(true); self.feed.grouped = true; self.refreshChrome() }),
            ("SR3-storage", { self.main.setPanel(open: true, animated: false); self.main.panel.push(MacSettingsPages.storage(), title: L("storage.title")); NSApp.activate(ignoringOtherApps: true) }),
            // clearing, on a test home only: nothing of this runs where the real caches are
            ("SR4-clear", {
                guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], StorageReport.extraPlaces.dropFirst().allSatisfy({ $0.url.path.hasPrefix(home) }) else {
                    log.append("clear: skipped, not on a test home: " + StorageReport.extraPlaces.dropFirst().map(\.url.path).joined(separator: " ")); return
                }
                log.append("places: " + StorageReport.extraPlaces.dropFirst().map { "\($0.key)=\($0.url.path)" }.joined(separator: " "))
                _ = try? Core.trash(media: (try? Core.feed(FeedRequest()))?.prefix(2).map(\.mediaId) ?? [])
                let before = (try? Core.storageUsage(extra: StorageReport.extraPlaces))?.groups.map { "\($0.key):\($0.bytes)" } ?? []
                log.append("before: \(before)")
                StorageReport.clear(["thumbnails", "cache", "bin"]) { skipped in
                    log.append("skipped: \(skipped.map { "\($0.path) \($0.reason)" })")
                    let after = (try? Core.storageUsage(extra: StorageReport.extraPlaces))?.groups.map { "\($0.key):\($0.bytes)" } ?? []
                    log.append("after: \(after)")
                }
            }),
        ]
        if let only = ProcessInfo.processInfo.environment["TL_TOUR_ONLY"] { steps = steps.filter { $0.0.hasPrefix(only) } }
        func run(_ i: Int) {
            guard i < steps.count else { try? log.joined(separator: "\n").write(to: d.appendingPathComponent("tour.txt"), atomically: true, encoding: .utf8); NSApp.terminate(nil); return }
            steps[i].1()
            // TL_TOUR_SLOW: longer per step, and the step's name in current.txt, so the window can be
            // pictured from outside (window snapshots leave out Metal and the toolbar's glass)
            let slow = Double(ProcessInfo.processInfo.environment["TL_TOUR_SLOW"] ?? "") ?? 1.2
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { try? "\(steps[i].0) \(self.window.windowNumber)\n".write(to: d.appendingPathComponent("current.txt"), atomically: true, encoding: .utf8) }
            DispatchQueue.main.asyncAfter(deadline: .now() + slow) { MainActor.assumeIsolated {
                // settings steps picture the settings window
                var w = ["5", "6", "9b", "9c", "9d"].contains(where: { steps[i].0.hasPrefix($0) }) ? (self.main.window ?? self.window!) : self.window!
                if let t = self.tourSnap { w = t; self.tourSnap = nil }
                Self.windowSnapshot(w, to: d.appendingPathComponent("\(steps[i].0).png"))
                // the grid draws with Metal, which window snapshots leave out: picture it apart
                if steps[i].0.hasPrefix("0b"), let g = self.root.content.page?.grid {
                    g.debugSnapshot(to: d.appendingPathComponent("\(steps[i].0)-grid.png"))
                    log.append("\(steps[i].0): \(g.debugInfo)")
                }
                run(i + 1) } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { MainActor.assumeIsolated { run(0) } }
    }


    /// Opens and closes the settings panel on a narrow and on a wide window; records frames and
    /// saves a picture of each state.
    private func runPanelTest(_ out: String) {
        var lines: [String] = []
        let screen = window.screen?.visibleFrame ?? .zero
        func snap(_ name: String) { Self.windowSnapshot(window, to: URL(fileURLWithPath: out).deletingLastPathComponent().appendingPathComponent("window-\(name).png")) }
        func state(_ label: String) {
            window.contentView?.layoutSubtreeIfNeeded()
            lines.append("\(label): window=\(Int(window.frame.width)) panelOpen=\(main.isPanelOpen) panel=\(Int(main.panel.view.frame.width)) feed=\(Int(feed.view.frame.width))")
        }
        // every width the media area passes through while the panel animates (a jump shows up here)
        var feedWidths: [Int] = []
        feed.view.postsFrameChangedNotifications = true
        let obs = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: feed.view, queue: nil) { [weak self] _ in
            if let w = self?.feed.view.frame.width { let i = Int(w.rounded()); if feedWidths.last != i { feedWidths.append(i) } }
        }
        func widths(_ label: String) { lines.append("\(label) media-area widths during animation: \(feedWidths)"); feedWidths = [] }
        let steps: [(String, () -> Void)] = [
            ("narrow", { self.window.setFrame(NSRect(x: screen.minX + 100, y: screen.minY + 50, width: 900, height: 760), display: true); feedWidths = [] }),
            ("narrow-open", { self.main.setPanel(open: true, animated: true); widths("open") }),
            ("narrow-closed", { self.main.setPanel(open: false, animated: true); widths("close") }),
            ("wide", { self.window.setFrame(NSRect(x: screen.minX + 20, y: screen.minY + 50, width: min(1600, screen.width - 40), height: 900), display: true) }),
            ("wide-open", { self.main.setPanel(open: true, animated: false) }),
            ("wide-sub", { self.main.panel.push(MacSettingsPages.problems(), title: "问题记录") }),
            ("wide-closed", { self.main.setPanel(open: false, animated: false) }),
        ]
        func run(_ i: Int) {
            guard i < steps.count else {
                lines.append("screen=\(Int(screen.width))")
                NotificationCenter.default.removeObserver(obs)
                try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
                NSApp.terminate(nil); return
            }
            steps[i].1()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { MainActor.assumeIsolated { state(steps[i].0); snap(steps[i].0); run(i + 1) } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { run(0) } }
    }

    private func runPaneBenchmark(_ out: String) {
        if let n = Int(ProcessInfo.processInfo.environment["TL_TAG_SEED"] ?? ""), let items = try? Core.feed(FeedRequest()), !items.isEmpty {
            for i in 0..<n { try? Core.addTag("标签\(i)", to: items[i % items.count].mediaId, ai: i % 2 == 0) }
            for i in 0..<min(400, items.count) { _ = try? Core.trash(media: [items[i].mediaId]) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            MainActor.assumeIsolated { ActivityCenter.shared.refreshStats() }
            self.main.setPanel(open: true, animated: false)
            let pages: [(String, () -> NSViewController)] = [("下载帖子", { MacSettingsPages.download() }), ("导入与备份", { MacSettingsPages.transfer() }),
                ("问题记录", { MacSettingsPages.problems() }), ("AI 模型", { MacSettingsPages.models() }), ("同步", { MacSettingsPages.sync() })]
            var lines: [String] = []
            let snapDir = ProcessInfo.processInfo.environment["TL_PANEL_SNAPS"]
            func snap(_ name: String) {
                guard let dir = snapDir, let v = self.main.panel.view as NSView?, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
                v.cacheDisplay(in: v.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            }
            self.window.contentView?.layoutSubtreeIfNeeded(); self.window.displayIfNeeded(); snap("0-设置")
            for round in 0..<2 {
                for (i, (title, make)) in pages.enumerated() {
                    let t = CACurrentMediaTime()
                    self.main.panel.push(make(), title: title)
                    self.window.contentView?.layoutSubtreeIfNeeded()
                    self.window.displayIfNeeded()
                    lines.append(String(format: "round%d %@ %.1fms", round, title, (CACurrentMediaTime() - t) * 1000))
                    if round == 0 { snap("\(i + 1)-\(title)") }
                    self.main.panel.pop()
                }
            }
            let fits = self.main.panel.view.fittingSize
            lines.append("panel width=\(Int(self.main.panel.view.frame.width)) window=\(Int(self.window.frame.width)) fitting=\(Int(fits.width))")
            _ = try? Core.restore(Core.trashList().map(\.mediaId))
            try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    /// Renders the whole window (toolbar included) with the feed, then with the first photo open.
    private func snapViewer(_ out: String) {
        func render(_ path: String) {
            guard let frame = window.contentView?.superview else { return }
            frame.layoutSubtreeIfNeeded()
            guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
            frame.cacheDisplay(in: frame.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [self] in
            render(out + "-feed.png")
            feed.debugOpenFirstPhoto()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in
                render(out + "-viewer.png")
                // Click test: what does the window hit at the close button's center?
                var report = "viewer=\(feed.isShowingViewer)"
                if let frame = window.contentView?.superview,
                   let close = frame.firstDescendant(where: { $0.accessibilityIdentifier() == "photoClose" }) {
                    let p = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: frame)
                    let hit = frame.hitTest(p)
                    report += " closeHit=\(hit === close || hit?.isDescendant(of: close) == true) hitClass=\(hit.map { String(describing: type(of: $0)) } ?? "nil")"
                    report += " traffic=\(window.standardWindowButton(.closeButton)?.isHidden == true ? "hidden" : "visible") toolbar=\(window.toolbar?.isVisible == true)"
                    (close as? NSButton)?.performClick(nil)
                    report += " afterClick viewer=\(feed.isShowingViewer)"
                }
                try? report.write(toFile: out + "-report.txt", atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
    }

    private func runResizeBenchmark(_ out: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
            var times: [Double] = []
            let origin = window.frame.origin
            for i in 0..<120 {
                let w = 700 + CGFloat(i % 60) * 15 * (i < 60 ? 1 : -1) + (i < 60 ? 0 : 900)
                let t = CACurrentMediaTime()
                window.setFrame(NSRect(x: origin.x, y: origin.y, width: w, height: 760 + CGFloat(i % 7) * 10), display: false)
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                times.append((CACurrentMediaTime() - t) * 1000)
            }
            let sorted = times.sorted()
            let report = String(format: "frames=%d avg=%.2fms p50=%.2fms p95=%.2fms max=%.2fms", times.count,
                                times.reduce(0, +) / Double(times.count), sorted[60], sorted[113], sorted.last!)
            try? report.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
    #endif

    // MARK: Toolbar

    /// The toolbar follows what the content shows, as in Photos: the window's title and subtitle
    /// (what it is, how much), then at most three groups — the view's own controls, search, and
    /// 资料库管理. Every item is also in the menu bar.
    private enum ToolbarMode: String { case browse, grid, folderGrid, selecting, folders, plain, settings, settingsSub, viewer, browseViewer }
    private var toolbarMode: ToolbarMode?
    private var viewerOpen = false

    private enum ID {
        static let search = NSToolbarItem.Identifier("search")
        static let sortByAdded = NSToolbarItem.Identifier("sortByAdded")
        static let groupByPost = NSToolbarItem.Identifier("groupByPost")
        static let quickDownload = NSToolbarItem.Identifier("quickDownload")
        static let reshuffle = NSToolbarItem.Identifier("reshuffle")
        static let searchExport = NSToolbarItem.Identifier("searchExport")
        static let manage = NSToolbarItem.Identifier("manage")
        static let zoom = NSToolbarItem.Identifier("zoom")
        static let select = NSToolbarItem.Identifier("select")
        static let more = NSToolbarItem.Identifier("more")
        static let newFolder = NSToolbarItem.Identifier("newFolder")
        static let selectAll = NSToolbarItem.Identifier("selectAll")
        static let share = NSToolbarItem.Identifier("share")
        static let addTo = NSToolbarItem.Identifier("addTo")
        static let takeOut = NSToolbarItem.Identifier("takeOut")
        static let unfavorite = NSToolbarItem.Identifier("unfavorite")
        static let trash = NSToolbarItem.Identifier("trash")
        static let restore = NSToolbarItem.Identifier("restore")
        static let purge = NSToolbarItem.Identifier("purge")
        static let done = NSToolbarItem.Identifier("done")
        static let back = NSToolbarItem.Identifier("back")
        static let title = NSToolbarItem.Identifier("titlePill")
        static let pageSearch = NSToolbarItem.Identifier("pageSearch")
    }
    /// The title and subtitle of a grid page.
    private let titlePill = MacGlassTitle()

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
    /// The search field of a settings page that offers one (the model store), at the top right.
    private lazy var pageSearchField: NSSearchField = {
        let f = NSSearchField()
        f.sendsWholeSearchString = true
        f.target = self
        f.action = #selector(pageSearchSubmitted(_:))
        f.setAccessibilityIdentifier("hubSearch")
        return f
    }()
    /// The page the search field was last set up for (its placeholder and text follow the page).
    private weak var pageSearchOwner: PageSearch?
    /// How many turns in a row a toolbar change has waited for the toolbar's view (refreshChrome).
    private var toolbarRetries = 0

    private func toolbarItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        window.toolbar?.items.first { $0.itemIdentifier == id }
    }

    private func showQuickDownload(from item: NSToolbarItem?) {
        if togglePopover(downloadPopover) { return }
        let pop = NSPopover()
        pop.behavior = .transient
        let host = NSHostingController(rootView: QuickDownloadView(openSettings: { [weak self, weak pop] in
            pop?.close()
            guard let self else { return }
            self.main.setPanel(open: true)
            self.main.panel.push(MacSettingsPages.download(), title: L("common.downloadPosts"))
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

    private var exportPopover: NSPopover?

    /// The export button next to the search field: a small popover (two switches and the plain
    /// media switch, then 导出) for exactly the media the search shows now.
    private func showSearchExport(from item: NSToolbarItem?) {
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
        let (title, subtitle) = viewerOpen ? ("", "") : c.titles
        window.title = title
        window.subtitle = subtitle
        titlePill.set(title: title, subtitle: subtitle)
        let mode: ToolbarMode
        if viewerOpen { mode = c.place == .browse ? .browseViewer : .viewer }
        // a folder is a level below 文件夹: its page has a Back to all folders
        else if let p = c.page { mode = p.selecting ? .selecting : c.place.folderName != nil ? .folderGrid : .grid }
        else if c.place == .settings { mode = main.panel.backTitle == nil ? .settings : .settingsSub }
        else { mode = c.place == .browse ? .browse : c.place == .allFolders ? .folders : .plain }      // .plain: 整理 has no toolbar items of its own
        main.embeddedOpen = c.place == .settings
        toolbarMode = mode
        // the page's search field shows what that page searched (a new page starts empty)
        if mode == .settingsSub, let ps = main.panel.currentSearch, ps !== pageSearchOwner {
            pageSearchOwner = ps
            pageSearchField.placeholderString = ps.placeholder
            pageSearchField.stringValue = ps.text
        }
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
        // a grid page shows its title as an item; the window's own title only elsewhere
        // The title item stays in place and the text inside it appears or goes at once.
        let pill = !viewerOpen && c.page != nil
        titlePill.setShown(pill)
        // (浏览 and media viewer show no title in the toolbar)
        let hideTitle = pill || viewerOpen || c.place == .browse
        if window.titleVisibility != (hideTitle ? .hidden : .visible) { window.titleVisibility = hideTitle ? .hidden : .visible }
        // (no line under the toolbar on the settings: the soft edge alone, as in System Settings)
        window.titlebarSeparatorStyle = (viewerOpen || c.place == .browse || c.place == .settings) ? .none : .automatic
        // (the split item's own style wins over the window's)
        root.mainItem?.titlebarSeparatorStyle = c.place == .settings ? .none : .automatic
        // the settings are a standard titled page: AppKit then softens what scrolls under the
        // toolbar (the scroll edge effect, as in System Settings); a transparent title bar turns it off
        let transparentBar = c.place != .settings || viewerOpen
        if window.titlebarAppearsTransparent != transparentBar { window.titlebarAppearsTransparent = transparentBar }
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

    private func styleToggleItem(_ item: NSToolbarItem, symbol: String, label: String, on: Bool) {
        item.style = on ? .prominent : .plain
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    }

    private func updateToolbarStates() {
        fitSearchWidth()
        guard let items = window.toolbar?.items else { return }
        for it in items {
            switch it.itemIdentifier {
            case ID.sortByAdded: styleToggleItem(it, symbol: "clock", label: L("feed.sortByAdded"), on: LibraryPrefs.feedByAdded)
            case ID.groupByPost: styleToggleItem(it, symbol: "rectangle.stack", label: L("feed.groupByPost"), on: feed.grouped)
            case ID.zoom:
                (it as? NSToolbarItemGroup)?.subitems.first?.isEnabled = page?.canZoomOut ?? false
                (it as? NSToolbarItemGroup)?.subitems.last?.isEnabled = page?.canZoomIn ?? false
            case ID.selectAll: it.title = page?.allSelected == true ? L("grid.deselectAll") : L("grid.selectAll")
            case ID.addTo:
                (it as? NSMenuToolbarItem)?.menu = page?.addToFolderMenu() ?? NSMenu()
                it.isEnabled = page?.hasSelection ?? false
            case ID.more: (it as? NSMenuToolbarItem)?.menu = page?.moreMenu() ?? NSMenu()
            case ID.takeOut, ID.unfavorite, ID.trash, ID.share, ID.restore, ID.purge: it.isEnabled = page?.hasSelection ?? false
            default: break
            }
        }
    }

    /// Every page's items, in one fixed order; a page shows its own (`visibleItems`).
    private static let pageItems: [NSToolbarItem.Identifier] = [ID.back, ID.zoom, ID.select, ID.more, ID.newFolder,
                                                               ID.selectAll, ID.share, ID.addTo, ID.takeOut, ID.unfavorite, ID.trash, ID.restore, ID.purge, ID.done,
                                                               ID.search, ID.searchExport, ID.sortByAdded, ID.groupByPost, ID.quickDownload, ID.reshuffle, ID.pageSearch]

    /// What a page shows. Search belongs to 浏览 (results show there); elsewhere the toolbar
    /// has only the view's own controls.
    private func visibleItems(_ mode: ToolbarMode) -> [NSToolbarItem.Identifier] {
        switch mode {
        case .browse:
            // while a search is typed: 搜索 beside the field (what Return does)
            // (the same two items while typing and after: the toolbar never moves under the typing)
            if tokenSearch.isActive { return [ID.search, ID.searchExport] }
            return [ID.search, ID.sortByAdded, ID.groupByPost, ID.quickDownload] + (LibraryPrefs.feedByAdded ? [] : [ID.reshuffle])
        case .grid: return [ID.zoom, ID.select, ID.more]
        case .folderGrid: return [ID.back, ID.zoom, ID.select, ID.more]
        case .selecting where page?.bin == true: return [ID.selectAll, ID.restore, ID.purge, ID.done]
        case .selecting: return [ID.selectAll, ID.share, ID.addTo] + (page?.folder != nil ? [ID.takeOut] : []) + (page?.isFavorites == true ? [ID.unfavorite] : []) + [ID.trash, ID.done]
        case .folders: return [ID.newFolder]
        case .plain, .settings, .viewer, .browseViewer: return []
        case .settingsSub: return [ID.back] + (main.panel.currentSearch != nil ? [ID.pageSearch] : [])
        }
    }

    private func desiredToolbarIdentifiers(_ mode: ToolbarMode) -> [NSToolbarItem.Identifier] {
        let shown = visibleItems(mode)
        var ids: [NSToolbarItem.Identifier] = []
        ids.append(.sidebarTrackingSeparator)
        if mode == .viewer || mode == .browseViewer { return ids }
        if shown.contains(ID.back) { ids.append(ID.back) }
        if mode == .grid || mode == .folderGrid || mode == .selecting { ids.append(ID.title) }
        ids.append(.flexibleSpace)
        ids.append(contentsOf: shown.filter { $0 != ID.back && $0 != ID.title })
        return ids
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        desiredToolbarIdentifiers(toolbarMode ?? .browse)
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebarTrackingSeparator, ID.back, ID.title, .flexibleSpace] + Self.pageItems.filter { $0 != ID.back && $0 != ID.title }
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
        func text(_ title: String, _ action: Selector) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.title = title
            item.label = title
            item.target = self
            item.action = action
            item.isBordered = true
            return item
        }
        func menu(_ symbol: String, _ label: String) -> NSMenuToolbarItem {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            item.label = label
            item.toolTip = label
            item.showsIndicator = false
            item.menu = NSMenu()
            return item
        }
        switch id {
        case ID.title:
            let item = NSToolbarItem(itemIdentifier: id)
            item.view = titlePill
            item.label = L("mac.toolbar.title")
            item.visibilityPriority = .high
            item.isBordered = false   // plain text, no capsule around it
            return item
        case ID.pageSearch:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.searchField = pageSearchField
            item.label = L("common.search")
            item.visibilityPriority = .high
            item.resignsFirstResponderWithCancel = true
            item.preferredWidthForSearchField = min(max(window.frame.width * 0.36, 180), 480).rounded()
            return item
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
            styleToggleItem(item, symbol: "clock", label: L("feed.sortByAdded"), on: LibraryPrefs.feedByAdded)
            return item
        case ID.groupByPost:
            let item = button("rectangle.stack", L("feed.groupByPost"), #selector(toggleGrouped))
            item.isBordered = true
            styleToggleItem(item, symbol: "rectangle.stack", label: L("feed.groupByPost"), on: feed.grouped)
            return item
        case ID.quickDownload:
            let item = button("arrow.down", L("search.download"), #selector(quickDownloadToolbarTapped(_:)))
            item.isBordered = true
            return item
        case ID.reshuffle:
            let item = button("shuffle", L("feed.reshuffle"), #selector(reshuffle))
            item.isBordered = true
            return item
        case ID.searchExport:
            let item = button("square.and.arrow.up", L("search.export"), #selector(searchExportToolbarTapped(_:)))
            item.isBordered = true
            return item
        case ID.manage: return button("square.stack.3d.down.right", L("feed.manage"), #selector(openSettings))
        case ID.zoom:
            let g = NSToolbarItemGroup(itemIdentifier: id, images: [NSImage(systemSymbolName: "minus", accessibilityDescription: L("grid.zoomOut"))!, NSImage(systemSymbolName: "plus", accessibilityDescription: L("grid.zoomIn"))!],
                                       selectionMode: .momentary, labels: [L("grid.zoomOut"), L("grid.zoomIn")], target: self, action: #selector(zoomClicked(_:)))
            g.label = L("grid.zoom")
            g.controlRepresentation = .expanded      // − and + side by side, never folded into a menu
            g.toolTip = L("mac.toolbar.zoom.tip")
            // Managed explicitly by updateToolbarStates; autovalidates would otherwise re-enable
            // disabled subitems on the next validateVisibleItems() pass and make − flash.
            g.autovalidates = false
            for sub in g.subitems { sub.autovalidates = false }
            g.subitems.first?.isEnabled = page?.canZoomOut ?? false
            g.subitems.last?.isEnabled = page?.canZoomIn ?? false
            return g
        case ID.select: return text(L("common.select"), #selector(toggleSelecting))
        case ID.back:
            // the standard Back: a chevron, no text (HIG)
            let item = button("chevron.backward", L("mac.toolbar.back"), #selector(goBack))
            item.isNavigational = true
            return item
        case ID.more:
            let item = menu("ellipsis", L("grid.more"))
            item.menu = page?.moreMenu() ?? NSMenu()
            return item
        case ID.newFolder: return button("folder.badge.plus", L("common.newFolder"), #selector(newFolder))
        case ID.selectAll: return text(page?.allSelected == true ? L("grid.deselectAll") : L("grid.selectAll"), #selector(selectAllInGrid))
        case ID.share:
            let item = NSSharingServicePickerToolbarItem(itemIdentifier: id)
            item.delegate = self
            item.label = L("viewer.share")
            item.autovalidates = false
            item.isEnabled = page?.hasSelection ?? false
            return item
        case ID.addTo:
            let item = menu("folder.badge.plus", L("common.addToFolder"))
            item.menu = page?.addToFolderMenu() ?? NSMenu()
            item.autovalidates = false
            item.isEnabled = page?.hasSelection ?? false
            return item
        case ID.takeOut:
            let item = button("folder.badge.minus", L("common.removeFromFolder"), #selector(takeOutOfFolder))
            item.autovalidates = false
            item.isEnabled = page?.hasSelection ?? false
            return item
        case ID.unfavorite:
            let item = button("star.slash", L("common.unfavorite"), #selector(unfavoriteSelection))
            item.autovalidates = false
            item.isEnabled = page?.hasSelection ?? false
            return item
        case ID.trash:
            let item = button("trash", L("grid.moveToTrash"), #selector(trashSelection))
            item.autovalidates = false
            item.isEnabled = page?.hasSelection ?? false
            return item
        case ID.restore:
            let item = button("arrow.uturn.backward", L("common.restore"), #selector(restoreSelection))
            item.autovalidates = false
            item.isEnabled = page?.hasSelection ?? false
            return item
        case ID.purge:
            let item = button("trash.slash", L("common.deletePermanently"), #selector(purgeSelection))
            item.autovalidates = false
            item.isEnabled = page?.hasSelection ?? false
            return item
        case ID.done:
            let item = text(L("common.done"), #selector(toggleSelecting))
            item.style = .prominent
            return item
        default: return nil
        }
    }

    /// Back: a settings sub-page to its parent, a folder to all folders.
    @objc private func goBack() {
        if root.content.place.folderName != nil { root.go(.allFolders) } else { main.panel.pop() }
    }
    @objc private func toggleSortByAdded() { tokenSearch.closeList(); feed.setByAdded(!LibraryPrefs.feedByAdded) }
    @objc private func pageSearchSubmitted(_ field: NSSearchField) {
        guard let ps = main.panel.currentSearch else { return }
        ps.text = field.stringValue
        ps.onSubmit(field.stringValue)
    }

    @objc private func toggleGrouped() { tokenSearch.closeList(); feed.grouped.toggle(); refreshChrome() }
    @objc private func reshuffle() { feed.reshuffle() }
    @objc private func quickDownloadToolbarTapped(_ sender: Any?) { tokenSearch.closeList(); showQuickDownload(from: sender as? NSToolbarItem ?? toolbarItem(ID.quickDownload)) }
    @objc private func searchExportToolbarTapped(_ sender: Any?) { tokenSearch.closeList(); showSearchExport(from: sender as? NSToolbarItem ?? toolbarItem(ID.searchExport)) }
    @objc func openSettings() { main.togglePanel() }
    @objc private func zoomClicked(_ g: NSToolbarItemGroup) { g.selectedIndex == 0 ? page?.zoomOut() : page?.zoomIn() }
    @objc private func zoomInMenu() { page?.zoomIn() }
    @objc private func zoomOutMenu() { page?.zoomOut() }
    @objc private func toggleSelecting() { page.map { $0.setSelecting(!$0.selecting) } }
    @objc private func selectAllInGrid() { page?.toggleAll() }
    @objc private func takeOutOfFolder() { page?.removeSelectedFromFolder() }
    @objc private func unfavoriteSelection() { page?.unfavoriteSelected() }
    @objc private func trashSelection() { page?.trashSelected() }
    @objc private func restoreSelection() { page?.restoreSelected() }
    @objc private func purgeSelection() { page?.purgeSelected() }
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
        edit.addItem(.separator())
        edit.addItem(withTitle: L("common.select"), action: #selector(toggleSelecting), keyEquivalent: "")
        editItem.submenu = edit

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: L("menu.view"))
        view.addItem(withTitle: L("grid.zoomIn"), action: #selector(zoomInMenu), keyEquivalent: "+")
        view.addItem(withTitle: L("grid.zoomOut"), action: #selector(zoomOutMenu), keyEquivalent: "-")
        view.addItem(.separator())
        view.addItem(withTitle: L("feed.groupByPost"), action: #selector(toggleGrouped), keyEquivalent: "")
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
        MacWelcomeController.shared.show(relativeTo: window)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(zoomInMenu): return page?.canZoomIn ?? false
        case #selector(zoomOutMenu): return page?.canZoomOut ?? false
        case #selector(toggleSelecting): item.state = page?.selecting == true ? .on : .off; return page != nil
        case #selector(toggleGrouped): item.state = feed.grouped ? .on : .off; return true
        case #selector(reshuffle): return root.content.place == .browse && !LibraryPrefs.feedByAdded
        default: return true
        }
    }
}

extension AppDelegate: NSSharingServicePickerToolbarItemDelegate {
    func items(for pickerToolbarItem: NSSharingServicePickerToolbarItem) -> [Any] { page?.shareURLsFetchingTheRest() ?? [] }
}

#if DEBUG
extension NSView {
    func firstDescendant(where f: (NSView) -> Bool) -> NSView? {
        for v in subviews { if f(v) { return v }; if let d = v.firstDescendant(where: f) { return d } }
        return nil
    }
}
#endif

#if DEBUG
extension AppDelegate {
    /// Isolated settings-only audit: requires a temporary library, starts no sync,
    /// downloader, model worker or share-inbox observer, and never presses actions.
    private func runSettingsLayoutAudit(_ output: String) {
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // synthetic content, so the pages show what they look like in use (TL_LIBRARY_DIR only)
        if let seed = ProcessInfo.processInfo.environment["TL_TOUR_SEED"] {
            _ = try? Core.importLooseDir(URL(fileURLWithPath: seed), folder: "旅行", consume: false)
            let items = (try? Core.feed(FeedRequest())) ?? []
            for (i, it) in items.enumerated() { for (k, n) in ["风景", "猫", "白墙", "城市夜景"].enumerated() where (i + k) % 2 == 0 { try? Core.addTag(n, to: it.mediaId, ai: k % 2 == 1) } }
            var e = ExternalModel.new(); e.name = "本地 Ollama"; e.url = "http://127.0.0.1:11434"; ExternalModels.save(e)
            var c = ExternalModel.new(); c.name = "Grok"; c.url = "https://api.x.ai/v1"; c.model = "grok-2-vision"; c.apiKey = "test"; ExternalModels.save(c)
            _ = try? Core.renameTag("猫", to: "猫咪")
            MainActor.assumeIsolated { ActivityCenter.shared.refreshStats() }
        }
        let panel = MacSettingsPanel()
        panel.embedded = true
        let testWindow = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 520, height: 600),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        self.window = testWindow
        let embedded = ProcessInfo.processInfo.environment["TL_SETTINGS_EMBEDDED"] == "1"
        if embedded {
            let host = MacRootViewController(feed: MacFeedViewController())
            host.content.settingsPanel = panel
            testWindow.contentViewController = host
            host.split.splitView.autosaveName = nil
            host.go(.settings)
        } else {
            testWindow.contentViewController = panel
        }
        testWindow.orderFront(nil)
        panel.willShow()
        let pages: [(String, () -> NSViewController)] = [
            ("root", { MacSettingsPages.root() }), ("download", { MacSettingsPages.download() }),
            ("transfer", { MacSettingsPages.transfer() }), ("models", { MacSettingsPages.models() }),
            ("sync", { MacSettingsPages.sync() }),
            ("problems", { MacSettingsPages.problems() }), ("tags", { MacTagsPage() })]
        let sizes: [NSSize] = embedded
            ? [.init(width: 720, height: 480), .init(width: 900, height: 600),
               .init(width: 1180, height: 820), .init(width: 1400, height: 900)]
            : [.init(width: 380, height: 420), .init(width: 520, height: 480),
               .init(width: 900, height: 700), .init(width: 1400, height: 900)]
        var log: [String] = []
        var activePage: NSViewController?
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures += 1; log.append("FAIL " + message) }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func run(_ index: Int) {
            guard index < pages.count * sizes.count else {
                log.append("failures=\(failures)")
                try? log.joined(separator: "\n").write(to: directory.appendingPathComponent("layout.txt"), atomically: true, encoding: .utf8)
                panel.didHide()
                NSApp.terminate(nil)
                return
            }
            let (name, make) = pages[index / sizes.count]
            let size = sizes[index % sizes.count]
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            testWindow.setContentSize(size)
            if let host = testWindow.contentViewController as? MacRootViewController {
                host.view.needsLayout = true
                host.view.layoutSubtreeIfNeeded()
            }
            NSAnimationContext.endGrouping()
            if index % sizes.count == 0 {
                panel.popToRoot()
                let page = make()
                panel.push(page, title: name)
                (page as? FormPane)?.resume()
                activePage = page
            }
            testWindow.appearance = NSAppearance(named: index % sizes.count < 2 ? .aqua : .darkAqua)
            guard let page = activePage else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                testWindow.contentView?.layoutSubtreeIfNeeded()
                page.view.layoutSubtreeIfNeeded()
                let key = "\(name)-\(Int(size.width))"
                if embedded, size.width >= 900 {
                    check(panel.view.bounds.width < testWindow.contentView!.bounds.width - 180, key + " sidebar is visible")
                }
                if embedded, let detail = panel.parent?.view {
                    check(abs(panel.view.bounds.width - detail.bounds.width) < 1, key + " fills main detail width")
                }
                check(abs(page.view.bounds.width - panel.view.bounds.width) < 1, key + " page width")
                check(abs(page.view.bounds.height - panel.view.bounds.height) < 1, key + " page height")
                // SwiftUI pages scroll and lay themselves out: log what they were given
                log.append("\(key) page=\(page.view.bounds.size)")
                if index % sizes.count == 0 || index % sizes.count == 2 {
                    let snapshot = embedded ? testWindow.contentView! : page.view
                    if let rep = snapshot.bitmapImageRepForCachingDisplay(in: snapshot.bounds) {
                        snapshot.cacheDisplay(in: snapshot.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(key + ".png"))
                    }
                    // long pages: also what lies below the first screen (the page's own scroll view)
                    if let scroll = descendants(page.view).compactMap({ $0 as? NSScrollView }).first, let doc = scroll.documentView {
                        let viewport = scroll.contentView.bounds.height
                        var y = viewport * 0.9
                        var n = 1
                        while y < doc.bounds.height - viewport * 0.2, n <= 3 {
                            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                            scroll.reflectScrolledClipView(scroll.contentView)
                            testWindow.contentView?.layoutSubtreeIfNeeded()
                            if let rep = snapshot.bitmapImageRepForCachingDisplay(in: snapshot.bounds) {
                                snapshot.cacheDisplay(in: snapshot.bounds, to: rep)
                                try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent("\(key)-s\(n).png"))
                            }
                            y += viewport * 0.9; n += 1
                        }
                        scroll.contentView.scroll(to: .zero)
                    }
                }
                run(index + 1)
            }
        }
        run(0)
    }
}
#endif
