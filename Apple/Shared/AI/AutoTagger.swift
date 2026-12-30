import Foundation
import TLLocalAI
#if canImport(UIKit)
import UIKit
#endif

/// The app's side of tagging: the queue itself is the core's (core/src/tagging/). Here is when it
/// may run on this device (not in the background, not while the app starts, not with a model that
/// does not fit in memory), the pictures the core cannot make itself (a video's frame, HEIF), and how
/// far it is, for the screens.
@MainActor
final class AutoTagger {
    static let shared = AutoTagger()
    static let progressChanged = Notification.Name("AutoTaggerProgress")

    private(set) var running = false
    /// Paused by the person, until they go on or stop (not the pause of an app in the background).
    private(set) var paused = false
    private(set) var outcome = "idle"
    private(set) var done = 0
    private(set) var total = 0
    private(set) var title = ""
    private var scope: String?
    /// The media currently being analysed (for progress previews).
    private(set) var currentPath: String?
    private(set) var currentKind: String = "photo"
    private(set) var lastError: String?
    private var active = true
    private let launchedAt = Date()
    private var startScheduled = false
    private var following: Task<Void, Never>?
    private var version: UInt64 = 0
    private var written: UInt64 = 0
    private var framing: String?
    /// Starts go to the core one after the other, in the order they were asked for.
    private var starts: Task<Void, Never>?

