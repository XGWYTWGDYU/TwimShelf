import Foundation

/// Which tags a search looks at: mine, the AI's, either ("both"), or both at once ("common").
enum SearchScope: String, Codable, CaseIterable { case mine, ai, both, common }
enum MediaKind: String, Codable { case photo, video }

/// `PackedFeed` of the core (core/src/library/feed.rs): posts and tag lists once, media referring to
/// them by position.
struct PackedFeed: Decodable {
    struct Post: Decodable {
        let id: String
        let text: String?
        let authorName: String?
        let screenName: String?
        let url: String?
        let createdAt: String?
        let recent: Bool
        var album: Bool? = nil
        enum CodingKeys: String, CodingKey { case id, text, authorName = "author_name", screenName = "screen_name", url, createdAt = "created_at", recent, album }
    }
    /// [label, origin, models]
    struct Tag: Decodable {
        let view: TagView
        init(from d: Decoder) throws {
            var c = try d.unkeyedContainer()
            view = TagView(label: try c.decode(String.self), origin: try c.decode(UInt8.self), models: try c.decode([String].self))
        }
    }
    /// [media id, post, ordinal, kind, path below root, tag list, damage, width, height, favorite]
    struct Media: Decodable {
        let id: String, post: Int, ordinal: Int, kind: String, path: String, tags: Int, bad: String, width: Int, height: Int, favorite: Bool
        init(from d: Decoder) throws {
            var c = try d.unkeyedContainer()
            id = try c.decode(String.self); post = try c.decode(Int.self); ordinal = try c.decode(Int.self)
            kind = try c.decode(String.self); path = try c.decode(String.self); tags = try c.decode(Int.self); bad = try c.decode(String.self)
            width = try c.decode(Int.self); height = try c.decode(Int.self)
            favorite = c.isAtEnd ? false : ((try? c.decode(Bool.self)) ?? false)
        }
    }
    let root: String
    let posts: [Post]
    let tagLists: [[Tag]]
    let media: [Media]
    let offloaded: [Int]?
    // Keys spelled out, and read without the decoder's snake-case conversion (see `Core.feed`).
    enum CodingKeys: String, CodingKey { case root, posts, tagLists = "tag_lists", media, offloaded }

    var items: [FeedItem] {
        let lists = tagLists.map { $0.map(\.view) }
        let off = Set(offloaded ?? [])
        return media.enumerated().map { idx, m in
            let p = posts[m.post]
            return FeedItem(mediaId: m.id, postId: p.id, ordinal: m.ordinal, kind: m.kind == "v" ? .video : .photo,
                            path: m.path.hasPrefix("/") ? m.path : root + m.path,
                            text: p.text, authorName: p.authorName, screenName: p.screenName, url: p.url,
                            tags: lists[m.tags], createdAt: p.createdAt, bad: m.bad.isEmpty ? nil : m.bad, recent: p.recent, album: p.album, favorite: m.favorite, offloaded: off.contains(idx) ? true : nil, width: m.width, height: m.height)
        }
    }
}

struct TagView: Codable, Hashable {
    let label: String
    let origin: UInt8
    /// AI models (folder ids) that proposed this tag.
    var models: [String] = []
    var isUser: Bool { origin & 1 != 0 }
    var isAI: Bool { origin & 2 != 0 }
}

struct FeedItem: Codable, Hashable {
    let mediaId: String
    let postId: String
    let ordinal: Int
    let kind: MediaKind
    let path: String
    let text: String?
    let authorName: String?
    let screenName: String?
    let url: String?
    var tags: [TagView]
    /// When the post was published, as its source wrote it (`PostDate` reads it).
    var createdAt: String? = nil
    /// Why the file is damaged ("missing", "hash", "decode"), when verification failed.
    var bad: String? = nil
    /// The post is "最近添加": batch-downloaded from a bookmarks JSON in the last 5 days.
    var recent: Bool? = nil
    var isRecent: Bool { recent ?? false }
    /// Brought in through a share extension (从相册导入).
    var album: Bool? = nil
    var isAlbum: Bool { album ?? false }
    /// Marked as a favorite.
    var favorite: Bool? = nil
    var isFavorite: Bool { favorite ?? false }
    /// Original is stored on other devices (optimize storage); only the preview is on this device.
    var offloaded: Bool? = nil
    var isOffloaded: Bool { offloaded ?? false }
    /// Size as displayed, 0 until read from the file.
    var width = 0
    var height = 0
    var fileURL: URL { URL(fileURLWithPath: path) }
    /// A loose media: imported on its own, without a post (no text, author or link).
    var isLoose: Bool { postId.hasPrefix("loose:") }
    /// There is a post to download this media from again: its link, or an id that makes one.
    var canRedownload: Bool { url != nil || (!postId.isEmpty && postId.allSatisfy(\.isASCII) && postId.allSatisfy(\.isNumber)) }
    /// Value for the "only this author" filter: the @handle, or the display name without one.
    var authorKey: String? { screenName ?? authorName }
    var authorDisplay: String { screenName.map { "@\($0)" } ?? authorName ?? L("common.unknownAuthor") }
    /// Badge text for a media that failed verification.
    var badText: String? {
        switch bad {
        case nil: nil
        case "not_media": kind == .video ? L("bad.notVideo") : L("bad.notPhoto")
        case "decode": L("bad.decode")
        case "missing": L("bad.missing")
        default: L("bad.damaged")
        }
    }
}

