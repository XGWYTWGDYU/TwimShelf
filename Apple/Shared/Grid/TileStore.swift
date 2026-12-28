import CryptoKit
import Foundation
import ImageIO
import Metal
import QuartzCore
import zlib

/// The grid's smallest pictures, kept the way Photos keeps its own: made once for every photo,
/// all of one size, one after the other in a few large files, in a compressed form (ASTC) the
/// graphics chip reads as it is. Showing one is a copy of a few kilobytes and no decoding, so a
/// grid is full of pictures however fast it is scrolled.
///
/// Two sizes: `tiny` (64 px, 4 KB), of which the whole library is held in memory, and `mid`
/// (128 px, 16 KB), as sharp as the tiles of the densest grid need.

/// What a picture is filed under: 128 bits of its id.
struct TileKey: Hashable {
    let a: UInt64, b: UInt64
    init(a: UInt64, b: UInt64) { self.a = a; self.b = b }
    init(_ id: String) {
        // an id is the SHA-256 of the file in hexadecimal: its first half is as good as the whole
        var v: [UInt64] = [0, 0], n = 0
        for c in id.utf8.prefix(32) {
            let d: UInt64
            switch c {
            case 48...57: d = UInt64(c) - 48
            case 97...102: d = UInt64(c) - 87
            default: n = -100; d = 0
            }
            if n < 0 { break }
            v[n / 16] = v[n / 16] << 4 | d
            n += 1
        }
        if n != 32 || (v[0] == 0 && v[1] == 0) {
            let h = Array(SHA256.hash(data: Data(id.utf8)))
            v = [0, 0]
            for i in 0..<16 { v[i / 8] = v[i / 8] << 8 | UInt64(h[i]) }
        }
        a = v[0]; b = v[1]
    }
}

enum TileSize: Int, CaseIterable {
    case tiny = 64, mid = 128
    var side: Int { rawValue }
    var bytes: Int { side / 4 * (side / 4) * 16 }
    var bytesPerRow: Int { side / 4 * 16 }
}

/// The files. Any thread.
///
/// `index` has a record for each place, `64` and `128` the pictures of that place. A record is
/// written after its pictures and carries their checksums, so what a crash left half written is
/// never shown: it counts as missing and is made again.
final class TileStore: @unchecked Sendable {
    private static let recordBytes = 48
    struct Record { var key: TileKey; var owner: TileKey; var made: Int64; var crc: (tiny: UInt32, mid: UInt32) }

    let folder: URL
    private let lock = NSLock()
    private var index: Int32 = -1
    private var files: [Int32] = [-1, -1]
    private var places: [TileKey: Int] = [:]
    private var records: [Record?] = []
    private var free: [Int] = []

    /// A picture came (true: in place of an older one of the same key) or went. Called on the main thread.
    var onChange: ((TileKey, _ replaced: Bool) -> Void)?
    /// Everything went.
    var onReset: (() -> Void)?