    private init() {
        #if canImport(UIKit)
        let nc = NotificationCenter.default
        // iOS allows no GPU work in the background: pause, and go on from there on return
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.active = false; Core.taggingControl(.pause) }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { 
                self.active = true
                if !self.paused { Core.taggingControl(.resume) }
                self.follow(); self.startIfEnabled()
            }
        }
        #endif
        // New media (download, import, sync) → analyse it; ignore our own notifications.
        NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { n in
            MainActor.assumeIsolated {
                self.refreshCounts()
                if n.object as AnyObject? !== self, !self.running { self.startIfEnabled() }
            }
        }
    }

    /// (analysed by any model, total media), as last read. Read again off the main thread whenever
    /// the library or the tagging changes (`progressChanged` tells when it did): these are two
    /// counts over every media, and views that asked for them at each redraw (on the main thread,
    /// several times a second) slowed scrolling down in a large library. Only the first read waits.
    var counts: (done: Int, total: Int) {
        if let c = cachedCounts { return c }
        let c = Core.aiCounts()
        cachedCounts = c
        return c
    }
    private var cachedCounts: (done: Int, total: Int)?
    private let countsWork = LatestWork()

    private func refreshCounts() {
        countsWork.submit { [weak self] isCurrent in
            let c = await Task.detached(priority: .utility) { Core.aiCounts() }.value
            guard let self, isCurrent() else { return }
            if let old = self.cachedCounts, old == c { return }
            self.cachedCounts = c
            NotificationCenter.default.post(name: Self.progressChanged, object: nil)
        }
    }

    /// Starts automatic tagging of not-yet-analysed media if enabled. `asked`: someone turned it on or
    /// wants another try, which also ends a stop.
    func startIfEnabled(asked: Bool = false) {
        #if os(macOS)
        IdleTagging.shared.check()
        #endif
        guard ModelStore.shared.autoTag, active, let model = ModelStore.shared.activeTaggerId, AIEngine.canRun(model) else { return }
        #if os(iOS)
        // not while the app is starting (sync, thumbnails and the first screens need the memory
        // then): loading a model on top of them got the app ended by iOS on every launch
        let settle = 20 - Date().timeIntervalSince(launchedAt)
        if settle > 0 {
            if !startScheduled {
                startScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + settle) { self.startScheduled = false; self.startIfEnabled(asked: asked) }
            }
            return
        }
        #endif
        // a model that does not fit in memory here is never loaded (iOS would end the app):
        // say so, and leave the work to the other devices
        if let e = AIEngine.memoryCheck(model) {
            if lastError != e.localizedDescription { lastError = e.localizedDescription; AppLog.warn("ai", e.localizedDescription); post() }
            return
        }
        // (the core starts, and shows the card, only when something is really new)
        start(model, scope: "new", title: "ai.activity.new", auto: !asked)
    }

    /// Re-tags specific media (e.g. from a photo's context menu) right away: a run over the
    /// library goes on after it.
    func retag(_ media: [Core.MediaRef], model: String, replaceOld: Bool) {
        start(model, scope: "media", media: media.map(\.mediaId), title: "ai.activity.retag", replaceOld: replaceOld)
    }

    /// Re-tags the whole library with `model` (e.g. after the prompt changed), instead of any
    /// other run over the library.
    func retagAll(model: String, replaceOld: Bool) {
        start(model, scope: "all", title: "ai.activity.retagAll", replaceOld: replaceOld)
    }

    /// The person's stop: automatic tagging too, until they ask for tagging again.
    func stop() { paused = false; Core.taggingControl(.stop); post() }
    /// Rests after the media it is on, until `resume`.
    func pause() { paused = true; Core.taggingControl(.pause); post() }
    func resume() { paused = false; Core.taggingControl(.resume); follow(); post() }
    /// Stops for now (a model is deleted, everything is erased): the next change to the library goes
    /// on. The core drops a pause with it.
    func interrupt() { paused = false; Core.taggingControl(.cancel); post() }
    /// The memory is needed: as `interrupt`, but a pause of the person's stays (nothing runs then).
    func interruptForMemory() { if !paused { interrupt() } }

    #if os(macOS)
    /// Someone uses the Mac (`IdleTagging`): new media wait, and the model gives its memory back as
    /// soon as it is through with the picture it is on.
    func hold(_ on: Bool) {
        let tagsNew = running && scope == "new"
        Core.taggingControl(on ? .hold : .release)
        if on, tagsNew { Task { await AIEngine.shared.unloadAll() } }
        follow()
    }
    #endif

    private func start(_ model: String, scope: String, media: [String] = [], title key: String, replaceOld: Bool = false, auto: Bool = false) {
        guard AIEngine.canRun(model) else { lastError = AIEngine.EngineError.simulator.localizedDescription; post(); return }
        _ = AIEngine.registered
        let name = L(key, ModelStore.shared.displayName(model)) // i18n-keys: ai.activity.*
        let before = starts
        starts = Task {
            await before?.value
            let failure: String? = await Task.detached(priority: .utility) {
                let request: [String: Any] = ["model": AIEngine.modelRef(model), "title": name, "scope": scope, "media": media, "replace_old": replaceOld, "auto": auto]
                // (asked first: the core then knows that this app gives it frames)
                _ = Core.taggingStatus()
                do { _ = try Core.taggingStart(request); return nil } catch { return error.localizedDescription }
            }.value
            if let failure { lastError = failure; post() }
            follow()
        }
    }

    /// Shows the queue for as long as it runs.
    private func follow() {
        guard following == nil else { return }
        following = Task {
            var idle = 0
            // (between two runs it is idle for a moment)
            while idle < 2 {
                let seen = version
                guard let s = await Task.detached(priority: .utility, operation: { Core.taggingStatus(seen: seen, wait: 400) }).value else { break }
                show(s)
                idle = s.running ? 0 : idle + 1
            }
            following = nil
        }
    }

    private func show(_ s: Core.TaggingStatus) {
        guard s.version != version else { return }
        version = s.version
        running = s.running
        outcome = s.outcome
        done = s.done
        total = max(s.total, s.done)
        title = s.title
        scope = s.scope
        currentPath = s.path
        currentKind = s.kind ?? "photo"
        if let e = s.error, e.message != lastError { AppLog.error("ai", e.message) }
        lastError = s.error?.message
        if s.written != written {
            written = s.written
            NotificationCenter.default.post(name: .libraryChanged, object: self)
        }
        post()
        if let w = s.wants, framing != w.mediaId { giveFrame(w) }
    }

    /// A video's frame, or a photo the core cannot decode, through the system's decoders.
    private func giveFrame(_ w: Core.TaggingStatus.Want) {
        framing = w.mediaId
        Task {
            await Task.detached(priority: .utility) {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("tl-frame-\(UUID().uuidString).jpg")
                let made = ModelInput.stillImage(path: w.path, kind: w.kind).flatMap { ExternalAI.jpeg($0) }.map { (try? $0.write(to: file)) != nil } ?? false
                Core.taggingFrame(w.mediaId, made ? file : nil)
                try? FileManager.default.removeItem(at: file)
            }.value
            framing = nil
        }
    }

    private func post() {
        refreshCounts()
        NotificationCenter.default.post(name: Self.progressChanged, object: nil)
    }
}

extension Notification.Name {
    /// Posted when library contents changed outside the feed (downloads, AI tags, sync).
    static let libraryChanged = Notification.Name("LibraryChanged")
}