struct FolderOverview: Decodable, Equatable {
    struct Folder: Decodable, Hashable {
        let name: String
        let count: Int
        let videos: Int
        let coverId: String?
        let coverPath: String?
        let coverVideo: Bool
    }
    let folders: [Folder]
    let photos: Int
    let videos: Int
}

/// Reviewed = carries a tag you added or endorsed.
enum ReviewFilter: String, Codable { case any, unreviewed, reviewed }

/// Extra feed filters, all of which must hold.
struct FeedFilter: Codable, Equatable {
    var author: String? = nil
    var labels: [String] = []
    var review: ReviewFilter = .any
    var folder: String? = nil
    var looseOnly = false
    /// Only media brought in through a share extension (从相册导入).
    var albumOnly = false
    /// Only favorited media.
    var favoriteOnly = false
    /// Only "最近添加" posts.
    var recentOnly = false
    /// Only photos or only videos.
    var kind: MediaKind? = nil
    /// Words written with a minus: media containing any of them in a searched field are left out.
    var excludeTerms: [String] = []
    /// Which tag origins count (1 = only mine, 2 = only AI, 3 = both), when a scope has a minus.
    var origins: [UInt8]? = nil
    var excludeFolders: [String] = []
    var excludeRecent = false
    var excludeLoose = false
    var excludeFavorite = false
    /// Conditions without words ("共同", "用户"): something in one of these fields (a tag that
    /// counts, post text, an author). All off: nothing.
    var require: SearchFields? = nil
    var isEmpty: Bool { self == FeedFilter() }
}

/// The photo grids' order (`FeedRequest.sort`): the library's own, or posts by when they were
/// added or published, newest or oldest first (core: `rules::FeedSort`).
enum FeedSort: String, Encodable {
    case none, addedNewest = "added_newest", addedOldest = "added_oldest", postedNewest = "posted_newest", postedOldest = "posted_oldest"
}

struct FeedRequest: Encodable {
    var terms: [String] = []
    var scope: SearchScope = .both
    /// nil: the core keeps a stable order and the app shuffles with the system RNG.
    var seed: UInt64? = nil
    var newestFirst = false
    /// The photo grids' order (instead of `seed` and `newestFirst`).
    var sort: FeedSort = .none
    var fields = SearchFields.saved
    var filter = FeedFilter()
    /// Post cards: a post found through any of its media comes with all of them.
    var wholePosts = false
}

/// Which parts of a post a search term may match (any enabled field counts).
struct SearchFields: Codable, Equatable {
    var tags = true
    var text = false
    var author = false

    static var saved: SearchFields {
        get { (UserDefaults.standard.data(forKey: "search.fields")).flatMap { try? JSONDecoder().decode(SearchFields.self, from: $0) } ?? SearchFields() }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "search.fields") }
    }

}

struct ImportIssue: Codable, Hashable {
    let category: String
    let path: String
    let reason: String
    let sameAs: String?
    /// For a duplicate: the library's media with the same content.
    var mediaId: String? = nil
    var isFile: Bool { !category.hasPrefix("post_") }
    /// What exporting the files unchanged writes (a duplicate is in the library already).
    var isExported: Bool { isFile && category != "duplicate" && category != "unsafe_path" }
    static func title(_ c: String) -> String {
        switch c {
        case "not_media": L("import.cat.not_media"); case "unsupported": L("import.cat.unsupported"); case "unreadable": L("import.cat.unreadable")
        case "duplicate": L("import.cat.duplicate"); case "in_bin": L("import.cat.in_bin"); case "ignored_location": L("import.cat.ignored_location")
        case "unsafe_path": L("import.cat.unsafe_path"); case "post_not_imported": L("import.cat.post_not_imported"); case "post_hidden": L("import.cat.post_hidden")
        case "post_merged": L("import.cat.post_merged"); case "post_text_truncated": L("import.cat.post_text_truncated"); default: L("sidebar.other")
        }
    }
    /// Display order of categories.
    static let order = ["not_media", "unsupported", "unreadable", "ignored_location", "unsafe_path", "duplicate", "in_bin", "post_not_imported", "post_hidden", "post_merged", "post_text_truncated"]
}

