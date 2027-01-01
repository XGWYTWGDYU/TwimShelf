import Foundation

/// Thin Swift wrapper over the Rust core's C ABI. All calls are synchronous and thread-safe.
enum Core {
    // A fresh coder per call: Core is used from the main thread and many background threads at
    // once, and Foundation does not promise that one coder instance can be shared between them.
    private static var decoder: JSONDecoder { let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d }
    private static var encoder: JSONEncoder { let e = JSONEncoder(); e.keyEncodingStrategy = .convertToSnakeCase; return e }

    private struct Envelope<T: Decodable>: Decodable { let ok: T?; let error: String? }
    private struct Empty: Decodable {}

    private static func call<T: Decodable>(_ p: UnsafeMutablePointer<CChar>?, as: T.Type, snakeCase: Bool = true, caller: String = #function) throws -> T {
        guard let p else { AppLog.error("core", L("core.noResult", caller)); throw CoreError(message: "core returned nothing") }
        defer { tl_string_free(p) }
        let env: Envelope<T>
        do { env = try (snakeCase ? decoder : JSONDecoder()).decode(Envelope<T>.self, from: Data(bytes: p, count: strlen(p))) }
        catch { AppLog.error("core", L("core.badResultDetail", caller, error)); throw error }
        if let v = env.ok { return v }
        guard let msg = env.error else {
            // `{"ok":null}` is a valid "nothing" for optional results (e.g. no model download)
            if let none = Optional<Any>.none as? T { return none }
            AppLog.error("core", L("core.emptyResult", caller))
            throw CoreError(message: "empty result")
        }
        AppLog.warn("core", L("format.labelValue", caller, msg))
        throw CoreError(message: msg)
    }

    /// Rows of mixed values (`[[name, count], …]`). An error from the core is logged like any
    /// other call (it used to read as an empty list: "no folders", "no records").
    private static func rows(_ p: UnsafeMutablePointer<CChar>?, caller: String = #function) -> [[Any]] {
        guard let p else { AppLog.error("core", L("core.noResult", caller)); return [] }
        defer { tl_string_free(p) }
        guard let o = try? JSONSerialization.jsonObject(with: Data(bytes: p, count: strlen(p))) as? [String: Any] else {
            AppLog.error("core", L("core.badResult", caller)); return []
        }
        if let e = o["error"] as? String { AppLog.warn("core", L("format.labelValue", caller, e)); return [] }
        return o["ok"] as? [[Any]] ?? []
    }

    /// Like `call`, but a `null` result is accepted when `T` is optional.
    static func decodeOk<T: Decodable>(_ p: UnsafeMutablePointer<CChar>?, as: T.Type) throws -> T {
        guard let p else { throw CoreError(message: "core returned nothing") }
        defer { tl_string_free(p) }
        let env = try decoder.decode(Envelope<T>.self, from: Data(bytes: p, count: strlen(p)))
        if let e = env.error { throw CoreError(message: e) }
        if let v = env.ok { return v }
        if let none = Optional<Any>.none as? T { return none }
        throw CoreError(message: "empty result")
    }

    private static func callUnit(_ p: UnsafeMutablePointer<CChar>?) throws {
        guard let p else { throw CoreError(message: "core returned nothing") }
        defer { tl_string_free(p) }
        let env = try decoder.decode(Envelope<Empty>.self, from: Data(bytes: p, count: strlen(p)))
        if let e = env.error { throw CoreError(message: e) }
    }

    // MARK: the browser extension's receiver (core/src/extension.rs)

    struct ExtensionClient: Decodable, Identifiable { let id: String; let name: String; let added: Int; let seen: Int }
    struct ExtensionPairing: Decodable { let code: String; let link: String; let expiresIn: Int }
    struct ExtensionState: Decodable { let clients: [ExtensionClient]; let pairing: ExtensionPairing?; let port: Int? }
    struct ExtensionManagedStatus: Decodable, Equatable { let installed: Bool; let version: String?; let dir: String }
    struct ExtensionUpdateCheck: Decodable, Equatable { let checked: Bool; let offer: Bool; let installed: Bool; let current: String?; let latest: String; let hasUpdate: Bool; let pageUrl: String; let dir: String }

    /// This device for the browser extension (name, platform, download settings); with `listen`
    /// the listener starts once. Its port.
    @discardableResult static func extensionServe(name: String, platform: String, route: String, concurrency: Int, intervalMs: Int, folder: String?, listen: Bool, desktop: Bool = false, managedDir: String? = nil) throws -> Int? {
        struct O: Encodable { let name: String; let platform: String; let flavor: String; let route: String; let concurrency: Int; let intervalMs: Int; let folder: String?; let listen: Bool; let desktop: Bool; let managedDir: String? }
        let json = String(decoding: try encoder.encode(O(name: name, platform: platform, flavor: "native", route: route, concurrency: concurrency, intervalMs: intervalMs, folder: folder, listen: listen, desktop: desktop, managedDir: managedDir)), as: UTF8.self)
        return try decodeOk(tl_ext_serve(json), as: Int?.self)
    }
    /// A new binding code, with this device's own LAN addresses in its binding text.
    static func extensionPairBegin() throws -> ExtensionPairing {
        struct P: Decodable { let code: String; let link: String; let expiresIn: Int }
        let p = try call(tl_ext_pair_begin("null"), as: P.self)
        return ExtensionPairing(code: p.code, link: p.link, expiresIn: p.expiresIn)
    }
    static func extensionPairCancel() { tl_ext_pair_cancel() }
    static func extensionState() throws -> ExtensionState { try call(tl_ext_clients(), as: ExtensionState.self) }
    @discardableResult static func extensionRemove(_ id: String) throws -> Bool { try call(tl_ext_remove(id), as: Bool.self) }
    static func extensionManagedStatus() throws -> ExtensionManagedStatus { try call(tl_ext_managed_status(), as: ExtensionManagedStatus.self) }
    static func extensionManagedCheck(repo: String, ask: UpdateAsk) throws -> ExtensionUpdateCheck {
        struct Q: Encodable { let repo: String; let manual: Bool; let lastCheck: Int64; let skipped: String? }
        return try call(tl_ext_managed_check(json(Q(repo: repo, manual: ask.manual, lastCheck: ask.lastCheck, skipped: ask.skipped))), as: ExtensionUpdateCheck.self)
    }
    static func extensionManagedInstall(repo: String) throws -> ExtensionManagedStatus { try call(tl_ext_managed_install(repo), as: ExtensionManagedStatus.self) }
    static func extensionTakeOpenSettings() -> Bool { tl_ext_take_open_settings() }

