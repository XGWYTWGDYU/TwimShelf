import Foundation

/// 存储空间: the places only the app knows (itself, its caches) for `Core.storageUsage`, and how
/// every group is shown (iOS, iPadOS and the Mac share this).
enum StorageReport {
    /// Groups in the order the core reports them; the colour is a palette index.
    static let palette = ["app": 0, "photos": 1, "videos": 2, "previews": 9, "bin": 3, "database": 4, "libraryOther": 5, "models": 6, "thumbnails": 7, "cache": 8]

    static var extraPlaces: [(key: String, url: URL)] {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #if os(iOS)
        // the app's own caches folder, without the thumbnails (a group of their own)
        var v: [(key: String, url: URL)] = [("app", Bundle.main.bundleURL), ("thumbnails", caches.appendingPathComponent("GridThumbnails", isDirectory: true))]
        for u in (try? fm.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil)) ?? [] where u.lastPathComponent != "GridThumbnails" { v.append(("cache", u)) }
        v.append(("cache", fm.temporaryDirectory))
        #else
        // outside a sandbox the caches folder is shared: only this app's part of it, and of the
        // thumbnails those of this library (another library's belong to the app that opens it)
        // (its temporary folder too is shared with every other app of this user: neither counted nor cleared)
        var v: [(key: String, url: URL)] = [("app", Bundle.main.bundleURL), ("thumbnails", GridThumbnails.libraryCache), ("cache", MacUpdate.downloads)]
        if let id = Bundle.main.bundleIdentifier { v.append(("cache", caches.appendingPathComponent(id, isDirectory: true))) }
        #endif
        return v
    }

    /// Measures off the main thread; `done` on the main thread.
    static func measure(_ done: @escaping @MainActor (Result<Core.StorageUsage, Error>) -> Void) {
        let places = extraPlaces
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result { try Core.storageUsage(extra: places) }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(r) } }
        }
    }

    /// The groups one at a time, quickest first (the core's own order, the app's places among the
    /// quick ones): `group` on the main thread as each comes, `done` at the end with the first error.
    static let order = ["database", "models", "app", "thumbnails", "cache", "previews", "bin", "videos", "photos", "libraryOther"]

    static func measureEach(_ keys: [String] = order, group: @escaping @MainActor (Core.StorageGroup) -> Void, done: @escaping @MainActor (Error?) -> Void) {
        let places = extraPlaces
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: Error?
            for key in keys {
                do {
                    let g = try Core.storageGroup(key, extra: places)
                    DispatchQueue.main.async { MainActor.assumeIsolated { group(g) } }
                } catch { if failure == nil { failure = error } }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(failure) } }
        }
    }

    /// The last finished measurement, shown at once the next time the page opens (and replaced
    /// group by group as the new one comes in).
    private static let lastKey = "storage.last"
    static var last: [Core.StorageGroup] {
        get { UserDefaults.standard.data(forKey: lastKey).flatMap { try? JSONDecoder().decode([Core.StorageGroup].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: lastKey) }
    }

    static func title(_ key: String) -> String { L("storage.group." + key) }            // i18n-keys: storage.group.*
    static func detail(_ key: String) -> String { L("storage.group." + key + ".detail") } // i18n-keys: storage.group.*.detail
    static func bytes(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

    /// The groups this page may clear (the core's `CLEARABLE`). The bin is permanent, so it starts
    /// unticked.
    static let clearable: Set<String> = ["thumbnails", "cache", "bin"]
    static let selectedAtFirst: Set<String> = ["thumbnails", "cache"]

    /// A share of the whole, as a person reads it: `38%`, `2.4%`, `<0.1%`.
    static func percent(_ share: Double) -> String {
        let p = share * 100
        if p < 0.1 { return "<0.1%" }
        return p >= 10 ? String(format: "%.0f%%", p) : String(format: "%.1f%%", p)
    }

    /// Clears `keys` off the main thread. `done` on the main thread gets what could not be cleared
    /// and why.
    static func clear(_ keys: Set<String>, done: @escaping @MainActor ([(path: String, reason: String)]) -> Void) {
        let places = extraPlaces
        DispatchQueue.global(qos: .userInitiated).async {
            var skipped: [(path: String, reason: String)] = []
            do {
                skipped = try Core.storageClear(keys, extra: places).map { ($0.path.isEmpty ? title("bin") : $0.path, $0.reason ?? L("storage.clear.recent")) }
            } catch { skipped.append((L("storage.title"), error.localizedDescription)) }
            DispatchQueue.main.async { MainActor.assumeIsolated { done(skipped) } }
        }
    }
}