/// A file an import found already in the library, and the library's media of that content
/// (`item` nil: no longer live — in the recycle bin or deleted since).
struct ImportDuplicate: Identifiable {
    let index: Int
    let path: String
    let mediaId: String
    let item: FeedItem?
    var id: Int { index }
    /// The imported file's name.
    var name: String { (path as NSString).lastPathComponent }
    /// The file to look at: the original, or its preview when the original is on other devices.
    var viewURL: URL? {
        guard let item else { return nil }
        if !item.isOffloaded, FileManager.default.fileExists(atPath: item.path) { return item.fileURL }
        return Core.mediaViewPath(item.mediaId)?.url
    }
}

struct ImportReport: Codable {
    let posts: Int; let media: Int; let skipped: [String]
    var deleted: Int? = 0; var duplicateMedia: Int? = 0; var mergedPosts: Int? = 0; var postsWithoutMedia: Int? = 0
    var entries: Int? = 0; var systemFiles: Int? = 0; var sidecars: Int? = 0; var newMedia: Int? = 0; var folders: Int? = 0
    var issues: [ImportIssue]? = []
    var reportFile: String? = nil
    var source: String? = nil
    var folder: String? = nil
    var folderAdded: Int? = 0
    /// Backup restore: media put back into the bin, rename rules and empty folders restored.
    var toBin: Int? = 0; var renamesRestored: Int? = 0; var foldersRestored: Int? = 0
    /// Why it stopped short with something it can still do later: keep the source, try again.
    var incomplete: String? = nil

    /// Issues grouped by category, in display order.
    var grouped: [(category: String, items: [ImportIssue])] {
        let all = issues ?? []
        return ImportIssue.order.compactMap { c in let v = all.filter { $0.category == c }; return v.isEmpty ? nil : (c, v) }
    }

    /// Summary for alerts: what was read, what the library gained, and every kind of problem.
    var summary: String {
        var t = L("import.summary.read", entries ?? 0, sidecars ?? 0, systemFiles ?? 0)
        t += L("import.summary.added", posts - (mergedPosts ?? 0) - (postsWithoutMedia ?? 0), newMedia ?? media)
        for (c, items) in grouped { t += L("import.summary.issue", ImportIssue.title(c), items.count) }
        if let f = folder { t += L("import.summary.folder", f, folderAdded ?? 0) }
        if (toBin ?? 0) > 0 { t += L("import.summary.toBin", toBin ?? 0) }
        if (renamesRestored ?? 0) + (foldersRestored ?? 0) > 0 { t += L("import.summary.restored", renamesRestored ?? 0, foldersRestored ?? 0) }
        if (issues ?? []).isEmpty { t += L("import.summary.allOK") } else { t += L("import.summary.canView") }
        return t
    }
}

struct ImportProgress: Codable { let outcome: String; let running: Bool; let kind: String; let foldersDone: Int; let foldersTotal: Int; let filesDone: Int; let issues: Int; let current: String?; var waiting: Bool? = false }

struct ExportReport: Codable {
    let posts: Int; let media: Int; let bytes: UInt64
    var trashed: Int? = 0
    /// Media left out (file missing on this device, or damaged), each with the reason.
    var skipped: [ExportSkip]? = []
}
struct ExportSkip: Codable, Hashable { let mediaId: String; let postId: String; let reason: String }

extension ExportReport {
    /// Every media left out, each with its post and reason (the first 15, then how many more);
    /// empty when nothing was left out.
    var skippedText: String {
        let skipped = self.skipped ?? []
        guard !skipped.isEmpty else { return "" }
        var t = L("export.skipped", skipped.count)
        for s in skipped.prefix(15) { t += L("export.skip.line", s.postId.hasPrefix("loose:") ? L("card.loose") : L("common.post", s.postId), s.mediaId.prefix(10), s.reason) }
        if skipped.count > 15 { t += L("export.skip.more", skipped.count - 15) }
        return t
    }
}
struct ExportProgress: Codable { let running: Bool; let done: Int; let total: Int; let bytes: UInt64 }
struct TagCount: Codable, Hashable { let label: String; let count: Int; let user: Int; let ai: Int }
struct LibraryStats: Codable, Equatable {
    let posts: Int; let photos: Int; let videos: Int; let tags: Int; let pendingJobs: Int; let failedJobs: Int; var trashed: Int? = 0; var bad: Int? = 0
    /// Sync records made by a newer app version on another device (kept and passed on; applied after updating this one).
    var newerOps: Int? = 0
    static let newerOpsText = L("sync.newerOps")
}