    static var libraryDirectory: URL {
        #if DEBUG
        if let d = ProcessInfo.processInfo.environment["TL_LIBRARY_DIR"] { return URL(fileURLWithPath: d, isDirectory: true) }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if DEBUG && os(macOS)
        // a debug build never opens the real library (it is a separate app with its own data)
        return base.appendingPathComponent("TwimShelf-Debug", isDirectory: true)
        #else
        return base.appendingPathComponent("TwimShelf", isDirectory: true)
        #endif
    }

    @discardableResult
    static func open() -> Bool {
        tl_set_language(L10n.coreLanguage)
        tl_set_app_name(L10n.appName)
        return tl_open(libraryDirectory.path)
    }

    /// Nil when the library cannot be read now (that is not an empty library).
    static func thumbnailItems() -> [FeedItem]? {
        struct Item: Decodable { let mediaId: String; let path: String; let kind: MediaKind }
        guard let items = try? call(tl_thumbnail_items(), as: [Item].self) else { return nil }
        return items.map { FeedItem(mediaId: $0.mediaId, postId: "", ordinal: 0, kind: $0.kind, path: $0.path, text: nil, authorName: nil, screenName: nil, url: nil, tags: []) }
    }

    /// The feed, read in the core's compact form (each post and tag list once, paths relative to
    /// the library): a large library is a quarter of the data, and every media of a post shares
    /// one copy of its text. Its keys are spelled out: converting every key from snake case took
    /// almost half of the decoding of a large library's feed.
    static func feed(_ req: FeedRequest) throws -> [FeedItem] {
        let json = String(decoding: try encoder.encode(req), as: UTF8.self)
        return try call(tl_feed_packed(json), as: PackedFeed.self, snakeCase: false).items
    }

    static func importLegacyDirectory(_ url: URL) throws -> ImportReport {
        try call(tl_import_legacy_dir(url.path), as: ImportReport.self)
    }

    static func addTag(_ label: String, to mediaId: String, ai: Bool = false) throws {
        try callUnit(tl_tag(mediaId, label, ai ? 2 : 1))
    }

    static func removeTag(_ label: String, from mediaId: String) throws {
        try callUnit(tl_untag(mediaId, label))
    }

    /// A ZIP of loose media: every file becomes its own loose-media item.
    static func importLooseZip(_ url: URL, folder: String? = nil) throws -> ImportReport { try call(tl_import_loose_zip(url.path, folder ?? ""), as: ImportReport.self) }
    static func importPack(_ url: URL, folder: String? = nil, password: String = "") throws -> ImportReport { try call(tl_import_pack_sealed(url.path, folder ?? "", password), as: ImportReport.self) }
    /// Whether a pack has a password, and whether this one ("" = none) opens it.
    struct PackLock: Decodable, Sendable { let sealed: Bool; let opens: Bool }
    /// Asks the core what a search means (core/src/search/mod.rs). nil: the answer is "nothing".
    static func search<T: Decodable>(_ q: SearchQuestion) -> T? {
        guard let json = try? encoder.encode(q) else { return nil }
        return (try? call(tl_search(String(decoding: json, as: UTF8.self), ""), as: T?.self)) ?? nil
    }

    /// The list under the search field, its condition words in the app's language.
    static func searchSuggest(_ ask: SearchSuggestions.Ask) -> [SearchSuggestions.Section] {
        guard let json = try? encoder.encode(ask) else { return [] }
        return (try? call(tl_search_suggest(String(decoding: json, as: UTF8.self), ""), as: [SearchSuggestions.Section].self)) ?? []
    }

    static func packLock(_ url: URL, password: String = "") throws -> PackLock { try call(tl_pack_lock(url.path, password), as: PackLock.self) }

    // MARK: Folders

    /// Live folders with their media counts.
    static func folders() -> [(name: String, count: Int)] {
        rows(tl_folders()).compactMap { r in guard r.count == 2, let n = r[0] as? String, let c = r[1] as? Int else { return nil }; return (n, c) }
    }
    /// The folders page: folders with counts and covers, plus the library's photo and video totals.
    static func folderOverview() -> FolderOverview? { try? call(tl_folder_overview(), as: FolderOverview.self) }
    static func mediaFolders(_ mediaId: String) -> [String] { (try? call(tl_media_folders(mediaId), as: [String].self)) ?? [] }
    @discardableResult static func createFolder(_ name: String) throws -> String { try call(tl_create_folder(name), as: String.self) }
    static func deleteFolder(_ name: String) throws { try callUnit(tl_delete_folder(name)) }
    /// Renames a folder; into an existing name it merges. Returns how many media moved.
    @discardableResult static func renameFolder(_ old: String, to new: String) throws -> Int {
        struct A: Encodable { let old: String; let new: String }
        return try call(tl_rename_folder(String(decoding: try encoder.encode(A(old: old, new: new)), as: UTF8.self)), as: Int.self)
    }
    private struct FolderArgs: Encodable { let name: String; var media: [String] = []; var posts: [String] = [] }
    /// Adds media (and every live media of the given posts) to a folder, created if needed.
    @discardableResult static func addToFolder(_ name: String, media: [String] = [], posts: [String] = []) throws -> Int {
        try call(tl_folder_add(json(FolderArgs(name: name, media: media, posts: posts))), as: Int.self)
    }

    /// Exports exactly these media (the result of a search) as a .tlpack, or with
    /// `options.mediaOnly` as a plain zip. There is no other way to choose what is exported.
    static func exportMedia(_ ids: [String], options: ExportOptions = ExportOptions(), to url: URL) throws -> ExportReport {
        struct A: Encodable { let mediaIds: [String]; let options: ExportOptions; let out: String }
        return try call(tl_export_media(json(A(mediaIds: ids, options: options, out: url.path))), as: ExportReport.self)
    }

    /// The live media of a folder, for its plain-zip export.
    static func mediaIds(inFolder name: String) -> [String] {
        var req = FeedRequest()
        req.filter.folder = name
        return ((try? feed(req)) ?? []).map(\.mediaId)
    }

