import AppKit
import SwiftUI
import UniformTypeIdentifiers
import os

/// Files dragged onto the main window: the share page offers them as a sheet, and they go in as
/// loose media; what comes from Photos goes in as 从相册导入, as a share from Photos does. (The
/// window's delegate receives what no view under the pointer takes, such as the drop area of
/// 下载帖子.) Finder hands over files; Photos, Mail and others may only promise them, and write
/// them into a temporary folder after the drop (`PromisedFiles`).
@MainActor
extension AppDelegate: NSWindowDelegate {
    private static var dropModel: ShareSheetModel?
    private static var promised: PromisedFiles?

    func installDropImport() {
        window.delegate = self
        window.registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        #if DEBUG
        if let dir = ProcessInfo.processInfo.environment["TL_TEST_DROP"] {
            let urls = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.offerDropped(urls) }
        }
        #endif
    }

    private func dropped(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// Photos puts this type of its own on every drag of its pictures and videos (whether it
    /// hands over files or promises them); no other app does. A future macOS without it only
    /// means such drops are no longer marked 从相册导入.
    private static let photosAsset = NSPasteboard.PasteboardType("com.apple.photos.object-reference.asset")

    private func fromPhotos(_ info: NSDraggingInfo) -> Bool {
        info.draggingPasteboard.pasteboardItems?.contains { $0.types.contains(Self.photosAsset) } ?? false
    }

    private func promises(_ info: NSDraggingInfo) -> [NSFilePromiseReceiver] {
        info.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver] ?? []
    }

    private func accepts(_ info: NSDraggingInfo) -> Bool {
        guard Self.dropModel == nil else { return false }
        let pb = info.draggingPasteboard
        return pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pb.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
    }

    @objc func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { accepts(sender) ? .copy : [] }
    @objc func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { accepts(sender) ? .copy : [] }
    @objc func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { accepts(sender) }

    @objc func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        #if DEBUG
        Logger(subsystem: "TwimShelf", category: "drop").info("drop types: \((sender.draggingPasteboard.types ?? []).map(\.rawValue).joined(separator: ", "), privacy: .public)")
        #endif
        let album = fromPhotos(sender)
        // a file URL wins: what Finder drags may also carry promises
        let urls = dropped(sender)
        if !urls.isEmpty {
            offerDropped(urls, fromPhotos: album)
            return true
        }
        // the promises are asked for now, while the drag lasts; the sheet waits for each file
        let receivers = promises(sender)
        guard !receivers.isEmpty, let files = PromisedFiles(receivers) else { return false }
        Self.promised = files
        offer(files.providers, fromPhotos: album)
        return true
    }

    /// Files dropped on the window (or given by a debug run).
    func offerDropped(_ urls: [URL], fromPhotos: Bool = false) {
        offer(urls.compactMap { url in
            let p = NSItemProvider(contentsOf: url)
            p?.suggestedName = url.lastPathComponent
            return p
        }, fromPhotos: fromPhotos)
    }

    private func offer(_ providers: [NSItemProvider], fromPhotos: Bool) {
        guard Self.dropModel == nil, !providers.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        let model = ShareSheetModel()
        model.dropped = true
        model.fromPhotos = fromPhotos
        Self.dropModel = model
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        func done() {
            Self.dropModel = nil
            Self.promised?.remove()
            Self.promised = nil
        }
        host.rootView = AnyView(ShareSheetView(model: model, close: { [weak host] in
            Self.dropModel?.close()
            done()
            host?.dismiss(nil)
        }, onHeight: { [weak host] h in
            if h > 0 { host?.preferredContentSize = NSSize(width: 420, height: h) }
        }).frame(width: 420))
        host.sizingOptions = []
        host.preferredContentSize = NSSize(width: 420, height: 320)
        model.onFinish = { [weak host] in
            done()
            host?.dismiss(nil)
            ShareInbox.importPending()
        }
        window.contentViewController?.presentAsSheet(host)
        model.start(providers)
    }
}

/// Files a drag source promised (Photos, Mail, Safari's images …), written into a temporary folder
/// of their own after the drop. Each promise becomes a provider that hands its file over once the
/// source has written it, so the sheet shows its progress as for any other share.
final class PromisedFiles: @unchecked Sendable {
    let folder: URL
    private(set) var providers: [NSItemProvider] = []
    private let lock = NSLock()
    private var results: [Int: Result<URL, Error>] = [:]
    private var waiting: [Int: [(Result<URL, Error>) -> Void]] = [:]
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        return q
    }()

    init?(_ receivers: [NSFilePromiseReceiver]) {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("TwimShelf-drop-" + UUID().uuidString, isDirectory: true)
        for (i, r) in receivers.enumerated() {
            // a folder for each promise: two sources may name their files alike
            let dir = folder.appendingPathComponent(String(i), isDirectory: true)
            guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
            r.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: queue) { [weak self] url, error in
                self?.resolve(i, error.map { .failure($0) } ?? .success(url))
            }
            providers.append(provider(i, r))
        }
    }

    /// The promise's first file, offered as the type it was promised as (by its name, when the
    /// source names no still or movie type).
    private func provider(_ i: Int, _ r: NSFilePromiseReceiver) -> NSItemProvider {
        let name = r.fileNames.first
        let promised = r.fileTypes.compactMap(UTType.init).first { $0.conforms(to: .image) || $0.conforms(to: .movie) }
        let byName = name.flatMap { UTType(filenameExtension: ($0 as NSString).pathExtension) }
        let type = promised ?? byName ?? .image
        let p = NSItemProvider()
        p.suggestedName = name.map { ($0 as NSString).deletingPathExtension }
        p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { [weak self] done in
            guard let self else { done(nil, false, CocoaError(.fileReadUnknown)); return nil }
            self.wait(i) { result in
                switch result {
                case .success(let url): done(url, false, nil)
                case .failure(let error): done(nil, false, error)
                }
            }
            return nil
        }
        return p
    }

    private func resolve(_ i: Int, _ result: Result<URL, Error>) {
        lock.lock()
        guard results[i] == nil else { lock.unlock(); return }   // a promise of several files: the first
        results[i] = result
        let calls = waiting.removeValue(forKey: i) ?? []
        lock.unlock()
        calls.forEach { $0(result) }
    }

    private func wait(_ i: Int, _ call: @escaping (Result<URL, Error>) -> Void) {
        lock.lock()
        if let r = results[i] { lock.unlock(); call(r); return }
        waiting[i, default: []].append(call)
        lock.unlock()
    }

    /// The temporary folder, once the sheet copied what it needed (or was closed).
    func remove() {
        let folder = folder
        queue.addOperation { try? FileManager.default.removeItem(at: folder) }
    }
}
