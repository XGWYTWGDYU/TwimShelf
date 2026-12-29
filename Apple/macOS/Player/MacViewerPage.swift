import AppKit
import AVFoundation
import AVKit
import SwiftUI

/// Status reported by `MacViewerPage` to `MacMediaViewer`'s global top banner.
struct MacOffloadBannerState {
    var text: String?
    var progress: Double?
    var retry: (() -> Void)?
}

/// One page of the viewer: a zoomable photo, or a video (its poster until it is the current page,
/// then the player).
final class MacViewerPage: NSView {
    let item: FeedItem
    let scroll = PagingScrollView()
    let image = NSImageView()
    /// What the scroll view moves: as large as the page, with the photo where nothing covers it.
    private let canvas = NSView()
    private let clip = PictureClipView()
    /// What lies over the page at its edges.
    var clear = NSEdgeInsets() { didSet { if !NSEdgeInsetsEqual(clear, oldValue) { needsLayout = true } } }
    /// Where a video's way back is.
    var backTop: CGFloat = 12 { didSet { player?.backTop = backTop } }
    private var clearRect: NSRect { NSRect(x: clear.left, y: clear.bottom, width: max(0, bounds.width - clear.left - clear.right), height: max(0, bounds.height - clear.top - clear.bottom)) }
    /// The photo in its view.
    private var shownRect: NSRect {
        let size = image.image?.size ?? NSSize(width: max(1, item.width), height: max(1, item.height))
        guard size.width > 0, size.height > 0, image.bounds.width > 0, image.bounds.height > 0 else { return image.bounds }
        return AVMakeRect(aspectRatio: size, insideRect: image.bounds)
    }
    /// Where it is on the page, however near.
    var pictureFrame: NSRect { convert(shownRect, from: image) }
    /// The photo, or the still a video is shown over.
    var shownImage: NSImage? { image.image }
    private(set) var player: MacPlayerView?
    var onMediaGeometryChanged: (() -> Void)?
    var onSwipe: ((NSEvent) -> Bool)? { didSet { scroll.onSwipe = onSwipe } }
    var onOffloadStatus: ((MacOffloadBannerState?) -> Void)?
    private var imageToken: MacMediaLoader.Token?
    private var ensureTask: Task<Void, Never>?