    /// Diagnostics ZIP (logs, crash reports, numbers-only summary); returns the file count.
    /// What `exportDiagnostics` would write now.
    static func diagnosticsPreview(appInfo: String) throws -> [DiagnosticFile] { try call(tl_diagnostics_preview(appInfo), as: [DiagnosticFile].self) }
    static func exportDiagnostics(to url: URL, appInfo: String) throws -> Int { try call(tl_export_diagnostics(url.path, appInfo), as: Int.self) }

    /// Cold backup of the whole library (everything but AI models), encrypted when there is a password.
    static func exportBackup(to url: URL, password: String?) throws -> ExportReport {
        try call(password.map { tl_export_backup_sealed(url.path, $0) } ?? tl_export_backup(url.path), as: ExportReport.self)
    }
    static func exportStatus() -> ExportProgress? { try? call(tl_export_status(), as: ExportProgress.self) }
    static func cancelExport() { _ = try? callUnit(tl_export_cancel()) }

    /// Imports a folder of loose media (a share); with `consume`, imported files are removed from it.
    /// With `keep`, the problem files stay with the import record in the library (deleted with it).
    static func importLooseDir(_ dir: URL, folder: String? = nil, consume: Bool, keep: Bool = false, album: Bool = true) throws -> ImportReport {
        struct A: Encodable { let dir: String; let folder: String?; let consume: Bool; let keep: Bool; let album: Bool }
        return try call(tl_import_loose_dir(json(A(dir: dir.path, folder: folder, consume: consume, keep: keep, album: album))), as: ImportReport.self)
    }

    /// Imports one share of the inbox and removes its folder; `failed` says why the rest stayed.
    struct ShareTaken: Decodable { let reports: [ImportReport]; let failed: String? }
    static func shareTakeIn(_ dir: URL) throws -> ShareTaken { try call(tl_share_take_in(dir.path), as: ShareTaken.self) }

    struct DeletedReports: Codable { let reports: Int; let sources: Int; let bytes: UInt64 }
    /// Deletes import records; a record's source is deleted too when it is one of the app's own
    /// copies (inside `owned`), never a file of the user's elsewhere.
    static func deleteImportReports(_ files: [String], owned: [URL]) throws -> DeletedReports {
        struct A: Encodable { let reports: [String]; let owned: [String] }
        return try call(tl_delete_import_reports(json(A(reports: files, owned: owned.map(\.path)))), as: DeletedReports.self)
    }

    private static func json<T: Encodable>(_ v: T) -> String { String(decoding: (try? encoder.encode(v)) ?? Data("{}".utf8), as: UTF8.self) }

    // MARK: Import progress and reports

    static func importStatus() -> ImportProgress? { try? call(tl_import_status(), as: ImportProgress.self) }
    static func importReport(_ path: String) throws -> ImportReport { try call(tl_import_report(path), as: ImportReport.self) }
    /// A record's duplicates with the library's media of the same content.
    static func importDuplicates(_ report: String) -> [ImportDuplicate] {
        struct Item: Decodable { let mediaId: String; let postId: String; let ordinal: Int; let kind: MediaKind; let path: String; let text: String?; let authorName: String?; let screenName: String?; let offloaded: Bool? }
        struct Dup: Decodable { let path: String; let sameAs: String?; let mediaId: String; let item: Item? }
        let list = (try? call(tl_import_duplicates(report), as: [Dup].self)) ?? []
        return list.enumerated().map { i, d in
            ImportDuplicate(index: i, path: d.path, mediaId: d.mediaId, item: d.item.map {
                var f = FeedItem(mediaId: $0.mediaId, postId: $0.postId, ordinal: $0.ordinal, kind: $0.kind, path: $0.path, text: $0.text, authorName: $0.authorName, screenName: $0.screenName, url: nil, tags: [])
                f.offloaded = $0.offloaded
                return f
            })
        }
    }
    /// Saved reports, newest first.
    static func importReports() -> [(file: String, date: Date, source: String, issues: Int)] {
        rows(tl_import_reports()).compactMap { r in
            guard r.count == 4, let f = r[0] as? String, let ms = r[1] as? Double, let src = r[2] as? String, let n = r[3] as? Int else { return nil }
            return (f, Date(timeIntervalSince1970: ms / 1000), src, n)
        }
    }
    /// Writes the problem files (unchanged) and 说明.txt into a ZIP; returns how many files.
    @discardableResult static func exportImportIssues(report: String, to url: URL) throws -> Int { try call(tl_import_export_issues(report, url.path), as: Int.self) }

    // UI action receipts identify exactly what changed, including a clock for safe undo.
    enum ActionKind: String, Codable { case trash, restore, purge, folderAdd = "folder_add", folderRemove = "folder_remove", tag, favorite, unfavorite }
    struct ActionStamp: Codable { let id: String; let hlc: UInt64; let inc: UInt32; let state: UInt8 }
    struct ActionReceipt: Codable {
        let kind: ActionKind; let label: String?; let folder: String?; let folderHlc: UInt64?; let epoch: UInt64; let changes: [ActionStamp]
        var count: Int { changes.count }
    }
    struct BinSnapshot: Codable {
        var entries: [ActionStamp]; var pendingCount: Int; let epoch: UInt64
        var count: Int { entries.count }
        var description: String { L("scope.count", count) + (pendingCount > 0 ? L("scope.pending", pendingCount) : "") }
    }
    struct MediaScope: Decodable {
        let ids: [String]; let pendingCount: Int; var userTags: [String: [String]]
        func taggedCount(_ label: String, ids: [String]) -> Int { ids.filter { userTags[$0, default: []].contains(label) }.count }
        func commonTags(_ ids: [String]) -> Set<String> {
            guard let first = ids.first else { return [] }
            return ids.dropFirst().reduce(Set(userTags[first, default: []])) { $0.intersection(userTags[$1, default: []]) }
        }
    }
    static func postScope(_ post: String) throws -> MediaScope { try call(tl_post_scope(post), as: MediaScope.self) }
    static func binSnapshot(media: [String]? = nil) throws -> BinSnapshot {
        var snapshot = try call(tl_bin_snapshot(), as: BinSnapshot.self)
        if let media { let ids = Set(media); snapshot.entries.removeAll { !ids.contains($0.id) }; snapshot.pendingCount = 0 }
        return snapshot
    }
    @discardableResult static func action(_ kind: ActionKind, media: [String] = [], posts: [String] = [], folder: String? = nil, label: String? = nil, snapshot: BinSnapshot? = nil) throws -> ActionReceipt {
        struct A: Encodable { let kind: ActionKind; let media: [String]; let posts: [String]; let folder: String?; let label: String?; let expected: [ActionStamp]?; let epoch: UInt64? }
        return try call(tl_action(json(A(kind: kind, media: media, posts: posts, folder: folder, label: label, expected: snapshot?.entries, epoch: snapshot?.epoch))), as: ActionReceipt.self)
    }
    static func undo(_ receipt: ActionReceipt) throws -> String {
        let n = try call(tl_action_undo(json(receipt)), as: Int.self)
        return L("undo.done", n) + (n < receipt.count ? L("undo.skipped", receipt.count - n) : "")
    }

