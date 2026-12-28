import AppKit
import AVFoundation
import ImageIO

/// Off-main thumbnail decoding with an in-memory cache (AppKit counterpart of MediaLoader).
final class MacMediaLoader {
    static let shared = MacMediaLoader()
    private let cache = NSCache<NSString, NSImage>()
    private let queue = DispatchQueue(label: "mac.media.decode", qos: .userInitiated, attributes: .concurrent)

    private var pressureObserver: NSObjectProtocol?
    private var generation = 0
    init() {
        cache.totalCostLimit = 192 * 1024 * 1024
        pressureObserver = NotificationCenter.default.addObserver(forName: MemoryPressure.changed, object: nil, queue: .main) { [weak self] _ in self?.forget() }
        Self.targetSpace = NSScreen.main?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
    }

    /// The screen's color space: pictures are converted to it while decoding, on a worker.
    /// Otherwise Core Animation converts every picture on the main thread as it first draws it,
    /// which was the largest single cost of a fast scroll.
    nonisolated(unsafe) private static var targetSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Drops cached thumbnails (after a file was replaced).
    func forget() { generation &+= 1; cache.removeAllObjects(); reported.removeAll(); prefetchJobs = [] }
    deinit { if let pressureObserver { NotificationCenter.default.removeObserver(pressureObserver) } }

    private func resolvedSource(_ item: FeedItem) -> (path: String, isVideo: Bool)? {
        if !item.isOffloaded {
            return (item.path, item.kind == .video)
        }
        guard let vp = Core.mediaViewPath(item.mediaId) else { return nil }
        return (vp.path, vp.original && item.kind == .video)
    }

    /// Whether a picture is already decoded (shown at once, no fade).
    func isCached(_ item: FeedItem, maxPixel: CGFloat) -> Bool {
        if cache.object(forKey: "\(item.path)@\(Int(maxPixel))" as NSString) != nil { return true }
        if item.isOffloaded, let vp = Core.mediaViewPath(item.mediaId) {
            return cache.object(forKey: "\(vp.path)@\(Int(maxPixel))" as NSString) != nil
        }
        return false
    }

    func anyCached(_ item: FeedItem, near maxPixel: CGFloat) -> NSImage? {
        let p = resolvedSource(item)?.path ?? item.path
        for size in [maxPixel, 600, 1200, 1280, 1600, 2048].sorted(by: { abs($0 - maxPixel) < abs($1 - maxPixel) }) {
            if let img = cache.object(forKey: "\(p)@\(Int(size))" as NSString) { return img }
        }
        return nil
    }

