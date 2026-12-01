import Foundation
#if os(iOS)
import UIKit
#endif

/// Random feed order drawn from the system's cryptographic random number generator
/// (`SystemRandomNumberGenerator`, i.e. arc4random). Each media gets a random rank the first
/// time it is seen and keeps it until the next reshuffle, so the order stays put while you tag,
/// delete or sync, and media that arrive later land at random positions.
struct FeedOrder {
    private var rank: [String: UInt64] = [:]
    private var rng = SystemRandomNumberGenerator()

    mutating func reshuffle() { rank.removeAll(keepingCapacity: true) }

    /// Posts in the order of `items` (which the core already put in order), each post's media in
    /// their order: the feed by when things were added.
    static func postsInPlace(_ items: [FeedItem]) -> [[FeedItem]] {
        var order: [String] = []
        var by: [String: [FeedItem]] = [:]
        for it in items {
            if by[it.postId] == nil { order.append(it.postId) }
            by[it.postId, default: []].append(it)
        }
        return order.map { by[$0]!.sorted { $0.ordinal < $1.ordinal } }
    }

    /// Posts, each with exactly one random rank (its own draw, never "the best of its media":
    /// that favoured posts with many media near the top), each post's media in their order.
    /// Nothing about the content (text, ids, hashes, dates) enters the order.
    mutating func posts(_ items: [FeedItem]) -> [[FeedItem]] {
        var by: [String: [FeedItem]] = [:]
        for it in items { by[it.postId, default: []].append(it) }
        var keyed: [(UInt64, [FeedItem])] = []
        keyed.reserveCapacity(by.count)
        for (post, media) in by {
            let k = "post:" + post
            let r: UInt64
            if let v = rank[k] { r = v } else { r = rng.next(); rank[k] = r }
            keyed.append((r, media.sorted { $0.ordinal < $1.ordinal }))
        }
        keyed.sort { $0.0 < $1.0 }
        return keyed.map(\.1)
    }

    mutating func apply(_ items: [FeedItem]) -> [FeedItem] {
        var keyed: [(UInt64, FeedItem)] = []
        keyed.reserveCapacity(items.count)
        for it in items {
            let r: UInt64
            if let v = rank[it.mediaId] { r = v } else { r = rng.next(); rank[it.mediaId] = r }
            keyed.append((r, it))
        }
        keyed.sort { $0.0 < $1.0 }
        return keyed.map(\.1)
    }
}

/// Library-wide view preferences shared by iOS and macOS.
enum LibraryPrefs {
    static let changed = Notification.Name("LibraryPrefsChanged")