    // MARK: Recycle bin

    private struct Ids: Encodable { var media: [String] = []; var post: String? = nil }
    /// Moves media (and/or every live media of a post) to the recycle bin; returns how many.
    @discardableResult static func trash(media: [String] = [], post: String? = nil) throws -> Int { try call(tl_trash(json(Ids(media: media, post: post))), as: Int.self) }
    @discardableResult static func restore(_ media: [String]) throws -> Int { try call(tl_trash_restore(json(Ids(media: media))), as: Int.self) }
    @discardableResult static func emptyTrash() throws -> Int { try call(tl_trash_empty(), as: Int.self) }
    static func trashList() -> [TrashItem] { (try? call(tl_trash_list(), as: [TrashItem].self)) ?? [] }
    static var trashKeepDays: Int {
        get { (try? call(tl_trash_keep_days(), as: Int.self)) ?? 30 }
        set { try? callUnit(tl_set_trash_keep_days(UInt32(max(0, newValue)))) }
    }
    @discardableResult static func expireTrash() -> Int { (try? call(tl_trash_expire(), as: Int.self)) ?? 0 }

    // MARK: Verification and repair

    static var mediaSizesFilling: Bool { tl_media_sizes_filling() }
    /// The app could not decode a media: the core checks the file and records why.
    @discardableResult static func reportBad(_ mediaId: String) -> String? { (try? decodeOk(tl_report_bad(mediaId), as: String?.self)) ?? nil }
    enum RepairResult: String, Codable { case replaced, replacedNew = "replaced_new", fromPeers = "from_peers" }
    /// Downloads a media again (blocking: call off the main thread).
    static func repair(_ mediaId: String) throws -> RepairResult { try call(tl_repair(mediaId), as: RepairResult.self) }

    static func bookmarkURLs(in file: URL) throws -> [String] { try call(tl_parse_bookmarks(file.path), as: [String].self) }

    // Downloads go through the core's outbox (core/src/download/outbox.rs), as in the other apps:
    // links given while downloads are paused wait there, and links not handed over yet are kept in
    // the library over a quit. This app's settings stay where they are; they are given to the
    // outbox before each step that downloads.

    /// What this app reads of the outbox's answer.
    struct OutboxView: Decodable { let phase: String; let queue: [Link]; struct Link: Decodable { let url: String } }