struct TrashItem: Codable, Hashable {
    let mediaId: String
    let postId: String
    let ordinal: Int
    let kind: MediaKind
    let path: String
    let text: String?
    let authorName: String?
    let screenName: String?
    let url: String?
    var tags: [TagView]
    let trashedAtMs: UInt64
    var fileURL: URL { URL(fileURLWithPath: path) }
    var trashedAt: Date { Date(timeIntervalSince1970: Double(trashedAtMs) / 1000) }
    var asFeedItem: FeedItem { FeedItem(mediaId: mediaId, postId: postId, ordinal: ordinal, kind: kind, path: path, text: text, authorName: authorName, screenName: screenName, url: url, tags: tags) }
}

enum TrashGroups {
    /// Bin entries grouped by post (media in post order), in the order the bin lists them (most
    /// recently deleted first). Loose media have their own post, so they stand alone.
    static func group(_ items: [TrashItem]) -> [[TrashItem]] {
        var order: [String] = []
        var byPost: [String: [TrashItem]] = [:]
        for it in items {
            if byPost[it.postId] == nil { order.append(it.postId) }
            byPost[it.postId, default: []].append(it)
        }
        return order.map { byPost[$0]!.sorted { $0.ordinal < $1.ordinal } }
    }
}

/// What an export carries besides media and post text.
struct ExportOptions: Encodable, Equatable {
    /// Tags (origins, AI models) and analysed-by records.
    var tags = true
    /// Folder memberships.
    var folders = true
    /// A plain zip of the media, all at its root and named after their post, readable without this app.
    var mediaOnly = false
}

enum DownloadRoute: String, Codable, CaseIterable { case auto, fx, cookie }

struct DownloadRequest: Encodable {
    var urls: [String]
    var concurrency = 3
    var intervalMs: UInt64 = 500
    var route: DownloadRoute = .auto
    /// Explicit links: media of these posts in the recycle bin or deleted come back.
    var revive = false
    /// Put the downloaded posts (also ones already in the library) into this folder.
    var folder: String? = nil
    /// Mark newly downloaded posts "最近添加" (batch download from a bookmarks JSON).
    var markRecent = false
}

struct DownloadStatus: Decodable {
    let outcome: String
    let paused: Int
    var outcomeText: String {
        switch outcome { case "succeeded": L("download.done"); case "partial": L("download.partial"); case "failed": L("models.downloadFailed"); case "cancelled": L("download.cancelled"); case "paused": L("download.paused"); case "running": L("settings.downloading"); default: paused > 0 ? L("download.paused") : L("download.notYet") }
    }
    let running: Bool
    let total: Int
    let done: Int
    let skipped: Int
    let failed: Int
    let active: [String]
    let errors: [[String]]
    let generation: UInt64
    /// Most recently stored media files (newest last).
    let recent: [String]
    var finished: Int { done + skipped + failed }
}

/// A link that failed (`tl_download_failures`): kept until retried or removed.
struct FailedLink: Decodable, Hashable {
    let url: String
    /// A code: private, maybe_private, needs_cookie, cookie_rejected, gone, no_media,
    /// rate_limited, network, bad_link, other.
    let reason: String
    let message: String
    /// When it failed (Unix seconds).
    let at: Int64
    private static let known: Set<String> = ["private", "maybe_private", "needs_cookie", "cookie_rejected", "gone", "no_media", "rate_limited", "network", "bad_link"]
    private var code: String { Self.known.contains(reason) ? reason : "other" }
    // i18n-keys: download.reason.*
    var title: String { L("download.reason." + code) }
    var hint: String { L("download.reason." + code + ".hint") }
    /// Something the person can fix in the account cookies (shown with a way there).
    var needsCookie: Bool { ["private", "maybe_private", "needs_cookie", "cookie_rejected"].contains(code) }
    var symbol: String {
        switch code {
        case "private", "maybe_private", "needs_cookie", "cookie_rejected": "lock.fill"
        case "gone": "trash.slash"
        case "no_media", "bad_link": "questionmark.circle"
        case "rate_limited": "hourglass"
        case "network": "wifi.exclamationmark"
        default: "exclamationmark.triangle.fill"
        }
    }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(at)) }
}

struct CoreError: Error, LocalizedError { let message: String; var errorDescription: String? { message } }
