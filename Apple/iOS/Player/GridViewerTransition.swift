import UIKit
import AVFoundation

/// Pure geometry + thumbnail snapshot of a grid tile (matching Apple Photos' `PXRegionOfInterest`).
struct GridTileTransitionInfo {
    let mediaId: String
    let frame: CGRect
    let cornerRadius: CGFloat
    let image: UIImage?
    /// Which corners are round there (a feed card rounds only the corners of the card itself:
    /// media at its top has square bottom corners), so the morph lands with the same shape.
    var corners: CACornerMask = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
}

/// A view drawn by an `AVPlayerLayer`: it follows its view's animated frame.
final class TransitionVideoView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

/// Apple Photos-style custom modal transition for the Metal photo grid (`UIViewControllerAnimatedTransitioning`
/// over `.overFullScreen`, instead of UIKit's `.zoom`). The Metal grid stays live underneath and only hides
/// the active tile (`setHiddenMediaId`) while the morph view animates between the tile rect and full screen.
final class GridViewerTransition: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    let sourceProvider: (FeedItem, UICoordinateSpace, Bool) -> GridTileTransitionInfo?
    let setHiddenMediaId: (String?) -> Void
    private var isPresenting = true

    /// One-shot handoff state populated when committing an interactive drag-down-to-dismiss.
    var interactiveDismissStartFrame: CGRect?
    var interactiveDismissBackdropAlpha: CGFloat?
    var interactiveDismissVelocity: CGPoint?

    init(source: @escaping (FeedItem, UICoordinateSpace, Bool) -> GridTileTransitionInfo?,
         setHiddenMediaId: @escaping (String?) -> Void) {
        self.sourceProvider = source
        self.setHiddenMediaId = setHiddenMediaId
    }

    func animationController(forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        isPresenting = true
        return self
    }

    func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? {
        isPresenting = false
        return self
    }

    func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
        #if DEBUG
        // TL_CLOSE_SLOW: closing, this many times slower (to look at it picture by picture)
        if !isPresenting, let slow = ProcessInfo.processInfo.environment["TL_CLOSE_SLOW"].flatMap(Double.init) { return 0.28 * slow }
        #endif
        return isPresenting ? 0.34 : 0.28
    }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        if isPresenting {
            animatePresent(using: context)
        } else {
            animateDismiss(using: context)
        }
    }

    private static func aspectFillFrame(of content: CGSize, inside bounds: CGSize) -> CGRect {
        guard content.width > 0, content.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGRect(origin: .zero, size: bounds)
        }
        let scale = max(bounds.width / content.width, bounds.height / content.height)
        let w = content.width * scale
        let h = content.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    private func animatePresent(using context: any UIViewControllerContextTransitioning) {
        let container = context.containerView
        guard let viewer = context.viewController(forKey: .to) as? PhotoViewController else {
            context.completeTransition(false)
            return
        }
        let finalFrame = context.finalFrame(for: viewer)
        viewer.view.frame = finalFrame
        container.addSubview(viewer.view)
        viewer.view.layoutIfNeeded()

        let source = sourceProvider(viewer.currentItem, container, false)
        if let img = source?.image {
            viewer.showInitialTransitionPoster(img)
        }
        let destFrame = viewer.mediaFrameIn(container)

        guard let source, let destFrame, !destFrame.isEmpty, !UIAccessibility.isReduceMotionEnabled else {
            viewer.view.alpha = 0
            UIView.animate(withDuration: 0.2, animations: {
                viewer.view.alpha = 1
                viewer.revealChrome()
            }, completion: { _ in
                context.completeTransition(!context.transitionWasCancelled)
            })
            return
        }

        setHiddenMediaId(source.mediaId)

        // The viewer is there from the start with its black backdrop faded out and its media
        // hidden: the morph grows at the media's level while the backdrop, the controls and the
        // caption fade in with it (as Photos does), so nothing pops in when it lands.
        viewer.transitionBackdrop.alpha = 0
        viewer.setTransitionMediaHidden(true)

        // Explicit clipping container + inner image view: starts at exact center-cropped square
        // matching the Metal grid tile and smoothly un-crops into the full aspect-ratio destFrame
        // with zero blur-to-sharp or square-to-aspect pop.
        let morphContainer = UIView()
        morphContainer.backgroundColor = .secondarySystemBackground
        morphContainer.clipsToBounds = true
        morphContainer.isUserInteractionEnabled = false
        morphContainer.layer.cornerCurve = .continuous
        morphContainer.layer.cornerRadius = source.cornerRadius
        morphContainer.layer.maskedCorners = source.corners
        viewer.insertTransitionMorph(morphContainer)
        let host = morphContainer.superview ?? container
        morphContainer.frame = container.convert(source.frame, to: host)
        let destInHost = container.convert(destFrame, to: host)

        let morphImage = viewer.currentMediaImage ?? source.image
        let inner = UIImageView(image: morphImage)
        inner.contentMode = .scaleToFill
        let contentSize = morphImage?.size ?? destFrame.size
        inner.frame = Self.aspectFillFrame(of: contentSize, inside: source.frame.size)
        morphContainer.addSubview(inner)
        // a video playing in its card goes on playing as it grows (the same player); the still
        // stays under it only until its first frame is drawn
        if let live = viewer.currentTransitionVideoView() {
            live.frame = inner.bounds
            live.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            inner.addSubview(live)
        }

        let animator = UIViewPropertyAnimator(duration: transitionDuration(using: context), dampingRatio: 0.88) {
            morphContainer.frame = destInHost
            morphContainer.layer.cornerRadius = 0
            inner.frame = CGRect(origin: .zero, size: destInHost.size)
            viewer.transitionBackdrop.alpha = 1
            viewer.revealChrome()
        }
        animator.addCompletion { [weak self] _ in
            viewer.setTransitionMediaHidden(false)
            viewer.transitionBackdrop.alpha = 1
            morphContainer.removeFromSuperview()
            // Viewer now fully covers the grid; restore the hidden tile immediately so PiP or
            // non-animated dismiss never leaves a hole in the Metal grid.
            self?.setHiddenMediaId(nil)
            context.completeTransition(!context.transitionWasCancelled)
        }
        animator.startAnimation()
    }

    private func animateDismiss(using context: any UIViewControllerContextTransitioning) {
        let container = context.containerView
        guard let viewer = context.viewController(forKey: .from) as? PhotoViewController else {
            context.completeTransition(false)
            return
        }

        let handoffFrame = interactiveDismissStartFrame
        let startBackdropAlpha = interactiveDismissBackdropAlpha ?? 1.0
        let handoffVelocity = interactiveDismissVelocity
        interactiveDismissStartFrame = nil
        interactiveDismissBackdropAlpha = nil
        interactiveDismissVelocity = nil

        let target = sourceProvider(viewer.currentItem, container, true)
        let startFrame = handoffFrame.map { viewer.view.convert($0, to: container) }
            ?? viewer.mediaFrameIn(container)
            ?? viewer.view.bounds

        guard let target, !startFrame.isEmpty, !UIAccessibility.isReduceMotionEnabled else {
            setHiddenMediaId(nil)
            UIView.animate(withDuration: 0.22, animations: {
                viewer.view.alpha = 0
            }, completion: { _ in
                viewer.view.removeFromSuperview()
                context.completeTransition(true)
            })
            return
        }

        setHiddenMediaId(target.mediaId)

        let backdrop = UIView(frame: container.bounds)
        backdrop.backgroundColor = PlayerViewController.viewerBackdrop
        backdrop.alpha = startBackdropAlpha
        backdrop.isUserInteractionEnabled = false
        container.insertSubview(backdrop, belowSubview: viewer.view)

        // Photos morph with a crisp aspect-fill UIImageView; live videos use a snapshot of the
        // current video rect inside a clipping container so the active playback frame flies back
        // smoothly with zero distortion.
        let morphContainer = UIView(frame: startFrame)
        morphContainer.clipsToBounds = true
        morphContainer.layer.maskedCorners = target.corners
        morphContainer.backgroundColor = .secondarySystemBackground
        morphContainer.layer.cornerCurve = .continuous
        morphContainer.layer.cornerRadius = 0
        morphContainer.isUserInteractionEnabled = false

        var innerView: UIView?
        if let photoImage = viewer.currentMediaImage {
            let iv = UIImageView(image: photoImage)
            iv.contentMode = .scaleToFill
            iv.frame = morphContainer.bounds
            morphContainer.addSubview(iv)
            innerView = iv
        } else if let snap = viewer.currentVideoSnapshot(in: startFrame) {
            snap.frame = morphContainer.bounds
            morphContainer.addSubview(snap)
            innerView = snap
        } else if let thumb = target.image {
            let iv = UIImageView(image: thumb)
            iv.contentMode = .scaleToFill
            iv.frame = morphContainer.bounds
            morphContainer.addSubview(iv)
            innerView = iv
        }
        // Below the viewer, whose media is hidden and backdrop cleared: its controls and caption
        // fade out quickly over the morph instead of vanishing at once or shrinking with it.
        container.insertSubview(morphContainer, belowSubview: viewer.view)
        viewer.setTransitionMediaHidden(true)
        viewer.transitionBackdrop.alpha = 0
        UIView.animate(withDuration: 0.14, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            viewer.hideChrome()
        }

        let initialVelocity: CGVector
        if let v = handoffVelocity {
            let dx = target.frame.midX - startFrame.midX
            let dy = target.frame.midY - startFrame.midY
            let vx = abs(dx) > 1 ? min(max(v.x / dx, -6), 6) : 0
            let vy = abs(dy) > 1 ? min(max(v.y / dy, -6), 6) : 0
            initialVelocity = CGVector(dx: vx, dy: vy)
        } else {
            initialVelocity = .zero
        }

        let timing = UISpringTimingParameters(dampingRatio: 0.92, initialVelocity: initialVelocity)
        let animator = UIViewPropertyAnimator(duration: transitionDuration(using: context), timingParameters: timing)
        let targetInnerFrame = Self.aspectFillFrame(of: startFrame.size, inside: target.frame.size)
        animator.addAnimations {
            morphContainer.frame = target.frame
            morphContainer.layer.cornerRadius = target.cornerRadius
            innerView?.frame = targetInnerFrame
            backdrop.alpha = 0
        }
        animator.addCompletion { [weak self] _ in
            // Draw the tile back into the Metal grid synchronously before dropping the morph view
            // on the next tick, so no frame ever shows neither.
            self?.setHiddenMediaId(nil)
            viewer.view.removeFromSuperview()
            DispatchQueue.main.async {
                morphContainer.removeFromSuperview()
                backdrop.removeFromSuperview()
            }
            context.completeTransition(true)
        }
        animator.startAnimation()
    }
}
