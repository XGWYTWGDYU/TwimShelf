import UIKit
import AVFoundation

/// One zoomable photo of the viewer.
final class ZoomPage: UIViewController, UIScrollViewDelegate, ViewerPage {
    let item: FeedItem
    let index: Int
    var viewerIndex: Int { index }
    /// A single tap: the viewer shows or hides its controls and the post's text.
    var onTap: (() -> Void)?
    /// It became the page on screen.
    var onShown: (() -> Void)?
    var onOriginalArrived: (() -> Void)?
    var onOffloadStatus: ((OffloadBannerState?) -> Void)?

    private var ensureTask: Task<Void, Never>?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onShown?()
        loadPhoto(pixels: 2048)
        startEnsureIfOffloaded()
    }
    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    var currentImage: UIImage? { imageView.image }
    var isZoomed: Bool { scroll.zoomScale > 1.001 }
    /// Quickly back to the whole picture, wherever it was moved to.
    func zoomOut(then done: @escaping () -> Void) {
        scroll.isUserInteractionEnabled = false      // (ends a pinch or a throw still going on)
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut], animations: {
            self.scroll.setZoomScale(1, animated: false)
            self.scroll.contentOffset = .zero
        }, completion: { _ in
            self.scroll.isUserInteractionEnabled = true
            done()
        })
    }
    func showTransitionPoster(_ image: UIImage) {
        loadViewIfNeeded()
        if imageView.image == nil { imageView.image = image }
    }
    func setTransitionMediaHidden(_ hidden: Bool) {
        loadViewIfNeeded()
        imageView.isHidden = hidden
    }
    func insertTransitionMorph(_ morph: UIView) {
        loadViewIfNeeded()
        view.addSubview(morph)
    }
    func mediaFrame(in view: UIView, size: CGSize) -> CGRect {
        let frame = imageView.convert(AVMakeRect(aspectRatio: imageView.image?.size ?? size, insideRect: imageView.bounds), to: view)
        return frame.intersection(scroll.convert(scroll.bounds, to: view))
    }
    var onMediaGeometryChanged: (() -> Void)?
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onMediaGeometryChanged?()
    }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { onMediaGeometryChanged?() }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { onMediaGeometryChanged?() }

    init(item: FeedItem, index: Int) { self.item = item; self.index = index; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.delegate = self
        scroll.maximumZoomScale = item.kind == .video ? 1 : 5
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        imageView.contentMode = .scaleAspectFit
        imageView.frame = scroll.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(imageView)
        view.addSubview(scroll)

        // a copy already decoded (the card's, a neighbour's prefetch) shows at once: no black page
        // while the full picture is decoded
        imageView.image = MediaLoader.shared.anyCached(item, near: 2048)
        loadPhoto(pixels: 2048)
        let dbl = UITapGestureRecognizer(target: self, action: #selector(zoom(_:)))
        dbl.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: self, action: #selector(tapped))
        single.require(toFail: dbl)
        view.addGestureRecognizer(dbl)
        view.addGestureRecognizer(single)
    }

    private var imageToken: MediaLoader.Token?
    private var loadedPixels: CGFloat = 0
    private func loadPhoto(pixels: CGFloat) {
        guard pixels > loadedPixels else { return }
        loadedPixels = pixels
        MediaLoader.shared.cancel(imageToken)
        imageToken = MediaLoader.shared.load(item, maxPixel: pixels) { [weak self] img in
            guard let self else { return }
            if let img { self.imageView.image = img }
            else { self.loadedPixels = 0 }
            self.onMediaGeometryChanged?()
        }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        ensureTask?.cancel(); ensureTask = nil
        MediaLoader.shared.cancel(imageToken); imageToken = nil
        loadedPixels = 0
        imageView.image = nil
    }

    /// Back on screen (a swipe given up, or back to it): its picture again, the cached one first.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if imageView.image == nil {
            imageView.image = MediaLoader.shared.anyCached(item, near: 2048)
            loadPhoto(pixels: 2048)
        }
    }

    private func startEnsureIfOffloaded() {
        ensureTask?.cancel()
        ensureTask = nil
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            onOffloadStatus?(nil)
            if item.isOffloaded { onOriginalArrived?() }
            return
        }
        onOffloadStatus?(OffloadBannerState(text: nil, progress: 0.05, retry: nil))
        let mediaId = item.mediaId
        ensureTask = Task { [weak self] in
            let outcome = await OffloadSupport.ensureOriginal(mediaId) { [weak self] st in
                if let p = st.progress {
                    self?.onOffloadStatus?(OffloadBannerState(text: nil, progress: Float(max(0.05, p)), retry: nil))
                }
            }
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                case .done(let url):
                    self.onOffloadStatus?(nil)
                    self.onOriginalArrived?()
                    self.loadedPixels = 0
                    MediaLoader.shared.cancel(self.imageToken)
                    self.imageToken = MediaLoader.shared.load(path: url.path, isVideo: false, maxPixel: 2048) { [weak self] img in
                        guard let self, let img else { return }
                        self.imageView.image = img
                        self.onMediaGeometryChanged?()
                    }
                case .unavailable:
                    self.onOffloadStatus?(OffloadBannerState(text: L("offload.unavailable"), progress: nil, retry: { [weak self] in self?.startEnsureIfOffloaded() }))
                case .failed:
                    self.onOffloadStatus?(OffloadBannerState(text: L("offload.failed"), progress: nil, retry: { [weak self] in self?.startEnsureIfOffloaded() }))
                case .cancelled:
                    self.onOffloadStatus?(nil)
                }
            }
        }
    }
    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scale > 1.2, item.kind == .photo { loadPhoto(pixels: 4096) }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    @objc private func zoom(_ g: UITapGestureRecognizer) {
        guard item.kind == .photo else { return }
        if scroll.zoomScale > 1 { scroll.setZoomScale(1, animated: true); return }
        let p = g.location(in: imageView)
        scroll.zoom(to: CGRect(x: p.x - 80, y: p.y - 80, width: 160, height: 160), animated: true)
    }
    @objc private func tapped() { onTap?() }
}