    /// Synchronous cache-backed decode for immediate full-aspect-ratio transition posters
    /// (avoids morphing a low-res square-cropped Metal grid thumbnail).
    func loadSync(_ item: FeedItem, maxPixel: CGFloat) -> NSImage? {
        guard let src = resolvedSource(item) else { return nil }
        let key = "\(src.path)@\(Int(maxPixel))"
        if let img = cache.object(forKey: key as NSString) { return img }
        let job = Job(key: key, path: src.path, isVideo: src.isVideo, maxPixel: maxPixel)
        let img = autoreleasepool { Self.decode(job) }
        if let img, let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cache.setObject(img, forKey: key as NSString, cost: cg.width * cg.height * 4)
        }
        return img
    }

    /// Media that failed to decode are reported to the core once per launch, which verifies the
    /// file and records the damage (the card then shows a badge and offers a re-download).
    private var reported = Set<String>()
    func reportIfBroken(_ item: FeedItem) {
        guard !item.isOffloaded, !reported.contains(item.mediaId) else { return }
        reported.insert(item.mediaId)
        // async all the way (a thread blocked on a semaphore while Swift concurrency loads the
        // asset could starve the shared thread pool)
        Task.detached(priority: .utility) {
            // A video whose poster frame failed may still play fine: only an unplayable one counts.
            if item.kind == .video, (try? await AVURLAsset(url: item.fileURL).load(.isPlayable)) == true { return }
            let reason = Core.reportBad(item.mediaId)
            if reason != item.bad { await MainActor.run { NotificationCenter.default.post(name: .libraryChanged, object: nil) } }
        }
    }

    /// A request a caller may cancel (a card scrolled away no longer needs its picture).
    typealias Token = UInt64

    @discardableResult
    func load(_ item: FeedItem, maxPixel: CGFloat, completion: @escaping (NSImage?) -> Void) -> Token? {
        guard let src = resolvedSource(item) else { completion(nil); return nil }
        return load(path: src.path, isVideo: src.isVideo, maxPixel: maxPixel, completion: completion)
    }

    /// Cached pictures come back at once (no flash); others are decoded by a few workers, the
    /// newest request first, so a fast scroll decodes what is on screen now instead of a backlog
    /// of cards already gone. Main thread only.
    @discardableResult
    func load(path: String, isVideo: Bool, maxPixel: CGFloat, completion: @escaping (NSImage?) -> Void) -> Token? {
        dispatchPrecondition(condition: .onQueue(.main))
        let key = "\(path)@\(Int(maxPixel))"
        if let img = cache.object(forKey: key as NSString) { completion(img); return nil }
        nextToken += 1
        let token = nextToken
        waiting[key, default: []].append((token, completion))
        tokenKey[token] = key
        #if DEBUG
        let t0 = CACurrentMediaTime(); debugRequests += 1
        debugStart[token] = t0
        #endif
        if !running.contains(key) {
            prefetchJobs.removeAll { $0.key == key }
            jobs.removeAll { $0.key == key }
            jobs.append(Job(key: key, path: path, isVideo: isVideo, maxPixel: maxPixel))
        }
        pump()
        return token
    }

    /// Forgets a request; its picture is not decoded if nobody else wants it.
    func cancel(_ token: Token?) {
        guard let token, let k = tokenKey.removeValue(forKey: token), let list = waiting[k] else { return }
        let rest = list.filter { $0.0 != token }
        waiting[k] = rest.isEmpty ? nil : rest
        if rest.isEmpty { jobs.removeAll { $0.key == k } }
    }

    /// Decodes pictures about to scroll into view, after everything visible.
    func prefetch(_ items: [FeedItem], maxPixel: CGFloat) {
        var fresh: [Job] = []
        for it in items {
            guard let src = resolvedSource(it) else { continue }
            let key = "\(src.path)@\(Int(maxPixel))"
            guard cache.object(forKey: key as NSString) == nil, !running.contains(key), !jobs.contains(where: { $0.key == key }) else { continue }
            fresh.append(Job(key: key, path: src.path, isVideo: src.isVideo, maxPixel: maxPixel))
        }
        prefetchJobs = Array((prefetchJobs.filter { j in !fresh.contains { $0.key == j.key } } + fresh).suffix(24))
        pump()
    }

    private struct Job { let key: String; let path: String; let isVideo: Bool; let maxPixel: CGFloat }
    private var nextToken: Token = 0
    private var waiting: [String: [(Token, (NSImage?) -> Void)]] = [:]
    private var tokenKey: [Token: String] = [:]
    private var jobs: [Job] = []          // wanted now, newest last
    private var prefetchJobs: [Job] = []  // ahead of the scroll, newest last
    private var running = Set<String>()
    private let workers = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2))

    private func pump() {
        while running.count < workers, let job = jobs.popLast() ?? prefetchJobs.popLast() {
            running.insert(job.key)
            let version = generation
            queue.async { [weak self] in
                let img = autoreleasepool { Self.decode(job) }
                DispatchQueue.main.async { self?.finish(job, img, version: version) }
            }
        }
    }

    private func finish(_ job: Job, _ img: NSImage?, version: Int) {
        #if DEBUG
        let tf = CACurrentMediaTime(); defer { debugFinishTime += CACurrentMediaTime() - tf }
        #endif
        running.remove(job.key)
        if version == generation, let img, let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cache.setObject(img, forKey: job.key as NSString, cost: cg.width * cg.height * 4)
        }
        let list = waiting.removeValue(forKey: job.key) ?? []
        for (token, done) in list {
            tokenKey.removeValue(forKey: token)
            #if DEBUG
            if let t0 = debugStart.removeValue(forKey: token) { debugLatency.append(CACurrentMediaTime() - t0) }
            #endif
            done(img)
        }
        pump()
    }

    private static func decode(_ job: Job) -> NSImage? {
        let url = URL(fileURLWithPath: job.path)
        let cg: CGImage?
        if job.isVideo {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: job.maxPixel, height: job.maxPixel)
            cg = try? gen.copyCGImage(at: .zero, actualTime: nil)
        } else if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: job.maxPixel,
            ] as CFDictionary)
        } else { cg = nil }
        return cg.map { c in
            let ready = render(c, in: targetSpace) ?? c
            return NSImage(cgImage: ready, size: NSSize(width: ready.width, height: ready.height))
        }
    }

    /// Redraws a picture into a bitmap in `space` with the layout Core Animation uses directly.
    private static func render(_ img: CGImage, in space: CGColorSpace) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return ctx.makeImage()
    }
    #if DEBUG
    var debugRequests = 0
    var debugLatency: [Double] = []
    var debugFinishTime = 0.0
    private var debugStart: [Token: Double] = [:]
    #endif
}

