import Foundation

/// A card as the core gives it; the numbers depend on the kind.
struct CoreActivity: Decodable {
    struct Receiving: Decodable { let received, total, left, bytes, totalBytes, leftBytes: UInt64; let currentPercent: Int? }
    let kind, state: String
    let progress: Double?
    let preview: String?
    let previewIsVideo: Bool
    let done, skipped, failed, total, active: Int?
    let repo, error, title: String?
    let doneBytes, totalBytes: UInt64?
    let receiving: Receiving?
    let waiting: Bool?
    let foldersDone, foldersTotal, filesDone, issues: Int?
}

/// One running task the UI should show progress for.
struct Activity: Equatable, Identifiable {
    enum Kind: String { case download, model, tagging, sync, importing }
    let kind: Kind
    var id: String { kind.rawValue }
    var title: String
    var detail: String
    /// 0…1, or nil for indeterminate.
    var progress: Double?
    /// File to preview (photo or MP4) — the item currently being processed.
    var previewPath: String?
    var previewIsVideo: Bool

    /// A card of the core (core/src/activity.rs: when it comes and goes, how far it is, how it
    /// ended) in the app's words.
    @MainActor init?(_ c: CoreActivity) {
        guard let kind = Kind(rawValue: c.kind) else { return nil }
        let running = c.state == "running"
        var title: String, detail: String
        func bytes(_ b: UInt64?) -> String { ActivityCenter.bytes(b ?? 0) }
        let done = c.done ?? 0, total = c.total ?? 0
        switch kind {
        case .download:
            let skipped = c.skipped ?? 0, failed = c.failed ?? 0, active = c.active ?? 0
            title = L("activity.downloadingPosts")
            detail = running ? "\(done + skipped + failed) / \(total)" + (failed > 0 ? L("settings.failedSuffix", failed) : "") + (active == 0 ? "" : L("activity.activeSuffix", active))
                             : L("activity.downloadSummary", done, skipped, failed, total)
        case .model:
            let repo = c.repo ?? ""
            title = L("activity.downloadingModel", ModelCatalog.find(repo)?.displayName ?? repo)
            detail = c.error ?? "\(bytes(c.doneBytes)) / \(bytes(c.totalBytes))"
        case .tagging:
            title = c.title ?? ""
            detail = (running ? nil : AutoTagger.shared.lastError) ?? "\(done) / \(total)"
        case .importing:
            let folders = (c.foldersDone ?? 0, c.foldersTotal ?? 0), files = c.filesDone ?? 0, issues = c.issues ?? 0
            title = c.waiting == true ? L("activity.importWaiting") : L("activity.importing")
            detail = running ? L("activity.importProgress", folders.0, folders.1, files) + (issues > 0 ? L("activity.importIssues", issues) : "")
                             : L("activity.importSummary", folders.0, folders.1, files, issues)
        case .sync:
            if let r = c.receiving, running {
                title = L("activity.receiving")
                detail = L("activity.filesLeft", r.left)
                    + (r.totalBytes > 0 ? " · \(bytes(r.leftBytes))" + L("activity.received", r.received, r.total, bytes(r.bytes), bytes(r.totalBytes))
                                        : L("activity.receivedShort", r.received, r.total, bytes(r.bytes)))
                if let percent = r.currentPercent { detail += L("activity.currentFile", percent) }
            } else {
                // (no success signal for a sync session: its state, without claiming every device or
                // file has arrived)
                title = running ? L("activity.syncing") : SyncService.shared.stateText
                detail = running ? L("activity.syncDetail") : L("activity.syncSeePage")
            }
        }
        if !running, kind != .sync {
            let ended = switch c.state {
            case "succeeded": L("activity.done")
            case "partial": L("activity.partial")
            case "failed": L("activity.failed")
            case "cancelled": L("models.cancelled")
            case "paused": L("activity.paused")
            default: L("activity.stopped")
            }
            title = ended + " · " + title.replacingOccurrences(of: L("activity.running"), with: "")
        }
        self.init(kind: kind, title: title, detail: detail, progress: c.progress, previewPath: c.preview, previewIsVideo: c.previewIsVideo)
    }

    init(kind: Kind, title: String, detail: String, progress: Double?, previewPath: String?, previewIsVideo: Bool) {
        self.kind = kind; self.title = title; self.detail = detail
        self.progress = progress; self.previewPath = previewPath; self.previewIsVideo = previewIsVideo
    }
}

/// Polls every source of background work (downloads, model downloads, AI tagging, sync) and
/// publishes a single list the progress UI renders on both platforms.
@MainActor
final class ActivityCenter {
    static let shared = ActivityCenter()
    static let changed = Notification.Name("ActivityCenterChanged")
    static let statsChanged = Notification.Name("LibraryStatsChanged")
    private let statsWork = LatestWork()