    private func ensurePhotoIfOffloaded() {
        guard item.kind == .photo else { return }
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            onOffloadStatus?(nil)
            // back already (fetched for something else): its card does not know yet
            if item.isOffloaded { NotificationCenter.default.post(name: .libraryChanged, object: nil) }
            return
        }
        ensureTask?.cancel()
        onOffloadStatus?(MacOffloadBannerState(text: L("offload.fetching"), progress: 0.05, retry: nil))
        let mediaId = item.mediaId
        ensureTask = Task { [weak self] in
            let outcome = await OffloadSupport.ensureOriginal(mediaId) { [weak self] st in
                if let p = st.progress {
                    self?.onOffloadStatus?(MacOffloadBannerState(
                        text: L("offload.fetchingProgress", "\(Int((p * 100).rounded()))%"),
                        progress: max(0.05, p),
                        retry: nil
                    ))
                }
            }
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                case .done(let url):
                    self.onOffloadStatus?(nil)
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                    self.loadedPixels = 0
                    MacMediaLoader.shared.cancel(self.imageToken)
                    self.imageToken = MacMediaLoader.shared.load(path: url.path, isVideo: false, maxPixel: 2048) { [weak self] img in
                        guard let self, let img else { return }
                        self.image.image = img
                        self.onMediaGeometryChanged?()
                    }
                case .unavailable:
                    self.onOffloadStatus?(MacOffloadBannerState(text: L("offload.unavailable"), progress: nil, retry: { [weak self] in self?.ensurePhotoIfOffloaded() }))
                case .failed:
                    self.onOffloadStatus?(MacOffloadBannerState(text: L("offload.failed"), progress: nil, retry: { [weak self] in self?.ensurePhotoIfOffloaded() }))
                case .cancelled:
                    self.onOffloadStatus?(nil)
                }
            }
        }
    }
    private var loadedPixels: CGFloat = 0

    init(item: FeedItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        scroll.allowsMagnification = item.kind == .photo
        scroll.minMagnification = 1
        scroll.maxMagnification = 6
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        clip.drawsBackground = false
        scroll.contentView = clip
        image.imageScaling = .scaleProportionallyUpOrDown
        canvas.addSubview(image)
        scroll.documentView = canvas
        clip.picture = { [weak self] in self.map { $0.canvas.convert($0.shownRect, from: $0.image) } ?? .zero }
        addSubview(scroll)
        NotificationCenter.default.addObserver(self, selector: #selector(zoomed), name: NSScrollView.didEndLiveMagnifyNotification, object: scroll)
        load(pixels: 2048)
    }
    required init?(coder: NSCoder) { fatalError() }

    var magnification: CGFloat { scroll.magnification }
    var currentImage: NSImage? { image.image }
    func showTransitionPoster(_ poster: NSImage) {
        if image.image == nil { image.image = poster }
    }

    func mediaFrame(in view: NSView, size: CGSize) -> CGRect {
        if let player { return player.convert(player.mediaFrame(size: size), to: view) }
        let frame = AVMakeRect(aspectRatio: image.image?.size ?? size, insideRect: image.bounds)
        return image.convert(frame, to: view).intersection(scroll.convert(scroll.bounds, to: view))
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        clip.clear = clear
        canvas.frame = NSRect(origin: .zero, size: bounds.size)
        image.frame = clearRect
        player?.frame = clearRect
        clip.scroll(to: clip.constrainBoundsRect(clip.bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    /// It became the page on screen: a video starts playing.
    func activate(videoStart: CMTime, isFavorited: Bool = false, onClose: @escaping () -> Void,
                  onToggleFavorite: (() -> Void)? = nil, onControlsVisible: ((Bool) -> Void)? = nil,
                  player lent: AVPlayer? = nil) {
        if item.kind == .photo {
            ensurePhotoIfOffloaded()
            return
        }
        guard player == nil else { return }
        let startPlayer: (URL?) -> Void = { [weak self] url in
            guard let self else { return }
            if let url, let pending = self.player, pending.isPending {
                // the original arrived: it plays in the same player
                self.onOffloadStatus?(nil)
                pending.attachOriginal(url)
                return
            }
            guard self.player == nil else { return }
            if url != nil { self.onOffloadStatus?(nil) }
            // without the original: the same player over the preview, until it is here
            let p = url.map { MacPlayerView(url: $0, startAt: videoStart, player: lent) } ?? MacPlayerView(pendingPreview: self.image.image)
            p.embedded = true
            p.isFavorited = isFavorited
            p.onMediaGeometryChanged = { [weak self] in self?.onMediaGeometryChanged?() }
            p.onClose = onClose
            p.onToggleFavorite = onToggleFavorite
            p.onControlsVisible = onControlsVisible
            p.frame = self.clearRect
            p.backTop = self.backTop
            self.addSubview(p)
            self.player = p
            // the window shows the video's controls now instead of the photo's buttons
            onControlsVisible?(true)
        }
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            if item.isOffloaded { NotificationCenter.default.post(name: .libraryChanged, object: nil) }
            startPlayer(vp.url)
            return
        }
        startPlayer(nil)
        func beginFetch() {
            ensureTask?.cancel()
            onOffloadStatus?(MacOffloadBannerState(text: L("offload.fetching"), progress: 0.05, retry: nil))
            let mediaId = item.mediaId
            ensureTask = Task { [weak self] in
                let outcome = await OffloadSupport.ensureOriginal(mediaId) { [weak self] st in
                    if let p = st.progress {
                        self?.onOffloadStatus?(MacOffloadBannerState(
                            text: L("offload.fetchingProgress", "\(Int((p * 100).rounded()))%"),
                            progress: max(0.05, p),
                            retry: nil
                        ))
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    switch outcome {
                    case .done(let url):
                        NotificationCenter.default.post(name: .libraryChanged, object: nil)
                        startPlayer(url)
                    case .unavailable:
                        self.onOffloadStatus?(MacOffloadBannerState(text: L("offload.unavailable"), progress: nil, retry: { beginFetch() }))
                    case .failed:
                        self.onOffloadStatus?(MacOffloadBannerState(text: L("offload.failed"), progress: nil, retry: { beginFetch() }))
                    case .cancelled:
                        self.onOffloadStatus?(nil)
                    }
                }
            }
        }
        beginFetch()
    }

    /// The viewer closes on the feed card's player: let go of it, playing.
    func handBack() {
        guard let p = player, p.isLent else { return }
        _ = p.handBack()
    }

    /// Another page is current now: a video stops (its poster shows again), a zoom resets.
    func deactivate() {
        ensureTask?.cancel(); ensureTask = nil
        onOffloadStatus?(nil)
        player?.teardown()
        player?.removeFromSuperview()
        player = nil
        if scroll.magnification > 1.001 { scroll.magnification = 1 }
    }

    func teardown() {
        deactivate()
        MacMediaLoader.shared.cancel(imageToken); imageToken = nil
        image.image = nil
        loadedPixels = 0
    }

    func toggleZoom(at windowPoint: NSPoint) {
        guard item.kind == .photo else { return }
        let p = scroll.contentView.convert(windowPoint, from: nil)
        if scroll.magnification > 1.01 { scroll.animator().magnification = 1 } else { scroll.animator().setMagnification(2.5, centeredAt: p) }
    }

    private func load(pixels: CGFloat) {
        guard pixels > loadedPixels else { return }
        loadedPixels = pixels
        MacMediaLoader.shared.cancel(imageToken)
        let id = item.mediaId
        imageToken = MacMediaLoader.shared.load(item, maxPixel: pixels) { [weak self] img in
            guard let self, self.item.mediaId == id else { return }
            if let img { self.image.image = img } else { self.loadedPixels = 0 }
            self.onMediaGeometryChanged?()
        }
    }
    @objc private func zoomed() { if scroll.magnification > 1.2, item.kind == .photo { load(pixels: 4096) } }
}

/// Where a zoomed photo may be: it fills the page, under all that lies over it, and each of its
/// edges can be brought out from there, but no further. As long as it is smaller than what is free,
/// it stays in the middle of that.
private final class PictureClipView: NSClipView {
    /// The photo, in the document.
    var picture: (() -> NSRect)?
    var clear = NSEdgeInsets()

    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        guard let p = picture?(), p.width > 0, p.height > 0, proposed.width > 0, frame.width > 0 else { return super.constrainBoundsRect(proposed) }
        let near = frame.width / proposed.width
        func place(_ at: CGFloat, _ length: CGFloat, _ before: CGFloat, _ after: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            let free = length - before - after
            if to - from <= free { return (from + to) / 2 - before - free / 2 }
            return min(max(at, from - before), to + after - length)
        }
        var r = proposed
        r.origin.x = place(r.minX, r.width, clear.left / near, clear.right / near, p.minX, p.maxX)
        r.origin.y = place(r.minY, r.height, clear.bottom / near, clear.top / near, p.minY, p.maxY)
        return r
    }
}

/// The viewer's zoomable image: sideways two-finger swipes go to the viewer (to page) unless it
/// is zoomed in; everything else scrolls and zooms as usual.
final class PagingScrollView: NSScrollView {
    var onSwipe: ((NSEvent) -> Bool)?
    override func scrollWheel(with e: NSEvent) {
        if onSwipe?(e) == true { return }
        super.scrollWheel(with: e)
    }
}
