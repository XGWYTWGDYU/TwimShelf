import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import Metal
import QuartzCore
import UniformTypeIdentifiers

/// Square, center-cropped thumbnails of media as Metal textures, for the grid.
///
/// The densest grids live on `TileStore` alone: compressed pictures of 128 px that need no decoding,
/// with one of 64 px of the whole library in memory behind them, so that a tile is never blank
/// however fast the grid moves. Larger tiles show the same until theirs is ready: one **small**
/// thumbnail serves every tile up to about the middle zoom level, and a **large** one is decoded
/// only for tiles that get big (one column, zoomed past it). The small ones are also kept on disk (JPEG, in the
/// caches folder), so a picture is decoded from its original file once; after that it comes
/// back in a millisecond or two.
///
/// `texture(for:pixels:)` always answers at once with what is at hand — a frame never waits for
/// a picture, but for a grid's very first one (`ready`). What a frame is missing is decoded first, in reading order, and a list wanted by
/// an earlier frame is dropped when the next frame starts (`beginFrame`), so a fast scroll
/// decodes what is on screen now instead of a backlog. Main thread only, O(1) per tile.
final class GridThumbnails {
    private let device: MTLDevice
    private let decodeQueue = DispatchQueue(label: "grid.thumbnails", qos: .userInitiated, attributes: .concurrent)

    /// The small thumbnail covers a middle-level tile (the levels keep about 134 pt at any window
    /// width), so its size depends only on the screen scale and the disk cache stays valid.
    static let smallPoints: CGFloat = 134
    static func smallPixels(scale: CGFloat) -> Int { min(max(Int((smallPoints * scale / 64).rounded(.up)) * 64, 128), 512) }

    /// Pixels of the small thumbnail and of the large one.
    private(set) var smallSide = 384
    private(set) var largeSide = 1280
    private var cacheDir: URL

    /// `frame` is the last frame the media was drawn in: what the current frame drew is on screen
    /// and is never dropped to make room (dropping it is a blank tile, then the same decode again).
    private struct Entry { var small: MTLTexture?; var large: MTLTexture?; var used: UInt64; var frame: UInt64 = 0 }
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private var frame: UInt64 = 1
    /// Media that may hold a large texture in this frame (`grantLarge`), and what those cost.
    private var granted = Set<String>()
    private var grantedBytes = 0
    private var bytes = 0
    private var budget: Int
    private var generation = 0
    private var pressureObserver: NSObjectProtocol?

    private struct Job { let item: FeedItem; let large: Bool }
    /// Missing in the current frame, in drawing order (rebuilt every frame).
    private var wanted: [Job] = []
    private var wantedKeys = Set<String>()
    /// Ahead of the scroll (rebuilt when the grid moves on).
    private var ahead: [Job] = []
    private var running = Set<String>()
    private var failed = Set<String>()
    /// Of those, the ones whose file was not here yet: looked at again when the library changes (a
    /// photo that is still coming from another device would stay a blank tile until the next start).
    private var absent = Set<String>()
    private var changeObserver: NSObjectProtocol?, tilesObserver: NSObjectProtocol?

    // MARK: The library's own small pictures