    private static func outboxAsk(_ what: [String: Any]) throws -> OutboxView {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: what), as: UTF8.self)
        do { return try call(tl_outbox_ask(text), as: OutboxView.self) }
        // (its two refusals, in this app's words)
        catch let e as CoreError where e.message == "downloads.unrecognized" { throw CoreError(message: L("settings.links.unrecognized")) }
        catch let e as CoreError where e.message == "downloads.resumeFirst" { throw CoreError(message: L("settings.resume")) }
    }

    /// The settings of the download page, as the outbox keeps them.
    private static func outboxOptions(route: DownloadRoute, concurrency: Int, intervalMs: UInt64, folder: String?) throws {
        let options: [String: Any] = ["route": route.rawValue, "concurrency": concurrency, "intervalMs": intervalMs, "folder": folder ?? NSNull()]
        _ = try outboxAsk(["do": "options", "options": options])
    }

    /// The saved settings (the download page's), for a step that has no request of its own.
    private static func savedOutboxOptions() throws {
        let d = UserDefaults.standard
        let route = DownloadRoute.allCases[min(max(d.integer(forKey: "dl.route"), 0), DownloadRoute.allCases.count - 1)]
        _ = try outboxAsk(["do": "options", "options": ["route": route.rawValue, "concurrency": d.object(forKey: "dl.concurrency") as? Int ?? 3,
                                                        "intervalMs": d.object(forKey: "dl.interval") as? Int ?? 500]])
    }

    /// Hands `req.urls` to the outbox (pasted links bring deleted posts back; `markRecent`: links of
    /// a bookmarks file, as the outbox takes them), then the download goes. Returns how many links were given.
    @discardableResult
    static func startDownload(_ req: DownloadRequest) throws -> Int {
        try outboxOptions(route: req.route, concurrency: req.concurrency, intervalMs: req.intervalMs, folder: req.folder)
        if !req.urls.isEmpty { _ = try outboxAsk(["do": "add", "links": req.urls, "folder": req.folder ?? NSNull(), "recent": req.markRecent]) }
        _ = try outboxAsk(["do": "start"])
        return req.urls.count
    }
    /// After a launch: what an earlier run left goes on, with the saved settings, unless downloads
    /// were paused (then the outbox answers "resume first", and nothing goes).
    static func continueDownloads() throws {
        try savedOutboxOptions()
        _ = try outboxAsk(["do": "continue"])
    }
    static func downloadStatus() -> DownloadStatus? { try? call(tl_download_status(), as: DownloadStatus.self) }
    /// `pause`, or cancel: that also drops the links that wait, as in the other apps.
    @MainActor static func stopDownload(pause: Bool) throws {
        _ = try outboxAsk(["do": pause ? "pause" : "cancel"])
        ActivityCenter.shared.refreshNow(); ActivityCenter.shared.refreshStats()
    }
    @MainActor static func resumeDownload() throws {
        try savedOutboxOptions()
        _ = try outboxAsk(["do": "resume"])
        ActivityCenter.shared.refreshNow()
    }
    static func downloadFailures() -> [FailedLink] { (try? call(tl_download_failures(), as: [FailedLink].self)) ?? [] }
    /// Downloads failed links again (all when `urls` is nil), with the saved concurrency and interval.
    @MainActor @discardableResult static func retryDownloads(_ urls: [String]?) throws -> Int {
        let d = UserDefaults.standard
        let payload: [String: Any] = ["urls": urls.map { $0 as Any } ?? NSNull(), "concurrency": d.object(forKey: "dl.concurrency") as? Int ?? 3, "interval_ms": d.object(forKey: "dl.interval") as? Int ?? 500]
        let n = try call(tl_download_retry(String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)), as: Int.self)
        ActivityCenter.shared.refreshNow(); ActivityCenter.shared.refreshStats()
        return n
    }
    /// Removes failed links from the queue (all when `urls` is nil).
    @MainActor @discardableResult static func forgetDownloads(_ urls: [String]?) throws -> Int {
        let payload: [String: Any] = ["urls": urls.map { $0 as Any } ?? NSNull()]
        let n = try call(tl_download_forget(String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)), as: Int.self)
        ActivityCenter.shared.refreshStats()
        return n
    }
    static func setCookies(authToken: String, ct0: String) { tl_set_cookies(authToken, ct0) }

    /// Renames (or merges) a tag everywhere; returns the new name.
    @discardableResult static func renameTag(_ from: String, to: String) throws -> String { try call(tl_rename_tag(from, to), as: String.self) }
    /// Removes a tag from every media (whoever added it, under every old name); syncs. Returns
    /// how many media lost it.
    @discardableResult static func deleteTag(_ label: String) throws -> Int { try call(tl_delete_tag(label), as: Int.self) }
    /// Removes every AI tag (ones I endorsed stay as mine) and the records of which model
    /// proposed them; syncs. Returns how many tags lost their AI part.
    @discardableResult static func removeAITags() throws -> Int { try call(tl_remove_ai_tags(), as: Int.self) }
    /// Active renames as (old name, current name).
    /// Current tags of a media (after renames), for the AI's context.
    static func mediaTags(_ mediaId: String) -> [String] {
        rows(tl_media_tags(mediaId)).compactMap { $0.first as? String }
    }

    /// The same with whose each one is (not which models proposed it: only the feed says that).
    static func tagViews(of mediaId: String) -> [TagView] {
        rows(tl_media_tags(mediaId)).compactMap { r in
            guard let label = r.first as? String, let origin = r.last as? Int else { return nil }
            return TagView(label: label, origin: UInt8(origin))
        }
    }

    struct CookieAccount: Codable, Identifiable, Equatable {
        let id: String
        var label: String
        var authToken: String
        var ct0: String
        var screenName: String?
        var createdAt: UInt64

        var displayName: String {
            if !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return label }
            if let s = screenName, !s.isEmpty { return "@\(s)" }
            return L("cookie.unnamed")
        }

        var detailLine: String {
            var parts: [String] = []
            if let s = screenName, !s.isEmpty, !label.isEmpty { parts.append("@\(s)") }
            let tail = authToken.count > 4 ? "••••\(authToken.suffix(4))" : "••••"
            parts.append(tail)
            return parts.joined(separator: " · ")
        }
    }

    static func cookiesList() -> [CookieAccount] {
        (try? call(tl_cookies_list(), as: [CookieAccount].self)) ?? []
    }

    @discardableResult
    static func saveCookie(id: String? = nil, label: String, authToken: String, ct0: String, screenName: String? = nil) throws -> CookieAccount {
        struct Input: Encodable { let id: String?; let label: String; let authToken: String; let ct0: String; let screenName: String? }
        return try call(tl_cookie_save(json(Input(id: id, label: label, authToken: authToken, ct0: ct0, screenName: screenName))), as: CookieAccount.self)
    }

    @discardableResult
    static func deleteCookie(_ id: String) throws -> Bool {
        try call(tl_cookie_delete(id), as: Bool.self)
    }

    /// Checks a specific X cookie pair (Settings → 检查 Cookie).
    static func checkCookies(authToken: String, ct0: String) -> (ok: Bool, screenName: String?, title: String, detail: String) {
        struct R: Decodable { let screenName: String?; let name: String?; let error: String? }
        let auth = authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let ct0 = ct0.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !auth.isEmpty, !ct0.isEmpty else { return (false, nil, L("cookie.none.title"), L("cookie.none.message")) }
        guard let r = try? call(tl_check_cookies(auth, ct0), as: R.self) else { return (false, nil, L("cookie.checkFailed"), "") }
        if let e = r.error { return (false, nil, L("cookie.invalid"), e) }
        return (true, r.screenName, L("cookie.valid"), L("cookie.signedIn", r.screenName ?? ""))
    }

    /// Every live media with this tag into a folder (created if needed); returns how many were added.
    @discardableResult static func tagToFolder(_ label: String, folder: String) throws -> Int {
        struct A: Encodable { let label: String; let folder: String }
        return try call(tl_tag_to_folder(json(A(label: label, folder: folder))), as: Int.self)
    }
    static func allTags() -> [TagCount] { (try? call(tl_all_tags(), as: [TagCount].self)) ?? [] }
    static func stats() -> LibraryStats? { try? call(tl_stats(), as: LibraryStats.self) }

    /// The models offered for download (`mlx` on Apple devices).
    static func modelCatalog(format: String) -> [CatalogModel] { (try? call(tl_model_catalog(format), as: [CatalogModel].self)) ?? [] }

    /// 检查更新 (GitHub builds): the newer release, nil when this build is current. Network: off
    /// the main thread.
    struct UpdateInfo: Codable, Equatable { let version: String; let pageUrl: String; let notes: String; let assetName: String?; let assetUrl: String?; let assetSize: UInt64; let assetDigest: String? }
    #if DEBUG
    /// TL_FAKE_UPDATE: a made-up newer release, to see the prompt (a local build never checks).
    static var fakeUpdate: UpdateInfo? {
        guard ProcessInfo.processInfo.environment["TL_FAKE_UPDATE"] != nil else { return nil }
        return UpdateInfo(version: "9.9.9", pageUrl: "https://github.com/XGWYTWGDYU/TwimShelf/releases",
                          notes: (["## What's new"] + (1...12).map { "- Change \($0): a line of the release's text, long enough to wrap in a narrow window" }).joined(separator: "\n"),
                          assetName: nil, assetUrl: nil, assetSize: 0, assetDigest: nil)
    }
    #endif
    /// Who asks, and what this device remembers of earlier checks: the core decides whether it is
    /// time to look and whether the version is offered (`update::Ask`). Times in Unix ms.
    struct UpdateAsk { let manual: Bool; let lastCheck: Int64; let skipped: String? }
    struct UpdateCheckResult: Decodable { let checked: Bool; let info: UpdateInfo? }
    static func checkUpdate(repo: String, current: String, suffixes: [String], ask: UpdateAsk) throws -> UpdateCheckResult {
        // the native apps' own releases (apple-v<version>), as the version in project.yml
        struct Q: Encodable { let repo: String; let current: String; let suffixes: [String]; let flutter = false; let product = "apple"; let manual: Bool; let lastCheck: Int64; let skipped: String? }
        return try call(tl_update_check(json(Q(repo: repo, current: current, suffixes: suffixes, manual: ask.manual, lastCheck: ask.lastCheck, skipped: ask.skipped))), as: UpdateCheckResult.self)
    }
    /// At launch: what earlier updates left in the download folder goes. Off the main thread.
    static func tidyUpdates(in dir: URL) { try? callUnit(tl_update_tidy(dir.path)) }
    /// Downloads and checks the release's installer; its file.
    static func downloadUpdate(_ info: UpdateInfo, into dir: URL) throws -> URL {
        URL(fileURLWithPath: try call(tl_update_download(json(info), dir.path), as: String.self))
    }

    /// 存储空间 by group (`storage.group.<key>`). Walks folders: call it off the main thread.
    struct StorageGroup: Codable, Hashable { let key: String; let bytes: UInt64; let files: UInt64 }
    struct StorageUsage: Codable { let groups: [StorageGroup]; let total: UInt64 }
    static func storageUsage(extra: [(key: String, url: URL)]) throws -> StorageUsage {
        struct P: Encodable { let key: String; let path: String }
        return try call(tl_storage_usage(json(extra.map { P(key: $0.key, path: $0.url.path) })), as: StorageUsage.self)
    }
    /// One group of `storageUsage`, measured on its own (a page fills in as each comes).
    static func storageGroup(_ key: String, extra: [(key: String, url: URL)]) throws -> StorageGroup {
        struct P: Encodable { let key: String; let path: String }
        return try call(tl_storage_group(key, json(extra.map { P(key: $0.key, path: $0.url.path) })), as: StorageGroup.self)
    }
    /// Clears groups of 存储空间 (thumbnails, cache, bin) among the app's own places; what stayed and
    /// why (`reason` nil: used within the last hour; the bin has no path).
    struct StorageKept: Decodable { let path: String; let reason: String? }
    static func storageClear(_ keys: Set<String>, extra: [(key: String, url: URL)]) throws -> [StorageKept] {
        struct P: Encodable { let key: String; let path: String }
        return try call(tl_storage_clear(json(Array(keys)), json(extra.map { P(key: $0.key, path: $0.url.path) })), as: [StorageKept].self)
    }
    /// Deletes posts, media, tags and sync state; AI models only when `includeModels`.
    static func wipe(includeModels: Bool) throws { try callUnit(tl_wipe(includeModels)) }

    /// Preferences that belong to the AI models (kept when models are kept).
    static let aiPreferenceKeys = ["ai.tagger.id", "ai.autotag"]

    // MARK: Models (standard Hugging Face / MLX folders)

    struct ModelInfo: Codable, Hashable {
        let id: String
        let repo: String?
        let modelType: String?
        let vision: Bool
        let bytes: UInt64
        let path: String
        var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    }
    struct ModelDownloadStatus: Codable { let repo: String; let running: Bool; let totalBytes: UInt64; let doneBytes: UInt64; let file: String; let error: String?; let finished: Bool }
    struct MediaRef: Codable, Hashable { let mediaId: String; let path: String; let kind: String; var text: String? = nil }

    static func setModelsDirectory(_ url: URL) { try? callUnit(tl_set_models_dir(url.path)) }
    /// Where models come from: `huggingface` or `modelscope` (kept beside the models).
    static func modelSource() -> String { (try? call(tl_model_source(), as: String.self)) ?? "huggingface" }
    static func setModelSource(_ name: String) { try? callUnit(tl_set_model_source(name)) }
    static func modelStatus() -> ModelDownloadStatus? { (try? call(tl_model_status(), as: ModelDownloadStatus?.self)) ?? nil }
    static func cancelModelDownload() { tl_model_cancel() }
    /// A model download left unfinished by a quit or crash; downloading it again continues.
    struct InterruptedModel: Decodable { let repo: String; let bytes: UInt64 }
    static func interruptedModels() -> [InterruptedModel] { (try? call(tl_models_interrupted(), as: [InterruptedModel].self)) ?? [] }
    static func installedModels() -> [ModelInfo] { (try? call(tl_models_installed(), as: [ModelInfo].self)) ?? [] }
    static func deleteModel(_ id: String) throws { try callUnit(tl_model_delete(id)) }

    // MARK: Model store (Hugging Face, through the core)

    struct HubDevice: Decodable, Hashable { let memoryBytes: UInt64?; let freeBytes: UInt64?; let mobile: Bool; var gpu: String? = nil; var noGpu: Bool? = nil }
    struct HubRepo: Decodable, Hashable {
        let repo: String; let format: String; let architecture: String?; let params: UInt64?; let downloads: UInt64; let likes: UInt64
        let license: String?; let sha: String?; let claimsUncensored: Bool; let estimatedBytes: UInt64?; let tier: String
    }
    struct HubHidden: Decodable, Hashable { let repo: String; let reason: String }
    struct HubPage: Decodable { let device: HubDevice; let items: [HubRepo]; let hidden: [HubHidden]; let next: String? }
    struct HubVariant: Decodable, Hashable { let label: String; let weights: String?; let projector: String?; let bytes: UInt64; let tier: String; let suggested: Bool; let enoughSpace: Bool; let folder: String }
    struct HubSkipped: Decodable, Hashable { let name: String; let reason: String }
    struct HubDetail: Decodable { let repo: HubRepo; let revision: String; let variants: [HubVariant]; let skipped: [HubSkipped]; let problem: String? }
    struct HubInstall: Encodable { let format: String; let repo: String; let revision: String?; let weights: String?; let projector: String?; let bytes: UInt64; let folder: String }

    static func hubDevice() -> HubDevice? { try? call(tl_hub_device(), as: HubDevice.self) }
    /// Network: off the main thread.
    static func hubSearch(format: String, query: String, uncensored: Bool, next: String?) throws -> HubPage {
        struct Q: Encodable { let format: String; let query: String; let uncensored: Bool; let next: String? }
        return try call(tl_hub_search(json(Q(format: format, query: query, uncensored: uncensored, next: next))), as: HubPage.self)
    }
    /// Network: off the main thread.
    static func hubRepo(format: String, repo: String) throws -> HubDetail { try call(tl_hub_repo(format, repo), as: HubDetail.self) }
    static func hubInstall(_ r: HubInstall) throws { try callUnit(tl_hub_install(json(r))) }

    // MARK: AI tagging

    /// Media that no model has analysed yet.
    static func aiPending(limit: Int) -> [MediaRef] { (try? call(tl_ai_pending(Int64(limit)), as: [MediaRef].self)) ?? [] }
    struct AiFailure: Decodable, Hashable { let mediaId: String; let model: String; let attempts: Int; let reason: String; let at: Int }
    /// Media this device gave up analysing (live, not analysed by any device), newest first.
    static func aiFailures() -> [AiFailure] { (try? call(tl_ai_failures(), as: [AiFailure].self)) ?? [] }
    static func aiFailuresClear() { _ = try? call(tl_ai_failures_clear(), as: Int.self) }
    /// A setting shared by every device of the sync account (nil = the default).
    // MARK: tagging with a vision model (core/src/ai): the core prepares the picture, asks the
    // model (MLX here, through TLLocalAI.CoreBridge, or a service) and reads the tags out of its reply

    /// Why the core could not tag a picture.
    struct AIFailure: LocalizedError {
        let kind: String
        let status: Int?
        let detail: String
        /// The model or the device, not the picture: the run stops, nothing is counted against it.
        var isDeviceProblem: Bool { ["noGpu", "noModel", "engine"].contains(kind) }
        var errorDescription: String? {
            let label: String = switch kind {
            case "badUrl": L("models.external.err.url")
            case "http": L("models.external.err.status", status ?? 0)
            case "noModel": L("models.external.err.noModel")
            case "empty", "invalidResponse": L("models.external.err.empty")
            case "unreadable": L("ai.err.unreadable")
            case "badTags": L("ai.err.badReply")
            case "noTags": L("ai.err.noTags")
            case "noGpu": L("ai.err.noGpu")
            default: L("common.notDone")
            }
            return detail.isEmpty ? label : L("format.labelValue", label, detail)
        }
    }

    private static func aiCall(_ p: UnsafeMutablePointer<CChar>?) throws -> Any? {
        guard let p else { throw CoreError(message: "core returned nothing") }
        defer { tl_string_free(p) }
        let o = try JSONSerialization.jsonObject(with: Data(bytes: p, count: strlen(p))) as? [String: Any] ?? [:]
        if let a = o["ai"] as? [String: Any] {
            throw AIFailure(kind: a["kind"] as? String ?? "engine", status: a["status"] as? Int, detail: a["detail"] as? String ?? "")
        }
        if let e = o["error"] as? String { throw CoreError(message: e) }
        return o["ok"]
    }

    /// The tags for one picture (core/src/ai/mod.rs `TagRequest`). Blocks: never on the main thread.
    static func aiTag(_ request: [String: Any]) throws -> [String] {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let ok = try aiCall(tl_ai_tag(json)) as? [String: Any]
        return ok?["tags"] as? [String] ?? []
    }

    static func aiCancel(_ job: String) { tl_ai_cancel(job) }

    // the queue (core/src/tagging/mod.rs): `AutoTagger` is its face here

    struct TaggingStatus: Decodable {
        struct Failure: Decodable { let message: String }
        struct Want: Decodable { let mediaId: String; let path: String; let kind: String }
        let version: UInt64; let running: Bool; let outcome: String; let title: String; let scope: String?
        let done: Int; let total: Int; let path: String?; let kind: String?
        let error: Failure?; let wants: Want?; let written: UInt64
    }
    /// Reads the library: off the main thread.
    static func taggingStart(_ start: [String: Any]) throws -> TaggingStatus {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: start), as: UTF8.self)
        return try call(tl_tagging_start(json), as: TaggingStatus.self)
    }
    enum TaggingStep: String { case stop, cancel, pause, resume, hold, release, autoOff = "auto_off" }
    static func taggingControl(_ step: TaggingStep) { _ = try? call(tl_tagging_control(step.rawValue), as: TaggingStatus.self) }
    /// Once it is past `seen`, or after `wait` milliseconds (blocks meanwhile). Whoever asks answers `wants`.
    static func taggingStatus(seen: UInt64 = 0, wait: UInt32 = 0) -> TaggingStatus? { try? call(tl_tagging_status(seen, wait, true), as: TaggingStatus.self) }
    static func taggingFrame(_ mediaId: String, _ picture: URL?) { try? callUnit(tl_tagging_frame(mediaId, picture?.path ?? "")) }

    /// The models a service offers.
    static func aiServiceModels(_ service: [String: Any]) throws -> [String] {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: service), as: UTF8.self)
        return try aiCall(tl_ai_service_models(json)) as? [String] ?? []
    }

    static func setting(_ key: String) -> String? { (try? decodeOk(tl_setting(key), as: String?.self)) ?? nil }
    static func setSetting(_ key: String, _ value: String?) {
        let p = value.map { v in v.withCString { tl_set_setting(key, $0) } } ?? tl_set_setting(key, nil)
        _ = try? decodeOk(p, as: Optional<Int>.self)
    }

    /// The default tagging prompt in a language (the core's core/prompts/<language>.txt).
    /// What runs in the background, a card per kind of work (core/src/activity.rs).
    static func activity() -> [CoreActivity] { (try? call(tl_activity(), as: [CoreActivity].self)) ?? [] }

    /// The services the person added, the same on every device of the account (core/src/ai/services.rs).
    static func aiServices() -> [ExternalModel] { (try? call(tl_ai_services(), as: [ExternalModel].self)) ?? [] }
    static func aiServiceSave(_ m: ExternalModel) throws { try callUnit(tl_ai_service_save(json(m))) }
    /// What a service's key is bound to; nil: its address cannot be asked.
    static func aiServiceOrigin(_ m: ExternalModel) -> String? {
        struct Checked: Decodable { let origin: String }
        guard let p = tl_ai_service_check(json(m)) else { return nil }
        defer { tl_string_free(p) }
        return (try? decoder.decode(Envelope<Checked>.self, from: Data(bytes: p, count: strlen(p))))?.ok?.origin
    }
    /// Removes a service and its prompt (its key goes first).
    static func aiServiceRemove(_ id: String) { try? callUnit(tl_ai_service_remove(id)) }
    static func aiPrompt(_ model: String) -> AIEngine.Prompt? { try? call(tl_ai_prompt(model, L10n.coreLanguage), as: AIEngine.Prompt.self) }
    static func aiPromptSave(_ p: AIEngine.Prompt, forModel model: String) { try? callUnit(tl_ai_prompt_save(model, json(p))) }
    /// The tagger to use here: `current` while it is there, else one of the installed (nil: none).
    static func aiTagger(_ current: String?, memoryGB: UInt32) -> String? { (try? decodeOk(tl_ai_tagger(current ?? "", memoryGB), as: String?.self)) ?? nil }
    static func aiDefaultPrompt(_ lang: String) -> AIEngine.Prompt? { try? call(tl_ai_default_prompt(lang), as: AIEngine.Prompt.self) }
    static func aiCounts() -> (done: Int, total: Int) {
        let v = (try? call(tl_ai_counts(), as: [Int].self)) ?? [0, 0]
        return (v.first ?? 0, v.last ?? 0)
    }
    /// Applies a model's labels. `replaceOld` removes unendorsed AI tags it did not propose again;
    /// tags you added or endorsed are never removed.
    static func epoch() throws -> UInt64 { try call(tl_epoch(), as: UInt64.self) }
    static func aiApply(mediaId: String, model: String, labels: [String], replaceOld: Bool = false, epoch: UInt64? = nil) throws {
        struct A: Encodable { let mediaId: String; let model: String; let labels: [String]; let replaceOld: Bool; let epoch: UInt64 }
        try callUnit(tl_ai_apply(String(decoding: try encoder.encode(A(mediaId: mediaId, model: model, labels: labels, replaceOld: replaceOld, epoch: try epoch ?? Core.epoch())), as: UTF8.self)))
    }

    static func fxAPIURL(for link: String) -> URL? {
        guard let p = tl_fx_api_url(link) else { return nil }
        defer { tl_string_free(p) }
        return URL(string: String(cString: p))
    }

    // MARK: Optimize storage (offloading)

    enum OffloadPolicy: Codable, Equatable {
        case lowDisk(minFree: UInt64)
        case target(bytes: UInt64)

        enum CodingKeys: String, CodingKey { case mode, minFree, bytes }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            let mode = try c.decode(String.self, forKey: .mode)
            if mode == "target" {
                self = .target(bytes: try c.decode(UInt64.self, forKey: .bytes))
            } else {
                self = .lowDisk(minFree: try c.decode(UInt64.self, forKey: .minFree))
            }
        }
        func encode(to e: Encoder) throws {
            var c = e.container(keyedBy: CodingKeys.self)
            switch self {
            case .lowDisk(let minFree):
                try c.encode("low_disk", forKey: .mode)
                try c.encode(minFree, forKey: .minFree)
            case .target(let bytes):
                try c.encode("target", forKey: .mode)
                try c.encode(bytes, forKey: .bytes)
            }
        }
    }

    struct OffloadStatus: Decodable, Equatable {
        let offloading: Bool
        let policy: OffloadPolicy
        let offloaded: Int
        let offloadedBytes: UInt64
        let fullApps: Int
        let fullServer: Bool
        let canSwitchOn: Bool
        /// Originals not here (offloaded, or still coming back after switching off): no backup then.
        var away: Int? = nil
        /// Too few devices that keep every original were seen: nothing more is removed here.
        var fewFull = false
        /// Why no backup can be made here now: offloading, coming_back.
        var noBackup: String? = nil
        /// Worth showing outside an account: it is on, or originals are elsewhere.
        var matters = false
    }

    struct OffloadSwitchResult: Decodable, Equatable {
        let switched: Bool?
        let reason: String?
        let fullApps: Int?
        let fullServer: Bool?
        let needed: UInt64?
        let free: UInt64?
        var didSwitch: Bool { switched == true }
    }

    struct OffloadRunResult: Decodable, Equatable {
        let previewsMade: Int
        let removed: Int
        let freedBytes: UInt64
        let stillNeeded: UInt64
    }

    struct MediaEnsureStatus: Decodable, Equatable {
        let state: String
        let size: UInt64
        let done: UInt64
        let error: String?
        var isRunning: Bool { state == "running" }
        var isDone: Bool { state == "done" }
        var isUnavailable: Bool { state == "unavailable" }
        var progress: Double? { size > 0 ? min(1, max(0, Double(done) / Double(size))) : nil }
    }

    struct MediaViewPath: Decodable, Equatable {
        let path: String
        let original: Bool
        var url: URL { URL(fileURLWithPath: path) }
    }

    static func offloadStatus() -> OffloadStatus? { try? call(tl_offload_status(), as: OffloadStatus.self) }
    /// Of `ids`, those whose original is on the account's other devices (fetched before an export).
    static func originalsAway(_ ids: [String]) -> [String] { (try? call(tl_originals_away(json(ids)), as: [String].self)) ?? [] }
    static func offloadSwitch(_ on: Bool) throws -> OffloadSwitchResult { try call(tl_offload_switch(on), as: OffloadSwitchResult.self) }
    static func offloadSetPolicy(_ policy: OffloadPolicy) throws { try callUnit(tl_offload_set_policy(json(policy))) }
    /// Runs one pass of the space policy (makes previews, then evicts LRU). Blocking: call off the main thread.
    static func offloadRun() throws -> OffloadRunResult { try call(tl_offload_run(), as: OffloadRunResult.self) }
    static func mediaEnsure(_ mediaId: String) throws { try callUnit(tl_media_ensure(mediaId)) }
    static func mediaEnsureStatus(_ mediaId: String) -> MediaEnsureStatus? { (try? decodeOk(tl_media_ensure_status(mediaId), as: MediaEnsureStatus?.self)) ?? nil }
    static func mediaEnsureCancel(_ mediaId: String) { tl_media_ensure_cancel(mediaId) }
    static func mediaHold(_ mediaId: String, held: Bool) { tl_media_hold(mediaId, held) }
    static func mediaUsed(_ mediaId: String) { _ = try? callUnit(tl_media_used(mediaId)) }
    static func mediaViewPath(_ mediaId: String) -> MediaViewPath? { (try? decodeOk(tl_media_view_path(mediaId), as: MediaViewPath?.self)) ?? nil }
    static func storePoster(mediaId: String, picturePath: String) throws { try callUnit(tl_store_poster(mediaId, picturePath)) }
}