extension NSColor {
    /// A tag's colour by where it comes from: blue yours, purple an AI's, green an AI's you approved.
    static func tagColor(_ t: TagView) -> NSColor { t.isUser && t.isAI ? .systemGreen : (t.isAI ? .systemPurple : .systemBlue) }
}

extension NSImage {
    /// A tag's dot (Finder's tag look), for menus.
    static func tagDot(_ color: NSColor, side: CGFloat = 8) -> NSImage {
        NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r).fill()
            return true
        }
    }
}


// MARK: - Progress UI

/// A slim progress bar: a quiet track and a solid fill in the accent colour that follows the value
/// smoothly. With no value (a task whose size is not known) a short piece of fill passes along
/// the track, slowly. Nothing else: no gradient, no shine.
final class MacSlimBar: NSView {
    private let fill = CALayer()
    private var value: Double?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 2
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        fill.cornerRadius = 2
        fill.cornerCurve = .continuous
        fill.anchorPoint = .zero
        layer?.addSublayer(fill)
        heightAnchor.constraint(equalToConstant: 4).isActive = true
        setAccessibilityElement(false)
        refreshColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() { refreshColors() }
    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.1).cgColor
            fill.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }

    override func layout() {
        super.layout()
        place(animated: false)
    }

    func set(_ v: Double?) {
        let wasUnknown = value == nil
        value = v.map { min(max($0, 0), 1) }
        place(animated: true, restart: wasUnknown != (value == nil))
    }

    private func place(animated: Bool, restart: Bool = false) {
        guard bounds.width > 0 else { return }
        fill.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(!animated || restart)
        CATransaction.setAnimationDuration(0.35)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        if let v = value {
            fill.frame = CGRect(x: 0, y: 0, width: max(bounds.height, bounds.width * CGFloat(v)), height: bounds.height)
            CATransaction.commit()
        } else {
            // unknown size: a piece of a third of the track passes along it
            let w = bounds.width * 0.32
            fill.frame = CGRect(x: -w, y: 0, width: w, height: bounds.height)
            CATransaction.commit()
            let a = CABasicAnimation(keyPath: "position.x")
            a.fromValue = -w
            a.toValue = bounds.width
            a.duration = 1.5
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            a.repeatCount = .infinity
            fill.add(a, forKey: "pass")
        }
    }
}