    static let tileStore = TileStore(folder: cacheDirectory(named: "tiles"))
    private static var tileLibrary: TileLibrary?
    private static func tiles(on device: MTLDevice) -> TileLibrary? {
        if let t = tileLibrary { return t }
        #if os(macOS)
        let (tiny, mid) = (192, 96)
        #else
        let (tiny, mid) = (64, 32)     // (all of 16,000 photos, and ten screens of the densest grid)
        #endif
        tileLibrary = tileStore.flatMap { TileLibrary(store: $0, device: device, tinyMB: tiny, midMB: mid) }
        return tileLibrary
    }
    private let tiles: TileLibrary?
    /// Up to this many dots a tile is as sharp with its picture of 128 as with a larger one.
    private static let densePixels: CGFloat = 148
    /// The last tile drawn was one of those: nothing larger is made ahead.
    private var dense = false
    /// The time of this frame, and until when it may read pictures.
    private var now: TimeInterval = 0, deadline: TimeInterval = 0
    /// The current frame lacks a picture, or has one less sharp than it should be.
    private var lacking = false
    private var sharpening = false
    private let workers = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2))
    /// A picture arrived: draw again.
    var onLoaded: (() -> Void)?
    /// A media could not be decoded (the app checks the file and marks it damaged).
    var onFailed: ((FeedItem) -> Void)?

    init(device: MTLDevice, budgetMB: Int) {
        self.device = device
        budget = budgetMB * 1024 * 1024
        tiles = Self.tiles(on: device)
        cacheDir = Self.cacheDirectory(small: 384)
        pressureObserver = NotificationCenter.default.addObserver(forName: MemoryPressure.changed, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.budget = min(self.budget, 64 * 1024 * 1024)
            self.shed()
            self.tiles?.shed()
            self.onLoaded?()
        }
        tilesObserver = NotificationCenter.default.addObserver(forName: TileLibrary.changed, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.lacking else { return }
            self.onLoaded?()
        }
        changeObserver = NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self, !self.absent.isEmpty else { return }
            self.failed.subtract(self.absent)
            self.absent = []
            self.onLoaded?()
        }
    }

    deinit { for o in [pressureObserver, changeObserver, tilesObserver] { if let o { NotificationCenter.default.removeObserver(o) } } }

    /// Sizes for a grid: the small one covers its middle level's tiles, the large one its
    /// biggest (with room for zooming past it). Changing them drops what is in memory.
    @discardableResult
    func setSizes(small: CGFloat, large: CGFloat) -> Bool {
        let s = min(max(Int((small / 64).rounded(.up)) * 64, 128), 512)
        let l = min(max(Int((large / 128).rounded(.up)) * 128, s * 2), 2048)
        guard s != smallSide || l != largeSide else { return false }
        largeSide = l
        // (a window of another width has the same small ones: they stay)
        guard s != smallSide else {
            for (k, v) in entries { if let t = v.large { bytes -= Self.size(t); entries[k]?.large = nil } }
            return true
        }
        smallSide = s
        cacheDir = Self.cacheDirectory(small: s)
        forgetAll()
        return true
    }

    private static func cacheDirectory(small: Int) -> URL { cacheDirectory(named: "\(small)") }
    static func cacheDirectory(named name: String) -> URL {
        let d = libraryCache.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// The folder of this library's thumbnails (a test library never shares them with the real one).
    static let libraryCache: URL = {
        let fm = FileManager.default
        let all = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("GridThumbnails", isDirectory: true)
        let lib = Core.libraryDirectory.standardizedFileURL.path
        #if os(iOS)
        // An update gives the app's container another path: named after that, the thumbnails were lost
        // with each one and made anew, and the old ones stayed. The app's own library has a fixed name.
        if lib == fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("TwimShelf", isDirectory: true).standardizedFileURL.path {
            let own = all.appendingPathComponent("library", isDirectory: true)
            adoptOldCaches(in: all, as: own)
            return own
        }
        #endif
        let tag = SHA256.hash(data: Data(lib.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return all.appendingPathComponent(tag, isDirectory: true)
    }()

    #if os(iOS)
    /// Folders named after an earlier path of this same library: the fullest is kept as `own` when
    /// there is none yet (pictures are filed by their content, and one older than its photo is made
    /// again in any case), the others are deleted.
    private static func adoptOldCaches(in all: URL, as own: URL) {
        let fm = FileManager.default
        var old = ((try? fm.contentsOfDirectory(at: all, includingPropertiesForKeys: nil)) ?? []).filter {
            $0.lastPathComponent.count == 12 && $0.lastPathComponent.allSatisfy { $0.isHexDigit }
        }
        guard !old.isEmpty else { return }
        if !fm.fileExists(atPath: own.path) {
            // (the index of the small pictures grows with each one)
            func fullness(_ u: URL) -> Int { (try? fm.attributesOfItem(atPath: u.appendingPathComponent("tiles/index").path))?[.size] as? Int ?? 0 }
            if let best = old.map({ ($0, fullness($0)) }).max(by: { $0.1 < $1.1 }), (try? fm.moveItem(at: best.0, to: own)) != nil {
                old.removeAll { $0 == best.0 }
            }
        }
        DispatchQueue.global(qos: .background).async { for u in old { try? fm.removeItem(at: u) } }
    }
    #endif

    // MARK: Frames

    /// A new frame begins: what the last one was missing no longer counts.
    func beginFrame() {
        wanted.removeAll(keepingCapacity: true)
        wantedKeys.removeAll(keepingCapacity: true)
        granted.removeAll(keepingCapacity: true)
        grantedBytes = 0
        frame &+= 1
        now = CACurrentMediaTime()
        #if os(macOS)
        deadline = now + 0.002      // (a large window has many tiles: a sharper picture may come a frame later)
        #else
        deadline = now + 0.004
        #endif
        lacking = false
        // media drawn once and never decoded leave an empty entry; a long scroll must not keep them all
        if entries.count > 8192 {
            let now = frame
            entries = entries.filter { $0.value.small != nil || $0.value.large != nil || $0.value.frame &+ 1 >= now }
        }
    }

    /// Whether a tile this wide is shown with the large texture.
    func isLarge(pixels: CGFloat) -> Bool { pixels > CGFloat(smallSide) * 1.3 }

    private var largeBytes: Int { largeSide * largeSide * 4 }
    /// Large textures a frame may hold: a part of the budget, never fewer than a screen at the
    /// biggest level needs. A zoom draws every layer's tiles at the size of the biggest, several
    /// times more than fit; the rest stay on their small texture until they are in front.
    private var largeAllowance: Int { max(budget * 3 / 5, 4 * largeBytes) }

    /// Called for the tiles of a frame front-most first, before they are drawn: this tile's media
    /// may hold a large texture in this frame, while the frame's allowance lasts.
    func grantLarge(_ item: FeedItem, pixels: CGFloat) {
        guard isLarge(pixels: pixels), grantedBytes + largeBytes <= largeAllowance else { return }
        if granted.insert(item.mediaId).inserted { grantedBytes += largeBytes }
    }

    /// The best texture at hand for a tile `pixels` wide; asks for what is missing.
    func texture(for item: FeedItem, pixels: CGFloat) -> MTLTexture? {
        let id = item.mediaId
        dense = tiles != nil && pixels <= Self.densePixels
        if dense, let t = tiles?.texture(TileKey(id), wantsMid: true, now: now, deadline: deadline) {
            if t.sharp { return t.texture }
            sharpen()
            return entries[id]?.small ?? t.texture
        }
        clock &+= 1
        var e = entries[id] ?? Entry(used: clock)
        e.used = clock
        e.frame = frame
        entries[id] = e
        let wantsLarge = isLarge(pixels: pixels)
        if wantsLarge, let l = e.large { return l }
        if e.small == nil { want(item, large: false) }
        if wantsLarge, granted.contains(id) { want(item, large: true) }
        if let t = e.small ?? e.large { return t }
        // (one in a dense grid is not in the store, or it had been shown above)
        if !dense, let t = tiles?.texture(TileKey(id), wantsMid: true, now: now, deadline: deadline) { return t.texture }
        lacking = true
        return nil
    }

    /// This frame had no time left for every sharp picture: the next one goes on.
    private func sharpen() {
        lacking = true
        guard !sharpening else { return }
        sharpening = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.008) { [weak self] in
            self?.sharpening = false
            self?.onLoaded?()
        }
    }

    private func want(_ item: FeedItem, large: Bool) {
        let key = (large ? "L" : "S") + item.mediaId
        guard !failed.contains(item.mediaId), !running.contains(key), wantedKeys.insert(key).inserted else { return }
        wanted.append(Job(item: item, large: large))
        pump()
    }

    /// Small thumbnails to have ready next (rows above and below, ahead of the scroll).
    func prefetch(_ items: [FeedItem]) {
        ahead = items.reversed().filter { !(dense && Self.tileStore?.has(TileKey($0.mediaId)) == true) && entries[$0.mediaId]?.small == nil && !failed.contains($0.mediaId) }.map { Job(item: $0, large: false) }
        pump()
    }

    /// The small thumbnails of a grid's first sight, made side by side while the caller waits: its
    /// first frame has its pictures, instead of blank tiles that fill one after the other. From
    /// the disk cache that is a moment; what is not done after `limit` comes as any other.
    func ready(_ items: [FeedItem], pixels: CGFloat, within limit: TimeInterval) {
        var seen = Set<String>(), items = items
        if let tiles, pixels <= Self.densePixels {
            let start = CACurrentMediaTime()
            items = items.filter { tiles.texture(TileKey($0.mediaId), wantsMid: true, now: start, deadline: start + limit) == nil }
        }
        let list = items.filter { entries[$0.mediaId]?.small == nil && !failed.contains($0.mediaId) && !running.contains("S" + $0.mediaId) && seen.insert($0.mediaId).inserted }
        guard !list.isEmpty else { return }
        let side = smallSide, dir = cacheDir, device = device, version = generation
        let made = FirstPictures(count: list.count, until: Date().addingTimeInterval(limit))
        let group = DispatchGroup()
        for _ in 0..<min(list.count, max(2, ProcessInfo.processInfo.activeProcessorCount)) {
            decodeQueue.async(group: group) { [weak self] in
                while let i = made.next() {
                    if let t = autoreleasepool(invoking: { Self.smallTexture(list[i], side: side, dir: dir, device: device) }) { made.add(i, t) }
                }
                // (one that took too long for the first frame)
                DispatchQueue.main.async { self?.take(made, list, version) }
            }
        }
        _ = group.wait(timeout: .now() + limit)
        take(made, list, version)
    }
    private func take(_ made: FirstPictures, _ list: [FeedItem], _ version: Int) {
        let new = made.take()
        guard version == generation, !new.isEmpty else { return }
        for (i, t) in new { store(t, id: list[i].mediaId, large: false) }
        onLoaded?()
    }

    private static let libraryCounter = AtomicCounter()
    private static let libraryQueue = DispatchQueue(label: "grid.thumbnails.library", qos: .utility)
    /// Makes the small pictures of every media in the library ahead of time, so a grid opened for
    /// the first time is not blank while scrolled: now, and again soon after each library change.
    /// While photos keep coming (a sync, an import) it keeps up with them: it does not wait for the
    /// last one.
    static func keepLibraryWarm(scale: @escaping () -> CGFloat) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TL_NO_THUMB_WARM"] != nil { return }   // cold measurements
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { warmLibrary(scale: scale()) }
        NotificationCenter.default.addObserver(forName: MemoryPressure.changed, object: nil, queue: .main) { _ in
            libraryCounter.add()
            pauseWarmUntil = Date().addingTimeInterval(60)
            // (what it left is not forgotten when nothing changes afterwards)
            DispatchQueue.main.asyncAfter(deadline: .now() + 61) { warmLibrary(scale: scale()) }
        }
        var pending = false
        NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { _ in
            guard !pending else { return }
            pending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                pending = false
                warmLibrary(scale: scale())
            }
        }
    }

    // Only the serial library queue accesses this inventory. Tag edits do not re-stat
    // every original. Content-addressed media keep the same image for the same ID.
    private static var known: [String: Set<String>] = [:]
    private static var pauseWarmUntil = Date.distantPast
    /// A pass waits for its turn: it will see whatever comes until then. (Main thread.)
    private static var warmWaiting = false
    private static var tooHot: Bool { [.serious, .critical].contains(ProcessInfo.processInfo.thermalState) }
    static func warmLibrary(scale: CGFloat) {
        guard !warmWaiting, Date() >= pauseWarmUntil, !ProcessInfo.processInfo.isLowPowerModeEnabled, !tooHot else { return }
        let side = smallPixels(scale: scale)
        let dir = cacheDirectory(small: side)
        let gen = libraryCounter.value
        warmWaiting = true
        libraryQueue.async {
            DispatchQueue.main.async { warmWaiting = false }
            guard libraryCounter.value == gen else { return }
            tileStore?.reopenIfDeleted()
            // (a library that cannot be read now is not an empty one: nothing is thrown away)
            guard let items = Core.thumbnailItems(), libraryCounter.value == gen else { return }
            let ids = Set(items.map(\.mediaId))
            let old = known[dir.path] ?? []
            let added = items.filter { !old.contains($0.mediaId) || tileStore?.has(TileKey($0.mediaId)) == false }
            known[dir.path] = ids
            guard !added.isEmpty || old != ids else { return }
            // the folder holds the larger ones of about this many; beyond it, one that was taken
            // out to make room is not made again at every start
            let many = items.count > 12_000
            let work = WarmWork(added)
            DispatchQueue.concurrentPerform(iterations: max(2, min(3, ProcessInfo.processInfo.activeProcessorCount / 3))) { _ in
                while libraryCounter.value == gen, !tooHot, let it = work.next() {
                    // the whole step in its own pool: the file checks' URLs, attributes and errors were
                    // kept until the last of tens of thousands of media had been visited
                    autoreleasepool { if !warm(it, side: side, dir: dir, many: many) { work.failed(it.mediaId) } }
                }
            }
            // one that has no picture yet, or was not reached, is tried again after the next change
            guard work.done else { known[dir.path] = nil; return }
            known[dir.path]?.subtract(work.without)
            pruneDiskCache(dir: dir, live: ids)
            tileStore?.keep(owners: Set(ids.map { TileKey($0) }))
        }
    }

    /// Makes what is missing of one photo's small pictures. False when it has no picture yet.
    private static func warm(_ it: FeedItem, side: Int, dir: URL, many: Bool) -> Bool {
        let url = cacheURL(it, in: dir), filed = tileFresh(it)
        if fresh(url, for: it) {
            if !filed, let img = picture(at: url) { file(img, it) }
            return true
        }
        if filed, many { return true }
        guard let img = decodeOriginal(it, minSide: side), let sq = square(img, side: side) else { return false }
        file(sq, it)
        write(sq, to: url)
        return true
    }

    /// In the store, and not older than the file (one fetched again after it was damaged).
    private static func tileFresh(_ item: FeedItem) -> Bool {
        guard let store = tileStore else { return true }
        guard let made = store.made(TileKey(item.mediaId)) else { return false }
        let o = (try? FileManager.default.attributesOfItem(atPath: item.fileURL.path))?[.modificationDate] as? Date ?? .distantPast
        return Double(made) + 1 >= o.timeIntervalSince1970
    }
    private static func file(_ square: CGImage, _ item: FeedItem) {
        tileStore?.put(square, key: TileKey(item.mediaId), owner: TileKey(item.mediaId))
    }
    private static func picture(at url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    private static func pruneDiskCache(dir: URL, live: Set<String>?) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? []
        let validNames = live.map { Set($0.map { String($0.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }) }) }
        var keep: [(URL, Int, Date)] = []
        for file in files {
            // A decoder can be writing a temporary file concurrently; never remove it here.
            guard file.pathExtension == "jpg" else { continue }
            guard validNames?.contains(file.deletingPathExtension().lastPathComponent) != false else { try? FileManager.default.removeItem(at: file); continue }
            let v = try? file.resourceValues(forKeys: keys)
            keep.append((file, v?.fileSize ?? 0, v?.contentModificationDate ?? .distantPast))
        }
        var bytes = keep.reduce(0) { $0 + $1.1 }
        for (file, size, _) in keep.sorted(by: { $0.2 < $1.2 }) where bytes > 512 * 1024 * 1024 {
            if (try? FileManager.default.removeItem(at: file)) != nil { bytes -= size }
        }
    }

    func forgetAll() {
        generation &+= 1
        entries = [:]; bytes = 0; failed = []; absent = []
        wanted = []; wantedKeys = []; ahead = []
        granted = []; grantedBytes = 0
    }

    /// Memory is short: everything goes except the small textures of what is on screen (dropping
    /// those too would blank the whole grid and decode it again at once).
    private func shed() {
        ahead = []
        for (k, v) in entries {
            if v.frame != frame { entries[k] = nil; continue }
            entries[k]?.large = nil
        }
        bytes = entries.values.reduce(0) { $0 + ($1.small.map(Self.size) ?? 0) }
    }

    private static func size(_ t: MTLTexture) -> Int { t.width * t.height * 4 }

    // MARK: Decoding

    private func pump() {
        while running.count < workers {
            let job: Job
            if !wanted.isEmpty { job = wanted.removeFirst() }
            else if let a = ahead.popLast() { job = a }
            else { return }
            let key = (job.large ? "L" : "S") + job.item.mediaId
            if running.contains(key) { continue }
            if !job.large, entries[job.item.mediaId]?.small != nil { continue }
            running.insert(key)
            let version = generation
            let device = device, side = job.large ? largeSide : smallSide, dir = cacheDir, small = smallSide
            decodeQueue.async { [weak self] in
                let tex: MTLTexture? = autoreleasepool {
                    if job.large { return Self.largeTexture(job.item, side: side, device: device) }
                    return Self.smallTexture(job.item, side: small, dir: dir, device: device)
                }
                let gone = tex == nil && Self.look(job.item) == nil
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.running.remove(key)
                    if gone, !job.large { self.absent.insert(job.item.mediaId) }
                    if version == self.generation, side == (job.large ? self.largeSide : self.smallSide) {
                        if let tex { self.store(tex, id: job.item.mediaId, large: job.large); self.onLoaded?() }
                        else if !job.large, self.failed.insert(job.item.mediaId).inserted, !job.item.isOffloaded { self.onFailed?(job.item) }
                    }
                    self.pump()
                }
            }
        }
    }

    private func store(_ t: MTLTexture, id: String, large: Bool) {
        // one made ahead of the scroll was never drawn: newer than what scrolled away, and (by
        // its frame) never taken for something on screen
        var e = entries[id] ?? Entry(used: clock)
        if large { if e.large != nil { return }; e.large = t } else { if e.small != nil { return }; e.small = t }
        entries[id] = e
        bytes += Self.size(t)
        guard bytes > budget else { return }
        trim()
        // no room even for this one: making more ahead of the scroll would only push each other out
        if entries[id]?.small == nil && entries[id]?.large == nil { ahead.removeAll() }
    }

    /// Over budget: room is made from what is not on screen, least recently drawn first — the
    /// large textures before any small one (a small is a fifteenth of a large, and a tile without
    /// it is blank), down to three quarters so this stays rare. What the current frame drew keeps
    /// its small texture whatever the budget; of its large ones, only those the frame did not
    /// grant go, and only when nothing else is left.
    private func trim() {
        let goal = budget * 3 / 4
        // (a list of names: a second dictionary of thousands of entries cost a visible stutter)
        let old = entries.compactMap { $0.value.frame != frame && ($0.value.small != nil || $0.value.large != nil) ? (key: $0.key, used: $0.value.used) : nil }.sorted { $0.used < $1.used }
        for (k, _) in old {
            if bytes <= goal { break }
            if let l = entries[k]?.large { bytes -= Self.size(l); entries[k]?.large = nil }
        }
        for (k, _) in old {
            if bytes <= goal { break }
            if let s = entries[k]?.small { bytes -= Self.size(s) }
            if let l = entries[k]?.large { bytes -= Self.size(l) }
            entries[k] = nil
        }
        guard bytes > budget else { return }
        for (k, v) in entries where v.frame == frame && !granted.contains(k) {
            if let l = v.large { bytes -= Self.size(l); entries[k]?.large = nil }
        }
    }

    private static func cacheURL(_ item: FeedItem, in dir: URL) -> URL {
        let safe = item.mediaId.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return dir.appendingPathComponent(String(safe) + ".jpg")
    }

    /// A cached thumbnail newer than its original (a re-downloaded file makes it stale).
    private static func fresh(_ url: URL, for item: FeedItem) -> Bool {
        let fm = FileManager.default
        guard let c = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return false }
        let o = (try? fm.attributesOfItem(atPath: item.fileURL.path))?[.modificationDate] as? Date ?? .distantPast
        return c >= o
    }

    private static func smallTexture(_ item: FeedItem, side: Int, dir: URL, device: MTLDevice) -> MTLTexture? {
        let url = cacheURL(item, in: dir)
        let filed = tileStore?.has(TileKey(item.mediaId)) != false
        if fresh(url, for: item), let img = picture(at: url), let px = square(img, side: side) {
            if !filed { file(px, item) }
            return texture(px, side: side, device: device)
        }
        guard let img = decodeOriginal(item, minSide: side), let px = square(img, side: side) else { return nil }
        write(px, to: url)
        if !filed { file(px, item) }
        return texture(px, side: side, device: device)
    }

    /// The small picture as an image, from the same files on the disk (for a grid of views). Not on the main thread.
    static func smallImage(_ item: FeedItem, scale: CGFloat) -> CGImage? {
        let side = smallPixels(scale: scale), url = cacheURL(item, in: cacheDirectory(small: side))
        if fresh(url, for: item), let img = picture(at: url) { return img }
        guard let img = decodeOriginal(item, minSide: side), let px = square(img, side: side) else { return nil }
        write(px, to: url)
        return px
    }

    private static func largeTexture(_ item: FeedItem, side: Int, device: MTLDevice) -> MTLTexture? {
        guard let img = decodeOriginal(item, minSide: side), let px = square(img, side: side) else { return nil }
        return texture(px, side: side, device: device)
    }

    /// The file that shows a media: the original, or what is kept here of an offloaded one.
    private static func look(_ item: FeedItem) -> (url: URL, isVideo: Bool)? {
        let url = item.fileURL
        if !item.isOffloaded, FileManager.default.fileExists(atPath: url.path) { return (url, item.kind == .video) }
        guard let vp = Core.mediaViewPath(item.mediaId) else { return nil }
        return (vp.url, vp.original && item.kind == .video)
    }

    /// The picture (a video's first frame) with its short side at least `minSide` pixels.
    private static func decodeOriginal(_ item: FeedItem, minSide side: Int) -> CGImage? {
        guard let (url, isVideo) = look(item) else { return nil }
        if isVideo {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: side * 2, height: side * 2)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 2)
            return try? gen.copyCGImage(at: .zero, actualTime: nil)
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var maxPixel = CGFloat(side)
        if let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = p[kCGImagePropertyPixelWidth] as? CGFloat, let h = p[kCGImagePropertyPixelHeight] as? CGFloat, w > 0, h > 0 {
            maxPixel = ImageDecodeLimits.maximumPixel(width: w, height: h, shortSide: CGFloat(side))
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Aspect-filled, centered, `side`×`side` BGRA in the sRGB-encoded space the grid blends in.
    private static func square(_ image: CGImage, side: Int) -> CGImage? {
        guard image.width > 0, image.height > 0,
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        if image.width == side, image.height == side {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return ctx.makeImage()
        }
        ctx.interpolationQuality = .high
        let w = CGFloat(image.width), h = CGFloat(image.height), s = CGFloat(side)
        let k = max(s / w, s / h)
        ctx.draw(image, in: CGRect(x: (s - w * k) / 2, y: (s - h * k) / 2, width: w * k, height: h * k))
        return ctx.makeImage()
    }

    private static let pruneLock = NSLock()
    private static var lastPrune: [String: Date] = [:]
    private static let pruneQueue = DispatchQueue(label: "grid.cache.cleanup", qos: .background)
    private static func schedulePrune(_ directory: URL) {
        pruneLock.lock()
        let now = Date()
        let due = now.timeIntervalSince(lastPrune[directory.path] ?? .distantPast) > 60
        if due { lastPrune[directory.path] = now }
        pruneLock.unlock()
        if due { pruneQueue.async { pruneDiskCache(dir: directory, live: nil) } }
    }

    private static func write(_ image: CGImage, to url: URL) {
        let tmp = url.appendingPathExtension("tmp-" + UUID().uuidString)
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        defer { try? FileManager.default.removeItem(at: tmp) }
        if CGImageDestinationFinalize(dst) {
            do { try FileManager.default.moveItem(at: tmp, to: url) }
            catch { _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp) }
            schedulePrune(url.deletingLastPathComponent())
        }
    }

    private static func texture(_ image: CGImage, side: Int, device: MTLDevice) -> MTLTexture? {
        guard let data = image.dataProvider?.data, let ptr = CFDataGetBytePtr(data), image.bitsPerPixel == 32 else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: side, height: side, mipmapped: false)
        td.usage = .shaderRead
        td.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: td) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: ptr, bytesPerRow: image.bytesPerRow)
        return tex
    }

    /// The best decoded picture of a media as an image (the stand-in a long press lifts out).
    func image(for item: FeedItem) -> CGImage? {
        guard let e = entries[item.mediaId], let t = e.large ?? e.small else {
            // (a dense grid decodes none: the one on the disk)
            let url = Self.cacheURL(item, in: cacheDir)
            return Self.fresh(url, for: item) ? Self.picture(at: url) : nil
        }
        let side = t.width
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        t.getBytes(&bytes, bytesPerRow: side * 4, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// What several threads make for a grid's first frame, until its time is up.
private final class FirstPictures: @unchecked Sendable {
    private let lock = NSLock()
    private let count: Int, until: Date
    private var n = 0
    private var made: [(Int, MTLTexture)] = []
    init(count: Int, until: Date) { self.count = count; self.until = until }
    func next() -> Int? { lock.lock(); defer { lock.unlock() }; guard n < count, Date() < until else { return nil }; n += 1; return n - 1 }
    func add(_ i: Int, _ t: MTLTexture) { lock.lock(); made.append((i, t)); lock.unlock() }
    func take() -> [(Int, MTLTexture)] { lock.lock(); defer { lock.unlock() }; let m = made; made = []; return m }
}

/// The photos a pass goes through, for several threads.
private final class WarmWork: @unchecked Sendable {
    private let lock = NSLock()
    private let items: [FeedItem]
    private var n = 0
    private(set) var without = Set<String>()
    init(_ items: [FeedItem]) { self.items = items }
    var done: Bool { n >= items.count }
    func next() -> FeedItem? { lock.lock(); defer { lock.unlock() }; guard n < items.count else { return nil }; n += 1; return items[n - 1] }
    func failed(_ id: String) { lock.lock(); without.insert(id); lock.unlock() }
}

/// A counter read from the warming thread while the main thread moves it on.
private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func add() { lock.lock(); n += 1; lock.unlock() }
}
