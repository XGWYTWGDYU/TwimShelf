import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Photos and videos on their way out of the app by dragging. What the drag carries is looked at
/// when it begins; what is only on another device is fetched once it is dropped. Nothing is handed
/// over before every file of the batch is here, and when one cannot be had none goes.
@MainActor
final class DragExport {
    struct Part: Sendable { let id: String, name: String, type: UTType }
    let parts: [Part]
    /// The files, when all of them are on this device already.
    let here: [URL]?

    private let away: Int
    private var gathering: Task<[URL], Error>?
    private var stage: URL?
    private var written: [URL] = []
    private var delivered: Set<Int> = [], busy = 0, turn = 0
    /// Over: it was said how it ended. Failed: nothing more is given out. (After a good end the same
    /// file may be asked for again: some apps look at it before they take it.)
    private var over = false, failed = false
    private let model = DragProgress()
    #if os(iOS)
    private var background = UIBackgroundTaskIdentifier.invalid
    #endif

    enum Problem: LocalizedError {
        case unavailable
        var errorDescription: String? { L("drag.failed.unavailable") }
    }

    init?(_ items: [FeedItem]) {
        guard !items.isEmpty else { return nil }
        let files = items.map { item -> URL? in
            guard let vp = Core.mediaViewPath(item.mediaId), vp.original else { return nil }
            return vp.url
        }
        parts = zip(items, files).map { item, file in
            let name = file?.lastPathComponent ?? (item.path as NSString).lastPathComponent
            return Part(id: item.mediaId, name: name, type: UTType(filenameExtension: (name as NSString).pathExtension) ?? (item.kind == .video ? .movie : .image))
        }
        away = files.count { $0 == nil }
        here = away == 0 ? files.compactMap { $0 } : nil
    }

    // MARK: Gathering

    /// Copies of all the files, once every one is here. (Copies: an original could be moved to
    /// the other devices again while the rest still comes. On the same disk they take no space.)
    private func files() async throws -> [URL] {
        if failed { throw CancellationError() }
        if let gathering { return try await gathering.value }
        model.line = away > 0 ? L("drag.fetching", 0, parts.count) : L("drag.running", 0, parts.count)
        model.cancel = { [weak self] in self?.gathering?.cancel(); self?.end(CancellationError()) }
        ExportCard.show(model)
        #if os(iOS)
        background = UIApplication.shared.beginBackgroundTask { [weak self] in MainActor.assumeIsolated { self?.end(Problem.unavailable) } }
        #endif
        let t = Task { try await self.gather() }
        gathering = t
        return try await t.value
    }

    private func gather() async throws -> [URL] {
        let fm = FileManager.default
        let dir = (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: Core.libraryDirectory, create: true))
            ?? fm.temporaryDirectory.appendingPathComponent("drag-" + UUID().uuidString, isDirectory: true)
        stage = dir
        var out: [URL] = []
        for (i, part) in parts.enumerated() {
            try Task.checkCancellation()
            let outcome = await OffloadSupport.ensureOriginal(part.id) { [model, parts] st in model.share = (Double(i) + (st.progress ?? 0)) / Double(parts.count) }
            try Task.checkCancellation()
            guard case .done(let url) = outcome else { throw Problem.unavailable }
            let to = dir.appendingPathComponent("\(i)", isDirectory: true).appendingPathComponent(part.name)
            try await Task.detached(priority: .userInitiated) {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: url, to: to)
            }.value
            out.append(to)
            if away > 0 {
                model.line = L("drag.fetching", i + 1, parts.count)
                model.share = Double(i + 1) / Double(parts.count)
            }
        }
        try Task.checkCancellation()
        model.share = 0
        model.line = L("drag.running", 0, parts.count)
        return out
    }

    // MARK: Handing over

    /// Writes one file of the batch where it was promised (the Mac).
    func write(_ i: Int, to url: URL) async throws {
        busy += 1
        defer { busy -= 1; settleSoon() }
        do {
            let file = try await files()[i]
            if failed { throw CancellationError() }
            try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: file, to: url) }.value
            // another one failed meanwhile: this one does not stay either
            if failed { try? FileManager.default.removeItem(at: url); throw CancellationError() }
            written.append(url)
            handedOver(i)
        } catch { end(error); throw error }
    }

    /// The file for one drag item, handed to `done` (iPhone and iPad: the system copies it).
    func load(_ i: Int, _ done: (URL?, Error?) -> Void) async {
        busy += 1
        defer { busy -= 1; settleSoon() }
        do {
            let file = try await files()[i]
            if failed { throw CancellationError() }
            done(file, nil)
            handedOver(i)
        } catch { done(nil, error); end(error) }
    }

    private func handedOver(_ i: Int) {
        delivered.insert(i)
        model.share = Double(delivered.count) / Double(parts.count)
        model.line = L("drag.running", delivered.count, parts.count)
        if delivered.count >= parts.count { end(nil) }
    }

    /// Some places take only a part of what is dropped: it is over when nothing more is asked for.
    private func settleSoon() {
        turn += 1
        let mine = turn
        Task {
            try? await Task.sleep(for: .seconds(5))
            if mine == turn, busy == 0, !delivered.isEmpty { end(nil) }
        }
    }

    /// The drop of files that were all here: the other app copies them itself.
    func dropped() {
        delivered = Set(parts.indices)
        end(nil)
    }

    private func end(_ error: Error?) {
        guard !over else { return }
        over = true
        failed = error != nil
        ExportCard.hide(model)
        if let error {
            // what was already written goes again: all of them or none
            for url in written { try? FileManager.default.removeItem(at: url) }
            if !(error is CancellationError) {
                AppLog.error("export", error.localizedDescription)
                ExportCard.say(L("drag.failed", error.localizedDescription), failed: true)
            }
        } else {
            ExportCard.say(L("drag.done", delivered.count), failed: false)
        }
        // (the system may still be copying the last ones)
        let stage = stage
        Task.detached { try? await Task.sleep(for: .seconds(error == nil ? 120 : 1)); if let stage { try? FileManager.default.removeItem(at: stage) } }
        #if os(iOS)
        if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
        #endif
    }
}