    private(set) var activities: [Activity] = []
    private(set) var stats: LibraryStats?
    private var timer: Timer?
    private var lastDownloadRunning = false
    private var lastModelRunning = false
    private var lastDownloadRecent: String?

    func start() {
        guard timer == nil else { return }
        // Sync status changes (incl. received media) refresh stats promptly.
        NotificationCenter.default.addObserver(forName: SyncService.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStats() }
        }
        // the first statistics once the first feed is read (or in 2 s): read before it, they made
        // the first cards wait for the store
        firstStatsPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.firstFeedRead() }
        tick()
        resumeInterruptedDownloads()
    }

    /// Links whose download was cut off by a quit or crash stay queued in the library; they
    /// continue by themselves (with the saved concurrency and interval) a moment after launch.
    private var checkedResume = false
    private func resumeInterruptedDownloads() {
        guard stats != nil, !checkedResume else { return }
        checkedResume = true
        guard (stats?.pendingJobs ?? 0) > 0, ProcessInfo.processInfo.environment["TL_SELFTEST"] == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard Core.downloadStatus()?.running != true, let n = self.stats?.pendingJobs, n > 0 else { return }
            let d = UserDefaults.standard
            let req = DownloadRequest(urls: [], concurrency: d.object(forKey: "dl.concurrency") as? Int ?? 3, intervalMs: UInt64(d.object(forKey: "dl.interval") as? Int ?? 500))
            if (try? Core.startDownload(req)) != nil { AppLog.info("download", L("activity.resume", n)); self.refreshNow() }
        }
    }

    private var firstStatsPending = false
    /// A page has read its feed: the first statistics may be read now.
    func firstFeedRead() {
        guard firstStatsPending else { return }
        firstStatsPending = false
        refreshStats()
    }

    func refreshStats() {
        statsWork.submit { [weak self] isCurrent in
            let s = await Task.detached(priority: .utility) { Core.stats() }.value
            guard let self, isCurrent(), s != self.stats else { return }
            self.stats = s
            NotificationCenter.default.post(name: Self.statsChanged, object: nil)
            NotificationCenter.default.post(name: Self.changed, object: nil)
            self.resumeInterruptedDownloads()
        }
    }

    /// The AI's work for the settings: what runs, and tagging that is paused (its card is gone from
    /// the other pages, and here is the way to go on).
    var aiWork: [Activity] {
        let tagger = AutoTagger.shared
        guard tagger.paused else { return activities.filter { $0.kind == .tagging || $0.kind == .model } }
        let rest = Activity(kind: .tagging, title: L("activity.paused") + " · " + tagger.title.replacingOccurrences(of: L("activity.running"), with: ""),
                            detail: "\(tagger.done) / \(tagger.total)", progress: tagger.total > 0 ? Double(tagger.done) / Double(tagger.total) : 0,
                            previewPath: nil, previewIsVideo: false)
        return [rest] + activities.filter { $0.kind == .model }
    }

    /// Re-reads the running work now (after starting a download: its progress appears at once).
    func refreshNow() { tick() }

    private func tick() {
        let download = Core.downloadStatus()
        if let d = download, d.running, d.recent.last != lastDownloadRecent { lastDownloadRecent = d.recent.last; refreshStats() }
        if lastDownloadRunning, download?.running != true {
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
        }
        lastDownloadRunning = download?.running ?? false
        // A model download ending anywhere (not only while the models page is open) installs it:
        // the list is re-read, and a failure goes to the problem log.
        let model = Core.modelStatus()
        let modelRunning = model?.running ?? false
        if lastModelRunning, !modelRunning, let m = model {
            if m.finished { ModelStore.shared.reload() }
            else if let e = m.error, e != L("models.cancelled") { AppLog.error("model", L("activity.modelFailed", m.repo, e)) }
        }
        lastModelRunning = modelRunning
        var list = Core.activity().compactMap(Activity.init)
        #if DEBUG
        // tests: a sync that never ends, to see where live work shows (TL_FAKE_ACTIVITY=1)
        if ProcessInfo.processInfo.environment["TL_FAKE_ACTIVITY"] != nil, !list.contains(where: { $0.kind == .sync }) {
            list.append(Activity(kind: .sync, title: L("activity.syncing"), detail: L("activity.syncDetail"), progress: nil, previewPath: nil, previewIsVideo: false))
        }
        #endif
        if list != activities {
            activities = list
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }

    static func bytes(_ b: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file) }

    /// "帖子 12 · 照片 30 · 视频 4" for cross-device checks.
    var statsLine: String {
        guard let s = stats else { return "" }
        return L("activity.stats", s.posts, s.photos, s.videos)
    }
}
