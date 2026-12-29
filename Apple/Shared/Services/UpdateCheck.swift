import Foundation

/// 检查更新, in GitHub builds only (they carry `TLUpdateRepository` in Info.plist; every other
/// build has it empty and never looks). At most once a day when the app opens, or when asked.
enum UpdateCheck {
    static var repo: String? {
        guard let r = Bundle.main.object(forInfoDictionaryKey: "TLUpdateRepository") as? String, r.contains("/"), !r.hasPrefix("$(") else { return nil }
        return r
    }
    /// The project's page (关于 › GitHub): this build's repository, or the public one.
    static var projectURL: URL { URL(string: "https://github.com/" + (repo ?? "XGWYTWGDYU/TwimShelf"))! }
    static var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }

    private static let lastKey = "update.lastCheck", skippedKey = "update.skipped"
    static func skip(_ version: String) { UserDefaults.standard.set(version, forKey: skippedKey) }

    /// What this device remembers of its checks, for the core's rule (once a day, not a skipped
    /// version unless `manual`). Kept in seconds here, as earlier versions did.
    static func ask(manual: Bool, last: String = lastKey, skipped: String = skippedKey) -> Core.UpdateAsk {
        let ud = UserDefaults.standard
        return Core.UpdateAsk(manual: manual, lastCheck: Int64(ud.double(forKey: last) * 1000), skipped: ud.string(forKey: skipped))
    }

    /// Off the main thread; `done` on it with the newer release (nil: current). A check nobody
    /// asked for ends quietly when it was not due, found nothing or failed.
    static func run(manual: Bool = false, done: @escaping @MainActor (Result<Core.UpdateInfo?, Error>) -> Void) {
        guard let repo else { return }
        let ud = UserDefaults.standard
        #if os(iOS)
        let suffixes = ["-iOS-unsigned.ipa"]      // iOS: the app's .ipa, downloaded (never installed here)
        #else
        let suffixes = [".dmg"]
        #endif
        let current = current, ask = ask(manual: manual)
        DispatchQueue.global(qos: .utility).async {
            let r = Result { try Core.checkUpdate(repo: repo, current: current, suffixes: suffixes, ask: ask) }
            DispatchQueue.main.async {
                if case .success(let c) = r, c.checked { ud.set(Date().timeIntervalSince1970, forKey: lastKey) }
                let shown = r.map(\.info)
                // a check nobody asked for stays quiet when it fails (offline, rate limited)
                if !manual, case .failure = shown { return }
                MainActor.assumeIsolated { done(shown) }
            }
        }
    }
}