/// One running task: the current item's thumbnail flips in, plus title, detail and progress.
final class MacActivityCard: NSView {
    private let thumb = NSImageView()
    private let symbol = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let bar = MacSlimBar()
    private var previewPath: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        thumb.wantsLayer = true
        thumb.layer?.cornerRadius = 8
        thumb.layer?.masksToBounds = true
        thumb.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
        thumb.imageScaling = .scaleProportionallyUpOrDown
        symbol.symbolConfiguration = .init(pointSize: 16, weight: .semibold)
        symbol.contentTintColor = .controlAccentColor
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        let text = NSStackView(views: [titleLabel, detailLabel, bar])
        text.orientation = .vertical; text.alignment = .leading; text.spacing = 4
        [thumb, symbol, text].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        NSLayoutConstraint.activate([
            thumb.leadingAnchor.constraint(equalTo: leadingAnchor), thumb.centerYAnchor.constraint(equalTo: centerYAnchor),
            thumb.widthAnchor.constraint(equalToConstant: 40), thumb.heightAnchor.constraint(equalToConstant: 40),
            symbol.centerXAnchor.constraint(equalTo: thumb.centerXAnchor), symbol.centerYAnchor.constraint(equalTo: thumb.centerYAnchor),
            text.leadingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: 12), text.trailingAnchor.constraint(equalTo: trailingAnchor),
            text.topAnchor.constraint(equalTo: topAnchor, constant: 2), text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            bar.widthAnchor.constraint(equalTo: text.widthAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ a: Activity) {
        titleLabel.stringValue = a.title
        detailLabel.stringValue = a.detail
        bar.set(a.progress)
        let sym: String = switch a.kind { case .download: "arrow.down.circle.fill"; case .model: "shippingbox.fill"; case .tagging: "sparkles"; case .sync: "arrow.triangle.2.circlepath"; case .verify: "checkmark.shield.fill"; case .importing: "square.and.arrow.down.on.square.fill" }
        // the mascot mode: shopping for a download, the camera for AI tagging
        let mascot: String? = !Mascot.isOn ? nil : a.kind == .download ? "bag" : a.kind == .tagging ? "camera" : nil
        symbol.image = mascot.map { Mascot.icon($0, side: 36) } ?? NSImage(systemSymbolName: sym, accessibilityDescription: nil)
        // the crab lies on the card as it is, with no tile around it
        thumb.layer?.backgroundColor = mascot != nil ? NSColor.clear.cgColor : NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
        guard a.previewPath != previewPath else { return }
        previewPath = a.previewPath
        guard let path = a.previewPath else { thumb.image = nil; symbol.isHidden = false; return }
        MacMediaLoader.shared.load(path: path, isVideo: a.previewIsVideo, maxPixel: 120) { [weak self] img in
            guard let self, self.previewPath == path else { return }
            self.flip(to: img)
        }
    }

    /// Card-deal flip around the vertical axis: rotate out, swap the image, rotate in.
    private func flip(to img: NSImage?) {
        guard let layer = thumb.layer else { thumb.image = img; return }
        var p = CATransform3DIdentity
        p.m34 = -1 / 300
        let half = CABasicAnimation(keyPath: "transform")
        half.fromValue = CATransform3DRotate(p, 0, 0, 1, 0)
        half.toValue = CATransform3DRotate(p, .pi / 2, 0, 1, 0)
        half.duration = 0.18
        half.timingFunction = CAMediaTimingFunction(name: .easeIn)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            self?.thumb.image = img
            self?.symbol.isHidden = img != nil
            let back = CABasicAnimation(keyPath: "transform")
            back.fromValue = CATransform3DRotate(p, -.pi / 2, 0, 1, 0)
            back.toValue = CATransform3DRotate(p, 0, 0, 1, 0)
            back.duration = 0.22
            back.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(back, forKey: "flipIn")
        }
        layer.add(half, forKey: "flipOut")
        CATransaction.commit()
    }
}

