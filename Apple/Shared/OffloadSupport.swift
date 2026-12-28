import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Shared helpers for Optimize Storage across iOS and macOS:
/// - generating video posters (`tl_store_poster`) so local videos can be offloaded
/// - waiting on `tl_media_ensure` with progress and cancellation
/// - formatting policy presets and switch-refusal messages
enum OffloadSupport {
    static let changed = Notification.Name("OffloadSupportChanged")

    /// Decimal GB, as the system shows disk sizes (and as `formatBytes` shows them: 5 GB, not 5.37 GB).
    static let lowDiskPresets: [UInt64] = [2, 5, 10, 20, 50].map { $0 * 1_000_000_000 }
    static let targetPresets: [UInt64] = [1, 5, 10, 20, 50, 100].map { $0 * 1_000_000_000 }

    static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// Human-readable alert (title, message) for a refused `tl_offload_switch` result, or nil if switched / unchanged.
    static func refusalMessage(for result: Core.OffloadSwitchResult) -> (title: String, message: String)? {
        guard !result.didSwitch else { return nil }
        switch result.reason {
        case "not_enough_full_devices":
            return (L("offload.cannotEnable.title"), L("offload.cannotEnable.devices", result.fullApps ?? 0))
        case "would_not_fit":
            let needed = formatBytes(result.needed ?? 0)
            let free = formatBytes(result.free ?? 0)
            return (L("offload.cannotDisable.title"), L("offload.cannotDisable.space", needed, free))
        default:
            return nil
        }
    }

    /// Too few devices keeping every original were seen in the last 10 days: nothing more is
    /// removed here (the core asks for 2 such apps or a server), and what was removed is only on them.
    static func fewFullWarning(_ st: Core.OffloadStatus?) -> String? {
        guard let st, st.offloading, !st.fullServer, st.fullApps < 2 else { return nil }
        return L("offload.fewFull.warning", st.fullApps)
    }

    /// Why a backup is not possible here now (nil: it is): offloading, or originals still coming
    /// back after switching off. A backup holds every original.
    static func backupBlocked() -> String? {
        guard let st = Core.offloadStatus() else { return nil }
        if st.offloading { return L("settings.backup.offloading") }
        if let away = st.away, away > 0 { return L("settings.backup.comingBack", away) }
        return nil
    }

    /// Fetches the originals of `ids` from the account's other devices, one after another
    /// (blocking: call it off the main thread). Returns how many could not be fetched, or nil
    /// when `cancelled` said stop.
    static func fetchAll(_ ids: [String], progress: @escaping (Int, Int) -> Void, cancelled: @escaping () -> Bool) -> Int? {
        var failed = 0
        for (i, id) in ids.enumerated() {
            if cancelled() { return nil }
            progress(i, ids.count)
            if Core.mediaViewPath(id)?.original == true { continue }
            do { try Core.mediaEnsure(id) } catch { failed += 1; continue }
            while true {
                if cancelled() { Core.mediaEnsureCancel(id); return nil }
                if Core.mediaViewPath(id)?.original == true { break }
                guard let st = Core.mediaEnsureStatus(id), st.state == "running" else {
                    if Core.mediaViewPath(id)?.original != true { failed += 1 }
                    break
                }
                Thread.sleep(forTimeInterval: 0.15)
            }
        }
        progress(ids.count, ids.count)
        return failed
    }

    /// For the leave-account question: originals that are only on the account's other devices.
    static func leaveWarning() -> String? {
        guard let st = Core.offloadStatus(), st.offloaded > 0 else { return nil }
        return L("offload.leave.warning", st.offloaded, formatBytes(st.offloadedBytes))
    }

    /// Optimize Storage is reached from 局域网同步; outside an account only while it matters
    /// (switched on, or originals still elsewhere).
    static var mattersOutsideAccount: Bool {
        guard let st = Core.offloadStatus() else { return false }
        return st.offloading || st.offloaded > 0
    }

    /// The 局域网同步 row's detail: off, on, or what was saved.
    static var entryDetail: String {
        guard let st = Core.offloadStatus(), st.offloading else { return L("offload.status.off") }
        if fewFullWarning(st) != nil { return "⚠︎ " + (st.offloaded > 0 ? formatBytes(st.offloadedBytes) : L("offload.status.on")) }
        return st.offloaded > 0 ? formatBytes(st.offloadedBytes) : L("offload.status.on")
    }

    static func roleText(keepsOriginals: Bool?, server: Bool?) -> String {
        if server == true { return L("offload.role.server") }
        switch keepsOriginals {
        case true?: return L("offload.role.full")
        case false?: return L("offload.role.offloading")
        case nil: return L("offload.role.old")
        }
    }

    /// Generates posters for on-device videos that do not yet have one in `previews/ab/<id>.poster.jpg`.
    /// Runs on a background utility queue; safe to call repeatedly.
    private static let posterQueue = DispatchQueue(label: "offload.posters", qos: .utility)
    private static let posterLock = NSLock()
    private static var posterRunning = false
    /// A pass asked for while posters were being made (switching on fires a library change that
    /// starts them first): run when they are done, not dropped.
    private static var policyPending = false