#if os(macOS)
/// One file of a drag that is written after the drop.
final class DragPromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    private var export: DragExport?
    private var index = 0, name = ""
    private static let queue: OperationQueue = { let q = OperationQueue(); q.qualityOfService = .userInitiated; return q }()

    @MainActor static func all(_ export: DragExport) -> [DragPromise] {
        export.parts.enumerated().map { i, part in
            let p = DragPromise()
            p.fileType = part.type.identifier
            p.delegate = p
            (p.export, p.index, p.name) = (export, i, part.name)
            return p
        }
    }
    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType type: String) -> String {
        name
    }
    func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { Self.queue }
    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let export else { return completionHandler(CocoaError(.fileNoSuchFile)) }
        let i = index
        Task { @MainActor in
            do { try await export.write(i, to: url); completionHandler(nil) } catch { completionHandler(error) }
        }
    }
}
#else
extension DragExport {
    /// The batch as the system drags it.
    func dragItems() -> [UIDragItem] {
        parts.enumerated().map { i, part in
            let p = NSItemProvider()
            p.suggestedName = (part.name as NSString).deletingPathExtension
            p.registerFileRepresentation(forTypeIdentifier: part.type.identifier, fileOptions: [], visibility: .all) { done in
                Task { @MainActor in await self.load(i) { done($0, false, $1) } }
                return nil
            }
            return UIDragItem(itemProvider: p)
        }
    }
}
#endif

// MARK: Progress

@MainActor
final class DragProgress: ObservableObject {
    @Published var line = ""
    @Published var share = 0.0
    @Published var said: (text: String, failed: Bool)?
    var cancel: () -> Void = {}
}

/// How far an export is, over the foot of the window, with a way to stop it.
struct ExportCard: View {
    @ObservedObject var model: DragProgress

    var body: some View {
        Group {
            if let said = model.said {
                Label(said.text, systemImage: said.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .multilineTextAlignment(.leading)
            } else {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.line).monospacedDigit()
                        ProgressView(value: min(1, max(0, model.share)))
                    }
                    Button(L("common.cancel")) { model.cancel() }.accessibilityIdentifier("dragExportCancel")
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 18).padding(.vertical, 12)
        .frame(width: 340)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityIdentifier("dragExport")
    }

    #if os(macOS)
    private typealias Host = NSView
    #else
    private typealias Host = UIView
    #endif
    @MainActor private static var shown: [ObjectIdentifier: Host] = [:]

    @MainActor static func show(_ model: DragProgress) {
        #if os(macOS)
        guard let into = (NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.contentView != nil && $0.canBecomeMain })?.contentView else { return }
        let v = NSHostingView(rootView: ExportCard(model: model))
        #else
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let into = windows.first(where: \.isKeyWindow) ?? windows.first else { return }
        let v: UIView = UIHostingController(rootView: ExportCard(model: model)).view
        v.backgroundColor = .clear
        #endif
        v.translatesAutoresizingMaskIntoConstraints = false
        into.addSubview(v)
        NSLayoutConstraint.activate([v.centerXAnchor.constraint(equalTo: into.centerXAnchor), v.bottomAnchor.constraint(equalTo: into.safeAreaLayoutGuide.bottomAnchor, constant: -60)])
        shown[ObjectIdentifier(model)] = v
    }

    @MainActor static func hide(_ model: DragProgress) { shown.removeValue(forKey: ObjectIdentifier(model))?.removeFromSuperview() }

    /// The same place for a word on how it ended, where the system may not say it.
    @MainActor static func say(_ text: String, failed: Bool) {
        let m = DragProgress()
        m.said = (text, failed)
        show(m)
        Task { try? await Task.sleep(for: .seconds(failed ? 6 : 3)); hide(m) }
    }
}