/// Floating glass panel listing running tasks; slides in/out.
final class MacActivityPanel: NSVisualEffectView {
    private let stack = NSStackView()
    private var cards: [Activity.Kind: MacActivityCard] = [:]
    /// Out of the way while something covers the page (the media viewer); shown again after.
    var suppressed = false { didSet { if suppressed != oldValue { render(ActivityCenter.shared.activities) } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.masksToBounds = true
        stack.orientation = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 12), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            widthAnchor.constraint(equalToConstant: 340),
        ])
        alphaValue = 0
        isHidden = true
        NotificationCenter.default.addObserver(forName: ActivityCenter.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.render(ActivityCenter.shared.activities) }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func render(_ list: [Activity]) {
        let kinds = Set(list.map(\.kind))
        for (k, v) in cards where !kinds.contains(k) { cards[k] = nil; v.removeFromSuperview() }
        for a in list {
            let c = cards[a.kind] ?? { let c = MacActivityCard(); stack.addArrangedSubview(c); c.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true; cards[a.kind] = c; return c }()
            c.update(a)
        }
        let show = !list.isEmpty && !suppressed
        guard show == isHidden else { return }
        if show { isHidden = false }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3; ctx.timingFunction = .springy
            animator().alphaValue = show ? 1 : 0
        }) { [weak self] in if !show { self?.isHidden = true } }
    }
}

// MARK: - Grouped settings form

/// Settings content laid out like System Settings: each section is a header, a rounded group of
/// rows separated by hairlines, and an optional footer. In a row the label sits on the leading
/// side and its controls on the trailing side; action buttons line up on the trailing edge. The
/// column keeps a readable width in a wide window. Panes rebuild only when their structure
/// changes; live values are pushed into the views they keep references to.
final class MacForm: NSView {
    static let maxWidth: CGFloat = 680
    private let stack = NSStackView()
    /// Rows of the current section's group.
    private var current: NSStackView?
    /// The trailing button row last added, so consecutive `button` calls share one row.
    private var actionRow: NSStackView?

    init() {
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // below the sidebar's holding priority (260): a column capped at maxWidth must never
        // make the split view narrow the content pane (the sidebar jumped to its widest)
        let fill = stack.widthAnchor.constraint(equalTo: widthAnchor, constant: -48)
        fill.priority = .init(255)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 20), stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxWidth), stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            fill, stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -24),
        ])
        // Content determines a long document's height. A short document may grow
        // to the viewport without stretching the groups or leaving an ambiguous height.
        let contentHeight = stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -24)
        contentHeight.priority = NSLayoutConstraint.Priority(1)
        contentHeight.isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func clear() { stack.arrangedSubviews.forEach { $0.removeFromSuperview() }; current = nil; actionRow = nil }

}

final class ClosureButton: NSButton {
    private var handler: (() -> Void)?
    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        toolTip = title
        bezelStyle = .push
        controlSize = .regular
        borderShape = .capsule
        handler = action
        target = self
        self.action = #selector(fire)
    }
    @objc private func fire() { handler?() }
}

/// Runs work off the main thread and reports through an alert on failure.
func macRun<T>(_ window: NSWindow?, _ work: @escaping () throws -> T, done: @escaping (T) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
        let r = Result { try work() }
        DispatchQueue.main.async {
            switch r {
            case .success(let v): done(v)
            case .failure(let e): AppLog.error("ui", L("mac.actionFailed", e.localizedDescription)); macAlert(window, L("activity.failed"), e.localizedDescription)
            }
        }
    }
}

/// Runs long work off the main thread under a sheet with a live progress line and (optionally)
/// a Cancel button.
func macRunProgress<T>(_ window: NSWindow?, title: String, progress: @escaping () -> String?, cancel: (() -> Void)? = nil,
                       _ work: @escaping () throws -> T, done: @escaping (T) -> Void) {
    let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 150), styleMask: [.titled], backing: .buffered, defer: false)
    let spin = NSProgressIndicator(); spin.style = .spinning; spin.controlSize = .regular; spin.startAnimation(nil)
    let head = NSTextField(labelWithString: title); head.font = .boldSystemFont(ofSize: 13)
    let line = NSTextField(labelWithString: L("mac.preparing")); line.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular); line.textColor = .secondaryLabelColor
    var views: [NSView] = [spin, head, line]
    if let cancel {
        let b = ClosureButton(title: L("common.cancel")) { cancel() }
        b.setAccessibilityIdentifier("progressCancel")
        views.append(b)
    }
    let st = NSStackView(views: views); st.orientation = .vertical; st.spacing = 10
    st.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
    sheet.contentView = st
    window?.beginSheet(sheet)
    let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in MainActor.assumeIsolated { if let p = progress() { line.stringValue = p } } }
    DispatchQueue.global(qos: .userInitiated).async {
        let r = Result { try work() }
        DispatchQueue.main.async {
            timer.invalidate()
            window?.endSheet(sheet)
            switch r {
            case .success(let v): done(v)
            case .failure(let e): AppLog.error("ui", L("mac.actionFailed", e.localizedDescription)); macAlert(window, L("activity.failed"), e.localizedDescription)
            }
        }
    }
}

