#if DEBUG
import AppKit
import SwiftUI
import os

/// What a debug build runs when a TL_… variable asks for it: tours of the pages, benchmarks and
/// checks (each needs a library of its own, TL_LIBRARY_DIR).
extension AppDelegate {
    @MainActor func runFeedFilterTest(_ out: String) {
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
    func renderCard(_ out: String) {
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
    func runScrollBenchmark(_ out: String) {
        let step = CGFloat(Double(ProcessInfo.processInfo.environment["TL_SCROLL_STEP"] ?? "") ?? 60)
        let steps = 240 * (Int(ProcessInfo.processInfo.environment["TL_SCROLL_PASSES"] ?? "") ?? 1)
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
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat((i / 240) % 2 == 0 ? i % 240 : 240 - i % 240) * step))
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
                    guard i == steps else { return }
                    timer.invalidate()
                    let s = times.sorted(), g = gaps.dropFirst().sorted()
                    let lat = MacMediaLoader.shared.debugLatency.sorted()
                    let report = String(format: "step=%.0f frames=%d work avg=%.2fms p95=%.2fms max=%.2fms | frame gap p95=%.1fms max=%.1fms gaps>17ms=%d | blankCardsPerFrame=%.2f inlineSwaps=%d decodes=%d done=%d latency p50=%.0fms p95=%.0fms",
                                        step, times.count, times.reduce(0, +) / Double(times.count), s[s.count * 95 / 100], s.last!,
                                        g[g.count * 95 / 100], g.last ?? 0, g.filter { $0 > 17 }.count,
                                        Double(blank) / 239, feed.debugInlineSwaps - swaps0, MacMediaLoader.shared.debugRequests, lat.count,
                                        lat.isEmpty ? 0 : lat[lat.count / 2] * 1000, lat.isEmpty ? 0 : lat[lat.count * 95 / 100] * 1000)
                    let split = String(format: " | per frame: scroll %.2fms layout %.2fms display %.2fms images %.2fms; cards filled %d, %.2fms each; between frames %.2fms",
                                       scrollT * 1000 / 240, layoutT * 1000 / 240, displayT * 1000 / 240, MacMediaLoader.shared.debugFinishTime * 1000 / 240, feed.debugConfigures,
                                       feed.debugConfigureTime * 1000 / Double(max(feed.debugConfigures, 1)), busyBetween * 1000 / 240)
                    let stalls = String(format: " | stalls>100ms %d, >250ms %d, stalled %.0f ms of %.0f", g.filter { $0 > 100 }.count, g.filter { $0 > 250 }.count, g.filter { $0 > 50 }.reduce(0, +), g.reduce(0, +))
                    let extra = searching ? String(format: " | search results %d, pages turned %d, footprint %.0f MB", self.feed.resultMediaIds.count, turned, Double(Self.debugFootprint()) / 1_048_576) : ""
                    try? (report + stalls + split + extra).write(toFile: out, atomically: true, encoding: .utf8)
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
    func debugOpenMixed(steps: Int) {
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
    func runViewerStress(_ out: String) {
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
                case 6: what = "vertical"; _ = v.debugSwipe(dx: 0, dy: 300, steps: 5, end: true, momentum: 5)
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
    func runExternalTest(_ base: String) {
        let out = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TL_UI_TOUR"] ?? NSTemporaryDirectory()).appendingPathComponent("external.txt")
        if let seed = ProcessInfo.processInfo.environment["TL_TOUR_SEED"] { _ = try? Core.importLooseDir(URL(fileURLWithPath: seed), folder: nil, consume: false) }
        Task { @MainActor in
            var log: [String] = []
            var grok = ExternalModel.new(); grok.name = "Grok"; grok.url = base + "/v1"; grok.model = "grok-2-vision-1212"
            ExternalModels.save(grok); grok.apiKey = "xai-TESTKEY123"
            var local = ExternalModel.new(); local.url = base + "/local"
            ExternalModels.save(local)
            var prompt = AIEngine.Prompt.defaults; prompt.prompt = "PROMPT-SET-B：给出标签"
            ModelPrompts.save(prompt, forModel: grok.id)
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
    func runGridBench(_ out: String) {
        let url = URL(fileURLWithPath: out)
        let env = ProcessInfo.processInfo.environment
        if let seed = env["TL_TOUR_SEED"], Core.folders().first(where: { $0.name == "压力测试" }) == nil {
            _ = try? Core.importLooseDir(URL(fileURLWithPath: seed), folder: "压力测试", consume: false)
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
        UserDefaults.standard.set(2, forKey: "mac.grid.step")    // every run starts at the middle level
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


    func runUITour(_ dir: String) {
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
                self.settings.close()
                var f = self.window.frame; f.size.width = 760; self.window.setFrame(f, display: true)
                self.root.go(.browse)
                self.feed.debugCardPages { log.append("narrow: \($0)") }
            }),
            ("C2-card-pages-wide", {
                var f = self.window.frame; f.size.width = 1500; self.window.setFrame(f, display: true)
                self.feed.debugCardPages { log.append("wide: \($0)") }
            }),
            ("M1-settings", { self.settings.open(); self.tourSnap = self.settings.window }),
            ("M2-models", {
                var e = ExternalModel.new(); e.name = "Grok"; e.url = "https://api.x.ai/v1"; e.model = "grok-2-vision"; ExternalModels.save(e)
                var l = ExternalModel.new(); l.url = "http://127.0.0.1:11434"; ExternalModels.save(l)
                self.settings.open(L("common.aiModels")); self.tourSnap = self.settings.window }),
            ("M2b-models-external", {
                if let sc = Self.firstView(NSScrollView.self, in: self.settings.window!.contentView!), let doc = sc.documentView {
                    let target = Self.allLabels(in: doc).first { $0.stringValue == "外部模型" }
                    if let t = target { doc.scroll(NSPoint(x: 0, y: max(0, t.convert(t.bounds, to: doc).minY - 20))) }
                }
                self.tourSnap = self.settings.window }),
            ("M2c-models-open", {
                ModelsModel.debugOpenAll = true
                ExternalModels.save(ExternalModel(id: "ext:tour", name: "测试模型", url: "http://127.0.0.1:9/v1", model: "demo"))
                self.settings.open(L("common.aiModels")); self.tourSnap = self.settings.window }),
            ("M2d-model-hub", { self.settings.open(L("common.aiModels"), then: SettingsRoute(title: L("hub.title"), pane: .modelHub)); self.tourSnap = self.settings.window }),
            ("M2e-model-hub-repo", { self.settings.open(L("common.aiModels"), then: SettingsRoute(title: "Qwen3-VL 4B", pane: .modelHubRepo("EZCon/Huihui-Qwen3-VL-4B-Instruct-abliterated-4bit-mlx"))); self.tourSnap = self.settings.window }),
            ("M2f-model-hub-search", { ModelHubModel.debugQuery = "qwen2.5-vl"; self.settings.open(L("common.aiModels"), then: SettingsRoute(title: L("hub.title"), pane: .modelHub)); self.tourSnap = self.settings.window }),
            ("A1-about", { self.settings.open(L("settings.about")); self.tourSnap = self.settings.window }),
            ("A2-report", { self.settings.open(L("settings.about"), then: SettingsRoute(title: L("diag.report"), pane: .report)); self.tourSnap = self.settings.window }),
            ("A3-settings-end", {
                self.settings.open(L("common.library"))
                if let sc = Self.firstView(NSScrollView.self, in: self.settings.window!.contentView!), let doc = sc.documentView {
                    doc.scroll(NSPoint(x: 0, y: doc.isFlipped ? doc.frame.height : 0))
                }
                self.tourSnap = self.settings.window }),
            ("M3-trash-from-folders", { self.root.go(.allFolders); self.root.go(.trash); self.tourSnap = self.settings.window }),
            ("M4-feed-highlight", {
                self.settings.close(); self.root.go(.browse); self.feed.showFromFolders(FeedFilter(), title: "")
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
            ("0b4-grid-select", { self.root.content.page?.grid.selectAll(true) }),
            ("0b5-folders-back", { self.root.go(.allFolders) }),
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
            ("0d1-settings", { MainActor.assumeIsolated { self.openSettings() } }),
            ("0d2-settings-page", { self.settings.open(L("common.importAndBackup")) }),
            ("0d3-diagnostics", {
                macExportDiagnostics(self.window)
                // (a sheet is a window of its own)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    guard let s = self.window.attachedSheet else { log.append("diagnostics: no sheet"); return }
                    Self.windowSnapshot(s, to: d.appendingPathComponent("0d3-diagnostics-sheet.png"))
                    self.window.endSheet(s)
                }
            }),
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
            ("1-feed", { log.append("settings window visible at launch: \(self.settings.window?.isVisible == true)") }),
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
                self.settings.open(L("common.tags"))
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
                MainActor.assumeIsolated { self.openSettings() }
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
            ("T1-sort", { self.root.go(.browse); self.pressToolbar("sortByAdded") }),
            ("T2-sort-back", { self.pressToolbar("sortByAdded") }),
            ("5-tags", { self.settings.open(); self.settings.open(L("common.tags")) }),
            ("6b-settings-root", { self.settings.open(L("common.library")) }),
            ("6c-settings-storage", { self.settings.open(); self.settings.open(L("storage.title")) }),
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
                // browse → 图片 → 回收站: pictures of the window right after each switch
                let seq: [MacPlace] = [.photos, .trash, .browse, .allFolders, .browse]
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { log.append("墙 -猫: results=\(self.feed.resultMediaIds.count) query=\(self.feed.query.terms) minus=\(self.feed.query.filter(over: FeedFilter()).excludeTerms)") }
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
                self.settings.close(); self.root.go(.browse)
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
                self.settings.close(); self.root.go(.browse); self.feed.setByAdded(false); self.refreshChrome() }),
            ("SR2-search-row-on", { self.feed.setByAdded(true); self.refreshChrome() }),
            ("SR3-storage", { self.settings.open(); self.settings.open(L("storage.title")); NSApp.activate(ignoringOtherApps: true) }),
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
                var w = ["5", "6", "9b", "9c", "9d"].contains(where: { steps[i].0.hasPrefix($0) }) ? (self.settings.window ?? self.window!) : self.window!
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


    /// Presses an item of the toolbar.
    private func pressToolbar(_ id: String) {
        guard let it = window.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == id }), let action = it.action else { return }
        NSApp.sendAction(action, to: it.target, from: it)
    }

    /// TL_VIEWER_TOUR=<folder> (with TL_TOUR_POSTS): a photo opened from 浏览 and from 图片, its tags
    /// opened beside it, turned from, brought near and pulled shut (synthetic events count the other
    /// way than fingers), then a video; each step pictured as it is on the screen and written down,
    /// with OK or WRONG where there is a rule for it. TL_TOUR_WIDTH: the window's width.
    @MainActor func runViewerTour(_ dir: String) async {
        var log: [String] = []
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func shot(_ name: String) async {
            let t = Process()
            t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-o", "-l\(window.windowNumber)", dir + "/" + name + ".png"]
            try? t.run()
            while t.isRunning { await wait(0.02) }
        }
        func viewer() -> MacPhotoView? { window.contentView.flatMap { Self.firstView(MacPhotoView.self, in: $0) } }
        func say(_ what: String) { log.append("\(what): " + (viewer().map { v in let p = v.debugPull; return "open index \(v.index) media \(p.media) tags \(p.panel) air \(p.hero.map { "\($0)" } ?? "-") cover \(p.cover)" } ?? "closed")) }
        func check(_ what: String, _ ok: Bool) { log.append((ok ? "OK    " : "WRONG ") + what) }
        func key(_ code: UInt16, _ text: String = "") {
            for t in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code) { window.sendEvent(e) }
            }
        }
        if let w = ProcessInfo.processInfo.environment["TL_TOUR_WIDTH"].flatMap(Double.init) { window.setContentSize(NSSize(width: w, height: 700)) }
        if let posts = ProcessInfo.processInfo.environment["TL_TOUR_POSTS"] { _ = try? Core.importLegacyDirectory(URL(fileURLWithPath: posts)) }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        NSApp.activate(ignoringOtherApps: true)
        await wait(3)
        for (i, it) in feed.debugItems.enumerated() { for (k, n) in ["猫", "白墙", "风景", "城市夜景", "插画"].enumerated() where (i + k) % 2 == 0 { try? Core.addTag(n, to: it.mediaId, ai: k > 1) } }
        feed.reload()
        await wait(1.5)
        for (n, from) in [("a-browse", MacPlace.browse), ("b-photos", .photos)] {
            root.go(from)
            await wait(1.5)
            await shot(n + "-0")
            func open(_ at: Int = 0) {
                if from == .browse {
                    let photos = feed.debugItems.filter { $0.kind == .photo }
                    if photos.indices.contains(at) { feed.debugOpen(photos[at]) }
                } else if let g = root.content.page?.grid { root.content.page?.mediaGrid(g, didOpen: at) }
            }
            open()
            await wait(0.12); await shot(n + "-1-opening")
            await wait(1.2); say(n + " opened"); await shot(n + "-1-open")
            // the tags, and nothing turned while they are open
            key(17, "t"); await wait(0.6); say("T"); await shot(n + "-2-tags")
            if let v = viewer() {
                let at = v.index, p = v.debugPull
                check("the media is clear of the tags", v.tags != nil && p.media.maxX <= p.panel.minX + 1)
                let looks = [v.panelSurface.effectiveAppearance, NSApp.effectiveAppearance].map { $0.bestMatch(from: [.aqua, .darkAqua])?.rawValue }
                check("the tags look as the app does", looks[0] == looks[1])
                key(124); await wait(0.5)
                _ = v.debugSwipe(dx: -500, steps: 5, end: true); await wait(0.6)
                check("with the tags open → and a swipe turn nothing", v.index == at && v.debugOffset == 0)
                // typing: the keys are the field's
                if let field = Self.firstView(NSTextField.self, in: v.panelSurface) {
                    window.makeFirstResponder(field)
                    key(17, "t"); key(49, " "); key(123); await wait(0.3)
                    check("typing in the field leaves the viewer alone", v.tags != nil && v.index == at && v.tags?.picker.query.contains("t") == true)
                    key(53, "\u{1b}"); await wait(0.6)
                } else { log.append("no field"); key(53, "\u{1b}"); await wait(0.6) }
                check("Esc closes the tags first", viewer() === v && v.tags == nil)
                key(17, "t"); await wait(0.5); key(17, "t"); await wait(0.5)
                check("T opens and closes them", v.tags == nil)
                v.tags == nil ? key(124) : (); await wait(0.6)
                check("then → turns again", v.index == at + 1)
            }
            await shot(n + "-3-next")
            log.append("near: \(viewer()?.debugZoom(3) ?? .zero) of \(viewer()?.bounds ?? .zero)"); await wait(0.4); await shot(n + "-4-near")
            _ = viewer()?.debugZoom(1); await wait(0.3); say("whole again")
            // on through the list, and back into whatever it is closed on
            for _ in 0..<9 { key(124); await wait(0.45) }
            await wait(0.4); say("nine on"); await shot(n + "-5-far")
            let last = viewer()?.current
            key(53, "\u{1b}"); await wait(0.12); await shot(n + "-6-closing"); await wait(0.9); say("closed on it"); await shot(n + "-6-closed")
            if from == .browse, let last {
                let page = window.contentView?.bounds ?? .zero, r = feed.debugPlace(of: last)
                check("its card is on screen: \(r.map { "\($0)" } ?? "-")", r.map { page.intersection($0).height >= min($0.height, page.height * 0.5) - 1 } == true)
            }
            // pulled
            open(); await wait(1.2)
            _ = viewer()?.debugSwipe(dx: 0, dy: -40, steps: 6, end: false); await wait(0.3)
            _ = viewer()?.debugSwipe(dx: 0, dy: 30, steps: 1, end: true); await wait(0.6); say("pulled a little, given up")
            check("given up, it stays", viewer()?.debugPull.hero == nil && viewer() != nil)
            _ = viewer()?.debugSwipe(dx: -60, dy: -300, steps: 10, end: false); await wait(0.4); say("pulled"); await shot(n + "-7-pulled")
            _ = viewer()?.debugSwipe(dx: 0, dy: 0, steps: 1, end: true); await wait(0.1); say("let go"); await shot(n + "-8-flying")
            await wait(0.7); say("after"); await shot(n + "-9-closed")
            check("pulled shut", viewer() == nil)
            // the way back, pressed as a mouse does
            open(); await wait(1.2)
            if let v = viewer(), let b = v.subviews.first(where: { $0.accessibilityIdentifier() == "photoClose" }) {
                let r = b.convert(b.bounds, to: nil), at = NSPoint(x: r.midX, y: r.midY)
                log.append("back at \(r) from the top \((window.contentView?.bounds.height ?? 0) - r.midY), hits \(window.contentView?.superview?.hitTest(at).map { "\(type(of: $0))" } ?? "-")")
                for t in [NSEvent.EventType.leftMouseUp, .leftMouseDown] {
                    if let e = NSEvent.mouseEvent(with: t, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(e, atStart: true) }
                }
                await wait(1)
                check("the way back closes it", viewer() == nil)
            }
        }
        // a video from its card, playing on
        root.go(.browse)
        await wait(1)
        if let film = feed.debugItems.first(where: { $0.kind == .video }) {
            feed.reveal(film)
            await wait(3)
            await shot("c-video-0")
            feed.debugOpen(film)
            await wait(0.12); await shot("c-video-1-opening")
            await wait(0.9); say("video"); await shot("c-video-1-open")
            if let v = viewer(), let p = v.page?.player?.playback {
                check("it plays", p.playing)
                await wait(2.4)
                check("the controls go while it plays", v.debugResting); await shot("c-video-2-resting")
                key(49, " "); await wait(0.5)
                check("space stops it, and they are back", !p.playing && !v.debugResting); await shot("c-video-3-stopped")
                await wait(2.6)
                check("they stay while it stands", !v.debugResting)
                p.beginScrub(); p.scrub(to: p.duration * 0.6); await wait(0.6); await shot("c-video-4-scrubbing"); p.endScrub()
                key(17, "t"); await wait(0.6); await shot("c-video-5-tags")
                key(49, " "); await wait(2.6)
                check("with the tags open it plays, and nothing goes", p.playing && !v.debugResting && v.tags != nil)
                key(53, "\u{1b}"); await wait(0.5)
            }
            key(53, "\u{1b}"); await wait(0.1); await shot("c-video-6-closing"); await wait(0.9); await shot("c-video-7-closed")
            check("closed", viewer() == nil)
        }
        try? log.joined(separator: "\n").write(toFile: dir + "/log.txt", atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// TL_MOMENTUM_TEST=<report file>: a photo of 浏览 and one of 图片 pulled shut, and the trackpad's momentum
    /// after it, sent as the system sends it (to the window, by the pointer): the page under the viewer
    /// stays, and the next gesture scrolls it again.
    @MainActor func runMomentumTest(_ out: String) async {
        var log: [String] = []
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func check(_ what: String, _ ok: Bool) { log.append((ok ? "OK    " : "WRONG ") + what) }
        func viewer() -> MacPhotoView? { window.contentView.flatMap { Self.firstView(MacPhotoView.self, in: $0) } }
        func send(_ y: Int32, phase: Int64 = 0, momentum: Int64 = 0) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: 0, wheel3: 0), let screen = NSScreen.screens.first else { return }
            for (f, v) in [(88, 1), (99, phase), (123, momentum), (51, Int64(window.windowNumber)), (91, Int64(window.windowNumber)), (92, Int64(window.windowNumber))] as [(UInt32, Int64)] { cg.setIntegerValueField(CGEventField(rawValue: f)!, value: v) }
            cg.location = CGPoint(x: window.frame.midX + 100, y: screen.frame.height - window.frame.midY)
            cg.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            // (where in the window: from its top left; nothing public sets it)
            if let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") {
                unsafeBitCast(f, to: (@convention(c) (CGEvent, CGPoint) -> Void).self)(cg, CGPoint(x: window.frame.width / 2 + 100, y: window.frame.height / 2))
            }
            if let e = NSEvent(cgEvent: cg) { NSApp.postEvent(e, atStart: false) }
        }
        window.setContentSize(NSSize(width: 1100, height: 700))
        // the events that arrive (the viewer's own are handed to it directly)
        var passed = 0
        for from in [MacPlace.browse, .photos] {
            root.go(from)
            await wait(2.5)
            guard let page = from == .browse ? feed.debugScroll : (root.content.page?.grid as NSView?).flatMap({ Self.firstView(NSScrollView.self, in: $0) }) else { log.append("WRONG no page"); continue }
            func y() -> CGFloat { page.contentView.bounds.minY }
            if from == .browse, let item = feed.debugItems.dropFirst(4).first(where: { $0.kind == .photo }) {
                // (on screen, so that closing need not bring its card there)
                feed.debugPut(item, share: 0.8, atTop: true)
                await wait(1.5)
                feed.debugOpen(item)
            } else if let g = root.content.page?.grid { root.content.page?.mediaGrid(g, didOpen: 0) }
            await wait(1.2)
            let y0 = y()
            check("\(from): open", viewer() != nil)
            _ = viewer()?.debugSwipe(dx: 0, dy: -300, steps: 10, end: false)
            _ = viewer()?.debugSwipe(dx: 0, dy: 0, steps: 1, end: true)
            // (it may be asked before the viewer's own monitor, or after it)
            let watch = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { passed += 1; return $0 }
            defer { watch.map(NSEvent.removeMonitor) }
            var most: CGFloat = 0
            LeftoverMomentum.swallowed = 0
            for i in 0..<60 {
                send(Int32(60 - i) / 2, momentum: i == 0 ? 1 : i == 59 ? 3 : 2)
                await wait(1.0 / 60)
                most = max(most, abs(y() - y0))
            }
            await wait(0.5)
            check("\(from): closed", viewer() == nil)
            check("\(from): the page stays (moved by \(most), \(LeftoverMomentum.swallowed) of 60 events held back)", most < 0.5 && LeftoverMomentum.swallowed == 60)
            check("\(from): the momentum is over", !LeftoverMomentum.isSwallowing)
            // closed without momentum: the next gesture is the page's at once (a scroll view may take all
            // that follows its first event by itself, past any monitor)
            LeftoverMomentum.swallow()
            passed = 0
            for i in 0..<4 { send(i == 3 ? 0 : -20, phase: i == 0 ? 1 : i == 3 ? 4 : 2) }
            for i in 0..<5 { send(-20, momentum: i == 0 ? 1 : i == 4 ? 3 : 2) }
            await wait(0.5)
            check("\(from): the next gesture goes through (\(passed) events)", passed > 0 && !LeftoverMomentum.isSwallowing)
        }
        try? log.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// TL_CLOSE_TOUR=<folder>: photos and a video whose cards are only partly on screen, each opened
    /// and closed with Esc and by two fingers, much slower than usual; every picture of the way back
    /// is kept, and where the media, its card and the page are is written down.
    @MainActor func runCloseTour(_ dir: String) async {
        var log: [String] = []
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func shot(_ name: String) async {
            let t = Process()
            t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            t.arguments = ["-x", "-o", "-l\(window.windowNumber)", dir + "/" + name + ".png"]
            try? t.run()
            while t.isRunning { await wait(0.01) }
        }
        func viewer() -> MacPhotoView? { window.contentView.flatMap { Self.firstView(MacPhotoView.self, in: $0) } }
        window.setContentSize(NSSize(width: 1100, height: 700))
        NSApp.activate(ignoringOtherApps: true)
        root.go(.browse)
        await wait(4)
        let items = feed.debugItems.filter { $0.width > 0 && $0.height > 0 }
        func shape(_ i: FeedItem) -> Double { Double(i.height) / Double(i.width) }
        let photos = items.filter { $0.kind == .photo }.dropFirst(4)
        let picks: [(String, FeedItem?)] = [("wide", photos.dropFirst(3).first { shape($0) < 0.9 }), ("tall", photos.max { shape($0) < shape($1) }), ("video", items.dropFirst(2).first { $0.kind == .video })]
        let slow = Double(ProcessInfo.processInfo.environment["TL_CLOSE_SLOW"] ?? "") ?? 16
        for (what, item) in picks {
            guard let item else { log.append("no \(what)"); continue }
            for (edge, atTop) in [("top", true), ("bottom", false)] {
                for way in ["esc", "pull"] {
                    let n = "\(what)-\(edge)-\(way)"
                    MacPhotoView.slow = 1
                    feed.debugPut(item, share: 0.4, atTop: atTop)
                    await wait(1.5)
                    log.append("\(n): \(item.width)x\(item.height) page \(feed.debugY) card \(feed.debugPlace(of: item).map { "\($0)" } ?? "-")")
                    await shot(n + "-00")
                    feed.debugOpen(item)
                    await wait(1.2)
                    guard let v = viewer() else { log.append("  not opened"); continue }
                    MacPhotoView.slow = slow
                    if way == "esc" {
                        v.onClose?()
                    } else {
                        _ = v.debugSwipe(dx: -30, dy: -200, steps: 8, end: false)
                        await wait(0.1); await shot(n + "-01")
                        log.append("  pulled: page \(feed.debugY) air \(v.debugPull.hero.map { "\($0)" } ?? "-")")
                        _ = v.debugSwipe(dx: 0, dy: 0, steps: 1, end: true)
                    }
                    for k in 2..<60 {
                        if viewer() == nil { break }
                        log.append("  \(k): page \(feed.debugY) air \((way == "esc" ? feed.debugMorph : v.debugPull.hero).map { "\($0)" } ?? "-") card \(feed.debugPlace(of: item).map { "\($0)" } ?? "-")")
                        await shot(n + String(format: "-%02d", k))
                    }
                    await wait(0.4); await shot(n + "-99")
                    log.append("  closed: \(viewer() == nil) page \(feed.debugY) card \(feed.debugPlace(of: item).map { "\($0)" } ?? "-")")
                }
            }
        }
        try? log.joined(separator: "\n").write(toFile: dir + "/log.txt", atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    /// Renders the whole window (toolbar included) with the feed, then with the first photo open.
    func snapViewer(_ out: String) {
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

    func runResizeBenchmark(_ out: String) {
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

    /// Isolated settings-only audit: requires a temporary library, starts no sync,
    /// downloader, model worker or share-inbox observer, and never presses actions.
    func runSettingsLayoutAudit(_ output: String) {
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
        let c = MacSettingsWindowController()
        self.window = c.window
        c.open()
        let pages: [(String, String, SettingsRoute?)] = [
            ("library", L("common.library"), nil), ("download", L("common.downloadPosts"), nil), ("transfer", L("common.importAndBackup"), nil),
            ("tags", L("common.tags"), nil), ("models", L("common.aiModels"), nil), ("store", L("common.aiModels"), SettingsRoute(title: L("hub.title"), pane: .modelHub)),
            ("sync", L("common.sync"), nil), ("extension", L("ext.title"), nil), ("display", L("settings.display"), nil), ("privacy", L("applock.section"), nil),
            ("storage", L("storage.title"), nil), ("about", L("settings.about"), nil)]
        let sizes = [NSSize(width: 680, height: 460), NSSize(width: 1000, height: 900)]
        var log: [String] = []
        func run(_ index: Int) {
            guard index < pages.count * sizes.count else {
                try? log.joined(separator: "\n").write(to: directory.appendingPathComponent("layout.txt"), atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
                return
            }
            let (name, title, then) = pages[index / sizes.count], w = c.window!
            w.setContentSize(sizes[index % sizes.count])
            w.appearance = NSAppearance(named: index % sizes.count == 0 ? .aqua : .darkAqua)
            if index % sizes.count == 0 { c.open(title, then: then) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                let shown = then?.title ?? title
                log.append("\(w.title == shown ? "ok" : "FAIL") \(name) title=\(w.title) size=\(w.frame.size)")
                let t = Process()
                t.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                t.arguments = ["-x", "-o", "-l\(w.windowNumber)", directory.appendingPathComponent("\(name)-\(index % sizes.count).png").path]
                try? t.run(); t.waitUntilExit()
                run(index + 1)
            }
        }
        run(0)
    }
}

extension NSView {
    func firstDescendant(where f: (NSView) -> Bool) -> NSView? {
        for v in subviews { if f(v) { return v }; if let d = v.firstDescendant(where: f) { return d } }
        return nil
    }
}
#endif