    /// After switching on or changing the policy: posters, then a pass, in the background; the
    /// pages hear `changed` when it is over.
    static func runPassSoon() {
        ensureVideoPosters(thenRunPolicy: true) { _ in
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: changed, object: nil)
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
            }
        }
    }

    static func ensureVideoPosters(thenRunPolicy: Bool = false, completion: (@Sendable (Int) -> Void)? = nil) {
        posterLock.lock()
        if posterRunning {
            if thenRunPolicy { policyPending = true }
            posterLock.unlock()
            completion?(0)
            return
        }
        posterRunning = true
        posterLock.unlock()

        posterQueue.async {
            defer {
                posterLock.lock()
                posterRunning = false
                posterLock.unlock()
            }
            guard Core.offloadStatus()?.offloading == true else {
                completion?(0)
                return
            }
            let fm = FileManager.default
            let libDir = Core.libraryDirectory
            let items = Core.thumbnailItems() ?? []
            var made = 0
            for it in items where it.kind == .video {
                guard it.mediaId.count >= 2 else { continue }
                guard fm.fileExists(atPath: it.path) else { continue }
                let prefix = String(it.mediaId.prefix(2))
                let posterFile = libDir.appendingPathComponent("previews/\(prefix)/\(it.mediaId).poster.jpg")
                if let attrs = try? fm.attributesOfItem(atPath: posterFile.path),
                   let size = attrs[.size] as? NSNumber, size.intValue > 0 {
                    continue
                }
                if storePosterForVideo(mediaId: it.mediaId, videoURL: it.fileURL) {
                    made += 1
                }
            }
            // photos the core cannot decode (it is built without libheif here): their display
            // preview comes from ImageIO, or they could never be offloaded
            for it in items where it.kind != .video && heifExtensions.contains(it.fileURL.pathExtension.lowercased()) {
                guard it.mediaId.count >= 2, fm.fileExists(atPath: it.path) else { continue }
                let preview = libDir.appendingPathComponent("previews/\(it.mediaId.prefix(2))/\(it.mediaId).display.jpg")
                if let size = (try? fm.attributesOfItem(atPath: preview.path))?[.size] as? NSNumber, size.intValue > 0 { continue }
                if storePreviewForPhoto(mediaId: it.mediaId, photoURL: it.fileURL) { made += 1 }
            }
            posterLock.lock()
            let pending = policyPending
            policyPending = false
            posterLock.unlock()
            if thenRunPolicy || pending {
                _ = try? Core.offloadRun()
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: changed, object: nil)
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                }
            }
            completion?(made)
        }
    }

    private static let heifExtensions: Set<String> = ["heic", "heif", "avif", "hif"]

    /// The display preview of a photo, decoded by ImageIO (upright, at most the core's 1280 px).
    @discardableResult
    static func storePreviewForPhoto(mediaId: String, photoURL: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(photoURL as CFURL, nil) else { return false }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1280,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return false }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tl-preview-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return false }
        return (try? Core.storePoster(mediaId: mediaId, picturePath: tmp.path)) != nil
    }

    @discardableResult
    static func storePosterForVideo(mediaId: String, videoURL: URL) -> Bool {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 1280)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 2)
        guard let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) else { return false }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tl-poster-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return false }
        do {
            try Core.storePoster(mediaId: mediaId, picturePath: tmp.path)
            return true
        } catch {
            return false
        }
    }

    /// Starts observing library changes so newly synced/downloaded videos get posters while offloading is on.
    private static var started = false
    static func startObserving() {
        guard !started else { return }
        started = true
        // (it looks whether this device offloads on its own queue: never the main thread, which
        // would wait for the store while a feed is read)
        NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { _ in
            ensureVideoPosters(thenRunPolicy: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            ensureVideoPosters(thenRunPolicy: false)
        }
    }

    enum EnsureOutcome: Equatable {
        case done(URL)
        case unavailable
        case cancelled
        case failed(String?)
    }

    /// Fetches a single media's original on demand, reporting status updates on the main actor.
    static func ensureOriginal(_ mediaId: String, onProgress: @escaping @MainActor (Core.MediaEnsureStatus) -> Void) async -> EnsureOutcome {
        if let vp = Core.mediaViewPath(mediaId), vp.original {
            return .done(vp.url)
        }
        do {
            try Core.mediaEnsure(mediaId)
        } catch {
            return .failed(error.localizedDescription)
        }
        return await withTaskCancellationHandler {
            while !Task.isCancelled {
                if let vp = Core.mediaViewPath(mediaId), vp.original {
                    return .done(vp.url)
                }
                if let st = Core.mediaEnsureStatus(mediaId) {
                    await onProgress(st)
                    switch st.state {
                    case "done":
                        if let vp = Core.mediaViewPath(mediaId), vp.original { return .done(vp.url) }
                        return .failed(nil)
                    case "unavailable":
                        return .unavailable
                    case "cancelled":
                        return .cancelled
                    case "failed":
                        return .failed(st.error)
                    default:
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            Core.mediaEnsureCancel(mediaId)
            return .cancelled
        } onCancel: {
            Core.mediaEnsureCancel(mediaId)
        }
    }
}

/// A stop asked for on one thread and read on another (a cancel button and the work it stops).
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