    /// Nil when the files cannot be used (another copy of the app has them open, the disk is full).
    init?(folder: URL) {
        self.folder = folder
        guard open() else { return nil }
    }
    deinit { close() }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }

    private func open() -> Bool {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        index = Darwin.open(path("index"), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard index >= 0, flock(index, LOCK_EX | LOCK_NB) == 0 else { close(); return false }
        files = TileSize.allCases.map { Darwin.open(path("\($0.side)"), O_RDWR | O_CREAT | O_CLOEXEC, 0o600) }
        guard files.allSatisfy({ $0 >= 0 }) else { close(); return false }
        places = [:]; records = []; free = []
        var st = stat()
        guard fstat(index, &st) == 0 else { close(); return false }
        let n = Int(st.st_size) / Self.recordBytes
        guard n > 0 else { return true }
        var raw = [UInt8](repeating: 0, count: n * Self.recordBytes)
        guard pread(index, &raw, raw.count, 0) == raw.count else { close(); return false }
        records.reserveCapacity(n)
        raw.withUnsafeBytes { p in
            for i in 0..<n {
                let o = i * Self.recordBytes
                func u64(_ k: Int) -> UInt64 { p.loadUnaligned(fromByteOffset: o + k, as: UInt64.self) }
                func u32(_ k: Int) -> UInt32 { p.loadUnaligned(fromByteOffset: o + k, as: UInt32.self) }
                let key = TileKey(a: u64(0), b: u64(8))
                guard key.a != 0 || key.b != 0, places[key] == nil else { records.append(nil); free.append(i); continue }
                records.append(Record(key: key, owner: TileKey(a: u64(16), b: u64(24)), made: Int64(bitPattern: u64(32)), crc: (u32(40), u32(44))))
                places[key] = i
            }
        }
        return true
    }

    private func close() {
        for f in files + [index] where f >= 0 { Darwin.close(f) }
        files = [-1, -1]; index = -1
    }

    var count: Int { lock.withLock { places.count } }
    func has(_ key: TileKey) -> Bool { lock.withLock { places[key] != nil } }
    /// When it was made (seconds since 1970).
    func made(_ key: TileKey) -> Int64? { lock.withLock { places[key].flatMap { records[$0]?.made } } }

    /// Reads a picture into `buffer` (`size.bytes` long). False when it is not there or not whole.
    func read(_ key: TileKey, _ size: TileSize, into buffer: UnsafeMutableRawPointer) -> Bool {
        lock.lock()
        guard let place = places[key], let r = records[place] else { lock.unlock(); return false }
        let f = files[size == .tiny ? 0 : 1]
        // (held while reading: a file being closed or a place given to another picture cannot come between)
        let n = pread(f, buffer, size.bytes, off_t(place * size.bytes))
        lock.unlock()
        let crc = size == .tiny ? r.crc.tiny : r.crc.mid
        if n == size.bytes, Self.checksum(buffer, size.bytes) == crc { return true }
        forget(key, ifMade: r.made)
        return false
    }

    /// Every tiny picture, `chunk` places at a time and at most `limit` in all: for filling the
    /// memory at the start. Damaged ones are left out.
    func readTiny(chunk: Int, limit: Int, _ body: ([(key: TileKey, offset: Int)], UnsafeRawPointer) -> Void) {
        let size = TileSize.tiny.bytes
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk * size, alignment: 16)
        defer { buffer.deallocate() }
        var first = 0, given = 0
        while given < limit {
            lock.lock()
            guard first < records.count else { lock.unlock(); return }
            let part = Array(records[first..<min(records.count, first + chunk)])
            let n = pread(files[0], buffer, part.count * size, off_t(first * size))
            lock.unlock()
            var good: [(key: TileKey, offset: Int)] = []
            for (i, r) in part.enumerated() {
                guard let r, (i + 1) * size <= n, Self.checksum(buffer + i * size, size) == r.crc.tiny else { continue }
                good.append((r.key, i * size))
            }
            if !good.isEmpty { body(good, buffer) }
            given += good.count
            first += chunk
        }
    }

    /// Files a picture. `owner` is the photo it belongs to (an edited version goes with its photo).
    @discardableResult
    func put(_ image: CGImage, key: TileKey, owner: TileKey, made: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        guard let tiny = Self.pack(image, side: TileSize.tiny.side), let mid = Self.pack(image, side: TileSize.mid.side) else { return false }
        let r = Record(key: key, owner: owner, made: made, crc: (Self.checksum(tiny), Self.checksum(mid)))
        lock.lock()
        guard index >= 0 else { lock.unlock(); return false }
        let old = places[key]
        let place = free.popLast() ?? records.count
        if place == records.count { records.append(nil) }
        guard write(tiny, files[0], place * tiny.count), write(mid, files[1], place * mid.count), writeRecord(r, place) else {
            free.append(place)
            lock.unlock()
            return false
        }
        records[place] = r
        places[key] = place
        if let old { clear(old) }
        lock.unlock()
        tell(key, old != nil)
        return true
    }

    /// Takes out what belongs to no photo any more.
    func keep(owners live: Set<TileKey>) {
        lock.lock()
        let gone = records.enumerated().filter { $0.element.map { !live.contains($0.owner) } ?? false }
        if gone.count == places.count, !gone.isEmpty {
            // (the whole library went: nothing of it stays on the disk)
            for f in files + [index] { ftruncate(f, 0) }
            places = [:]; records = []; free = []
            lock.unlock()
            DispatchQueue.main.async { self.onReset?() }
            return
        }
        lock.unlock()
        // (one at a time: a grid being drawn must not wait for thousands of them)
        for (_, r) in gone { forget(r!.key, ifMade: r!.made); tell(r!.key, true) }
    }

    /// The files were deleted under it (the caches were cleared): starts anew.
    func reopenIfDeleted() {
        lock.lock()
        let whole = (["index"] + TileSize.allCases.map { "\($0.side)" }).enumerated().allSatisfy { i, name in
            var here = stat(), there = stat()
            return fstat(i == 0 ? index : files[i - 1], &here) == 0 && stat(path(name), &there) == 0 && here.st_ino == there.st_ino
        }
        guard !whole else { lock.unlock(); return }
        close()
        for name in ["index"] + TileSize.allCases.map({ "\($0.side)" }) { unlink(path(name)) }
        places = [:]; records = []; free = []
        _ = open()
        lock.unlock()
        DispatchQueue.main.async { self.onReset?() }
    }

    private func forget(_ key: TileKey, ifMade made: Int64) {
        lock.lock()
        guard let i = places[key], records[i]?.made == made else { lock.unlock(); return }
        places[key] = nil
        clear(i)
        lock.unlock()
    }

    /// Empties a place, the pictures too: a deleted photo leaves nothing behind. (Locked.)
    private func clear(_ place: Int) {
        guard writeRecord(nil, place) else { return }
        records[place] = nil
        for s in TileSize.allCases { _ = write(Data(count: s.bytes), files[s == .tiny ? 0 : 1], place * s.bytes) }
        free.append(place)
    }

    private func tell(_ key: TileKey, _ replaced: Bool) { DispatchQueue.main.async { self.onChange?(key, replaced) } }

    private func write(_ d: Data, _ file: Int32, _ offset: Int) -> Bool {
        d.withUnsafeBytes { pwrite(file, $0.baseAddress, d.count, off_t(offset)) } == d.count
    }
    private func writeRecord(_ r: Record?, _ place: Int) -> Bool {
        var d = Data()
        if let r {
            for v in [r.key.a, r.key.b, r.owner.a, r.owner.b, UInt64(bitPattern: r.made)] { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
            for v in [r.crc.tiny, r.crc.mid] { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
        } else { d = Data(count: Self.recordBytes) }
        return write(d, index, place * Self.recordBytes)
    }

    private static func checksum(_ d: Data) -> UInt32 { d.withUnsafeBytes { checksum($0.baseAddress!, d.count) } }
    private static func checksum(_ p: UnsafeRawPointer, _ n: Int) -> UInt32 {
        UInt32(truncatingIfNeeded: crc32(0, p.assumingMemoryBound(to: UInt8.self), uInt(n)))
    }

    /// The picture filling a square, compressed (ASTC, 4 × 4 dots a block) without the file's header.
    static func pack(_ image: CGImage, side n: Int) -> Data? {
        guard image.width > 0, image.height > 0,
              let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        c.interpolationQuality = .high
        // (the encoder writes the lowest row first, a texture begins with the highest)
        c.translateBy(x: 0, y: CGFloat(n))
        c.scaleBy(x: 1, y: -1)
        let s = CGFloat(n), w = CGFloat(image.width), h = CGFloat(image.height), k = max(s / w, s / h)
        c.draw(image, in: CGRect(x: (s - w * k) / 2, y: (s - h * k) / 2, width: w * k, height: h * k))
        let out = NSMutableData()
        guard let small = c.makeImage(), let d = CGImageDestinationCreateWithData(out, "org.khronos.astc" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, small, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
        let header = 16, body = n / 4 * (n / 4) * 16
        guard CGImageDestinationFinalize(d), out.length == header + body else { return nil }
        let data = out as Data
        guard data.prefix(6).elementsEqual([0x13, 0xAB, 0xA1, 0x5C, 4, 4]) else { return nil }
        return data.subdata(in: header..<header + body)
    }
}

/// Pictures of one size in the graphics memory: slices of a few large textures, each handed out
/// as a texture of its own. Main thread only.
final class TileShelf {
    let size: TileSize
    let capacity: Int
    private let device: MTLDevice
    private struct Slot { var key: TileKey?; var used: TimeInterval = 0; var view: MTLTexture? }
    private var arrays: [MTLTexture] = []
    private var slots: [Slot] = []
    private var places: [TileKey: Int] = [:]
    private var free: [Int] = []
    private var hand = 0
    static let perArray = 256
    /// A slice may still be read by a frame on its way: its place is given away only after this long.
    private static let rest: TimeInterval = 0.25

    init(device: MTLDevice, size: TileSize, capacity: Int) {
        self.device = device
        self.size = size
        self.capacity = (capacity + Self.perArray - 1) / Self.perArray * Self.perArray
    }

    var count: Int { places.count }

    static func makeArray(_ device: MTLDevice, _ size: TileSize) -> MTLTexture? {
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .astc_4x4_ldr
        d.width = size.side
        d.height = size.side
        d.arrayLength = perArray
        d.usage = [.shaderRead, .pixelFormatView]
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)
    }
    static func fill(_ array: MTLTexture, slice: Int, _ size: TileSize, _ bytes: UnsafeRawPointer) {
        array.replace(region: MTLRegionMake2D(0, 0, size.side, size.side), mipmapLevel: 0, slice: slice, withBytes: bytes, bytesPerRow: size.bytesPerRow, bytesPerImage: 0)
    }

    func texture(_ key: TileKey, now: TimeInterval) -> MTLTexture? {
        guard let i = places[key] else { return nil }
        slots[i].used = now
        if let v = slots[i].view { return v }
        let s = i % Self.perArray
        let v = arrays[i / Self.perArray].makeTextureView(pixelFormat: .astc_4x4_ldr, textureType: .type2D, levels: 0..<1, slices: s..<s + 1)
        slots[i].view = v
        return v
    }

    /// Puts a picture in, in the place of one not drawn lately when it is full. False when every place is in use.
    func add(_ key: TileKey, _ bytes: UnsafeRawPointer, now: TimeInterval) -> Bool {
        if places[key] != nil { return true }
        guard let i = place(now) else { return false }
        Self.fill(arrays[i / Self.perArray], slice: i % Self.perArray, size, bytes)
        slots[i].key = key
        slots[i].used = now
        places[key] = i
        return true
    }

    /// Takes over an array that was filled on another thread.
    func adopt(_ array: MTLTexture, _ keys: [TileKey]) {
        guard slots.count + Self.perArray <= capacity else { return }
        let first = slots.count
        arrays.append(array)
        for s in 0..<Self.perArray {
            if s < keys.count, places[keys[s]] == nil {
                slots.append(Slot(key: keys[s]))
                places[keys[s]] = first + s
            } else { slots.append(Slot()); free.append(first + s) }
        }
    }

    func remove(_ key: TileKey) {
        guard let i = places.removeValue(forKey: key) else { return }
        // (not into `free`: a frame may still be reading it; the hand comes by later)
        slots[i].key = nil
    }

    func removeAll() { arrays = []; slots = []; places = [:]; free = []; hand = 0 }

    private func place(_ now: TimeInterval) -> Int? {
        if let i = free.popLast() { return i }
        if slots.count < capacity, let a = Self.makeArray(device, size) {
            let first = slots.count
            arrays.append(a)
            for _ in 0..<Self.perArray { slots.append(Slot()) }
            free = Array((first + 1..<first + Self.perArray).reversed())
            return first
        }
        for _ in 0..<min(512, slots.count) {
            let i = hand
            hand = (hand + 1) % slots.count
            guard now - slots[i].used > Self.rest else { continue }
            if let k = slots[i].key { places[k] = nil; slots[i].key = nil }
            return i
        }
        return nil
    }
}

/// The store and its two shelves, one for all grids. Main thread only.
final class TileLibrary {
    static let changed = Notification.Name("GridTilesChanged")
    let store: TileStore
    private let tiny: TileShelf, mid: TileShelf
    private let device: MTLDevice
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: TileSize.mid.bytes, alignment: 16)
    private var told = false
    private var version = 0

    /// Nil where the graphics chip cannot read the format (some simulators).
    init?(store: TileStore, device: MTLDevice, tinyMB: Int, midMB: Int) {
        guard device.supportsFamily(.apple2) else { return nil }
        self.store = store
        self.device = device
        tiny = TileShelf(device: device, size: .tiny, capacity: tinyMB << 20 / TileSize.tiny.bytes)
        mid = TileShelf(device: device, size: .mid, capacity: midMB << 20 / TileSize.mid.bytes)
        store.onChange = { [weak self] key, replaced in
            guard let self else { return }
            if replaced { self.tiny.remove(key); self.mid.remove(key) }
            self.tell()
        }
        store.onReset = { [weak self] in
            guard let self else { return }
            self.version += 1
            self.tiny.removeAll(); self.mid.removeAll()
            self.tell()
        }
        fill()
    }
    deinit { buffer.deallocate() }

    /// Grids look again at what they had no picture for: at most a few times a second.
    private func tell() {
        guard !told else { return }
        told = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.told = false
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }

    /// Brings every tiny picture into the memory, on another thread.
    private func fill() {
        let store = store, device = device, limit = tiny.capacity, version = version
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            store.readTiny(chunk: TileShelf.perArray, limit: limit) { good, bytes in
                guard let a = TileShelf.makeArray(device, .tiny) else { return }
                for (s, g) in good.enumerated() { TileShelf.fill(a, slice: s, .tiny, bytes + g.offset) }
                let keys = good.map(\.key)
                DispatchQueue.main.async {
                    guard let self, self.version == version else { return }
                    // (one deleted meanwhile does not come back)
                    self.tiny.adopt(a, keys)
                    for k in keys where !store.has(k) { self.tiny.remove(k) }
                    self.tell()
                }
            }
        }
    }

    /// The picture for a tile, the sharper one when it is wanted and can be had before `deadline`.
    /// `sharp` says whether it is the sharper one.
    func texture(_ key: TileKey, wantsMid: Bool, now: TimeInterval, deadline: TimeInterval) -> (texture: MTLTexture, sharp: Bool)? {
        if wantsMid {
            if let t = mid.texture(key, now: now) { return (t, true) }
            if CACurrentMediaTime() < deadline, store.read(key, .mid, into: buffer), mid.add(key, buffer, now: now), let t = mid.texture(key, now: now) { return (t, true) }
        }
        if let t = tiny.texture(key, now: now) { return (t, false) }
        guard store.read(key, .tiny, into: buffer), tiny.add(key, buffer, now: now), let t = tiny.texture(key, now: now) else { return nil }
        return (t, false)
    }

    /// Memory is short: the sharper ones go, they are back in a moment.
    func shed() { mid.removeAll() }
}