func macAlert(_ window: NSWindow?, _ title: String, _ message: String? = nil) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message ?? ""
    if let window { a.beginSheetModal(for: window) } else { a.runModal() }
}

func macPrompt(_ window: NSWindow?, title: String, message: String = "", placeholder: String = "", initial: String = "", done: @escaping (String) -> Void) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    tf.placeholderString = placeholder
    tf.stringValue = initial
    a.accessoryView = tf
    a.addButton(withTitle: L("common.ok"))
    a.addButton(withTitle: L("common.cancel"))
    a.window.initialFirstResponder = tf
    let handle: (NSApplication.ModalResponse) -> Void = { if $0 == .alertFirstButtonReturn { done(tf.stringValue) } }
    if let window { a.beginSheetModal(for: window, completionHandler: handle) } else { handle(a.runModal()) }
}

/// Asks a question with several choices; `done` receives the chosen index (or nil when cancelled).
func macChoose(_ window: NSWindow?, title: String, message: String = "", options: [String], done: @escaping (Int) -> Void) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    for o in options { a.addButton(withTitle: o) }
    a.addButton(withTitle: L("common.cancel"))
    let handle: (NSApplication.ModalResponse) -> Void = { r in
        let i = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if i >= 0 && i < options.count { done(i) }
    }
    if let window { a.beginSheetModal(for: window, completionHandler: handle) } else { handle(a.runModal()) }
}

/// Asks for a new backup's password, typed twice. `done(nil)`: a backup without one; not called
/// when cancelled.
func macNewBackupPassword(_ window: NSWindow?, problem: String? = nil, done: @escaping (String?) -> Void) {
    let a = NSAlert()
    a.messageText = L("backup.password.title")
    a.informativeText = problem ?? L("backup.password.message")
    let fields = [L("backup.password.field"), L("backup.password.repeat")].enumerated().map { i, hint in
        let f = NSSecureTextField(frame: NSRect(x: 0, y: CGFloat(1 - i) * 32, width: 260, height: 24))
        f.placeholderString = hint
        return f
    }
    let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
    fields.forEach(box.addSubview)
    fields[0].nextKeyView = fields[1]
    a.accessoryView = box
    a.addButton(withTitle: L("backup.password.encrypt"))
    a.addButton(withTitle: L("backup.password.none"))
    a.addButton(withTitle: L("common.cancel"))
    a.window.initialFirstResponder = fields[0]
    let handle: (NSApplication.ModalResponse) -> Void = { r in
        // (after this sheet is gone: the next question or panel is one of its own)
        DispatchQueue.main.async {
            switch r {
            case .alertFirstButtonReturn:
                let typed = fields.map(\.stringValue)
                if typed[0].isEmpty { macNewBackupPassword(window, problem: L("backup.password.empty"), done: done) }
                else if typed[0] != typed[1] { macNewBackupPassword(window, problem: L("backup.password.mismatch"), done: done) }
                else { done(typed[0]) }
            case .alertSecondButtonReturn: done(nil)
            default: break
            }
        }
    }
    if let window { a.beginSheetModal(for: window, completionHandler: handle) } else { handle(a.runModal()) }
}