    /// What ten taps on the icon in 关于 bring out stays out until ten more put it away: the
    /// maintenance rows there, 损坏或丢失 wherever it is offered, and 损坏 among the search words.
    static var aboutExtras: Bool {
        get { UserDefaults.standard.bool(forKey: "about.extras") }
        set {
            UserDefaults.standard.set(newValue, forKey: "about.extras")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// 浏览 by when things were added, newest first, instead of at random.
    static var feedByAdded: Bool {
        get { UserDefaults.standard.bool(forKey: "feed.sortByAdded") }
        set { UserDefaults.standard.set(newValue, forKey: "feed.sortByAdded") }
    }

    /// 排序方式 of the photo grids (图片, 视频, folders, …; the recycle bin keeps its own order):
    /// 默认 (the library's order), 添加时间 or 发布时间, each newest or oldest first. One choice
    /// for every grid, kept on this device; the same keys as the other versions.
    enum GridSortKey: String, CaseIterable { case none, added, posted }
    static let gridSortChanged = Notification.Name("GridSortChanged")
    static var gridSortKey: GridSortKey {
        get { UserDefaults.standard.string(forKey: "grid.sort").flatMap(GridSortKey.init(rawValue:)) ?? .none }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "grid.sort"); NotificationCenter.default.post(name: gridSortChanged, object: nil) }
    }
    static var gridSortNewest: Bool {
        get { UserDefaults.standard.object(forKey: "grid.sortNewest") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "grid.sortNewest"); NotificationCenter.default.post(name: gridSortChanged, object: nil) }
    }
    static var gridSort: FeedSort {
        switch gridSortKey {
        case .none: .none
        case .added: gridSortNewest ? .addedNewest : .addedOldest
        case .posted: gridSortNewest ? .postedNewest : .postedOldest
        }
    }
    static func gridSortTitle(_ k: GridSortKey) -> String {
        switch k { case .none: L("grid.sort.default"); case .added: L("grid.sort.added"); case .posted: L("grid.sort.posted") }
    }

    /// Group media by post in 浏览 and media grids (Settings → 浏览与播放).
    static var feedGrouped: Bool {
        get { UserDefaults.standard.object(forKey: "grouped") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "grouped")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// How many cards a row of 浏览 holds on a large screen, as a rough level for each
    /// orientation (0 fewer, 1 medium, 2 more): the exact count follows the width.
    static var cardDensityPortrait: Int {
        get { UserDefaults.standard.object(forKey: "feed.density.portrait") as? Int ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: "feed.density.portrait"); NotificationCenter.default.post(name: changed, object: nil) }
    }
    static var cardDensityLandscape: Int {
        get { UserDefaults.standard.object(forKey: "feed.density.landscape") as? Int ?? 1 }
        set { UserDefaults.standard.set(newValue, forKey: "feed.density.landscape"); NotificationCenter.default.post(name: changed, object: nil) }
    }
    static let densityNames = [L("cards.fewer"), L("cards.medium"), L("cards.more")]

    /// A phone held upright: one column of cards (少, the default) or two (多). A phone has no
    /// other choice (turned sideways, the width decides).
    static var phoneTwoColumns: Bool {
        get { UserDefaults.standard.bool(forKey: "feed.density.phone") }
        set { UserDefaults.standard.set(newValue, forKey: "feed.density.phone"); NotificationCenter.default.post(name: changed, object: nil) }
    }
    static let phoneDensityNames = [L("cards.fewer"), L("cards.more")]

    /// The columns of 浏览 for a width: one card per `base` points at 适中, wider cards at 少,
    /// narrower at 多 (the window's shape picks the portrait or the landscape level; a Mac has the
    /// one level, whatever the shape of its window).
    static func feedColumns(width: CGFloat, height: CGFloat, base: CGFloat, maxColumns: Int) -> Int {
        #if os(macOS)
        let level = cardDensityLandscape
        #else
        if UIDevice.current.userInterfaceIdiom == .phone && width <= height { return phoneTwoColumns ? 2 : 1 }
        let level = width > height ? cardDensityLandscape : cardDensityPortrait
        #endif
        let per = base * [1.35, 1.0, 0.72][min(max(level, 0), 2)]
        return max(1, min(maxColumns + (level == 2 ? 2 : 0), Int(width / per)))
    }

    /// Settings of features that are gone (整理 mode): removed from this device at every launch.
    /// The list only grows and costs one lookup per key, so a device that skips versions (or
    /// comes back years later) is cleaned the same way.
    static func removeRetired() {
        // filter.bad: 只看损坏 became the search word 损坏
        for k in ["triage.mode", "triage.filter", "triage.recentFolders", "home.backdrop", "filter.bad"] { UserDefaults.standard.removeObject(forKey: k) }
    }

    /// 视频禁用手势: the player leaves out the drags for seeking, volume and brightness (long press for
    /// speed and double tap for pause stay). Swiping sideways then turns to the next photo or video
    /// of the list, and dragging down closes the player, as in the photo viewer.
    static var playerGesturesOff: Bool {
        get { UserDefaults.standard.bool(forKey: "player.noGestures") }
        set { UserDefaults.standard.set(newValue, forKey: "player.noGestures") }
    }

    static var autoLandscape: Bool {
        get { UserDefaults.standard.bool(forKey: "player.autoLandscape") }
        set { UserDefaults.standard.set(newValue, forKey: "player.autoLandscape") }
    }

    /// Semantic / substring matching for search terms (Settings → 搜索). On by default, but only
    /// in effect (and only switchable) once a semantic search model is installed and chosen.
    static var fuzzySearch: Bool {
        get { semanticSearchAvailable && (UserDefaults.standard.object(forKey: "search.fuzzy") as? Bool ?? true) }
        set { UserDefaults.standard.set(newValue, forKey: "search.fuzzy"); NotificationCenter.default.post(name: changed, object: nil) }
    }

    /// A semantic search (embedding) model is installed and selected.
    static var semanticSearchAvailable: Bool { ModelStore.shared.activeEmbedder != nil }

    static let keepChoices: [(days: Int, title: String)] = [(7, L("trash.keep.7")), (30, L("trash.keep.30")), (90, L("trash.keep.90")), (365, L("trash.keep.365")), (0, L("trash.neverShort"))]
    static func keepTitle(_ d: Int) -> String { keepChoices.first { $0.days == d }?.title ?? L("trash.keep.days", d) }
}