/// Hands on the password that opens this backup ("" when it has none), asking until it is right.
func macUnlockBackup(_ window: NSWindow?, _ url: URL, password: String = "", done: @escaping (String) -> Void) {
    macRun(window, { try Core.packLock(url, password: password) }) { lock in
        if lock.opens { return done(password) }
        let a = NSAlert()
        a.messageText = L("backup.unlock.title")
        a.informativeText = password.isEmpty ? L("backup.unlock.message") : L("backup.unlock.wrong")
        let f = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        f.placeholderString = L("backup.password.field")
        a.accessoryView = f
        a.addButton(withTitle: L("common.ok"))
        a.addButton(withTitle: L("common.cancel"))
        a.window.initialFirstResponder = f
        let handle: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .alertFirstButtonReturn else { return }
            DispatchQueue.main.async { macUnlockBackup(window, url, password: f.stringValue, done: done) }
        }
        if let window { a.beginSheetModal(for: window, completionHandler: handle) } else { handle(a.runModal()) }
    }
}

/// Asks where an import or download goes: no folder, a new folder (suggested name) or an
/// existing one. `done(nil)` = no folder; not called when cancelled.
func macChooseFolder(_ window: NSWindow?, title: String, suggested: String?, message: String = L("folderPicker.message.mac"), done: @escaping (String?) -> Void) {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    let pop = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 26), pullsDown: false)
    var values: [String?] = [nil]
    pop.addItem(withTitle: L("mac.noFolder"))
    if let s = suggested, !s.isEmpty { pop.addItem(withTitle: L("folderPicker.new", s)); values.append(s) }
    for f in Core.folders() where f.name != suggested { pop.addItem(withTitle: L("format.quotedCount", f.name, f.count)); values.append(f.name) }
    if values.count > 1, suggested != nil { pop.selectItem(at: 1) }
    a.accessoryView = pop
    a.addButton(withTitle: L("common.import"))
    a.addButton(withTitle: L("common.cancel"))
    let handle: (NSApplication.ModalResponse) -> Void = { r in if r == .alertFirstButtonReturn { done(values[max(0, pop.indexOfSelectedItem)]) } }
    if let window { a.beginSheetModal(for: window, completionHandler: handle) } else { handle(a.runModal()) }
}



extension CAMediaTimingFunction {
    /// Fast start, long soft landing (like a damped spring): every animation of the Mac app uses
    /// it instead of a straight line.
    static let springy = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
}

/// Opaque form groups keep their colors when appearance changes while settings is open.
final class MacSettingsCard: NSView {
    var translucent = false { didSet { needsDisplay = true } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = (translucent ? NSColor.labelColor.withAlphaComponent(0.05) : NSColor.controlBackgroundColor).cgColor
        layer?.borderColor = (translucent ? NSColor.clear : NSColor.separatorColor).cgColor
    }
}

/// Before an export of `ids`: originals on the account's other devices (optimize storage) are
/// fetched first, when the person agrees; cancel, or one that cannot be fetched, and nothing is
/// exported. `export` runs once every original is here, and calls `release` when it is over (the
/// originals are kept from being removed until then).
func macFetchBeforeExport(_ window: NSWindow?, _ ids: [String], export: @escaping (_ release: @escaping () -> Void) -> Void) {
    let away = Core.originalsAway(ids)
    guard !away.isEmpty else { return export({}) }
    macChoose(window, title: L("export.fetch.title"), message: L("export.fetch.message", away.count), options: [L("export.fetch.continue")]) { _ in
        ids.forEach { Core.mediaHold($0, held: true) }
        let release = { ids.forEach { Core.mediaHold($0, held: false) } }
        let stop = StopFlag()
        let shown = LockedBox("")
        macRunProgress(window, title: L("offload.fetching"), progress: { shown.value.isEmpty ? nil : shown.value }, cancel: { stop.set() }, {
            OffloadSupport.fetchAll(away, progress: { done, total in shown.value = L("export.fetch.progress", done, total) }, cancelled: { stop.isSet })
        }) { failed in
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            guard let failed else { return release() }
            if failed > 0 { release(); return macAlert(window, L("export.failed"), L("export.fetch.failed", failed)) }
            export(release)
        }
    }
}

/// A value written on one thread and read on another.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ v: T) { stored = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
