import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Full-width hairline progress bar sitting flush on the top edge of the Twitter-style black video bar.
/// While scrubbing, smoothly expands into a thick pill bar (like X) with rounded ends and no circular knob.
final class IOSTopEdgeScrubBar: UIControl {
    var progress: Float = 0 { didSet { updateFill() } }
    var onScrubBegan: (() -> Void)?
    var onScrubChanged: ((Float) -> Void)?
    var onScrubEnded: (() -> Void)?
    private var dragging = false { didSet { guard dragging != oldValue else { return }; animateTrack() } }
    private let trackView = UIView()
    private let fillView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        trackView.backgroundColor = UIColor.white.withAlphaComponent(0.28)
        trackView.isUserInteractionEnabled = false
        fillView.backgroundColor = .white
        fillView.isUserInteractionEnabled = false
        addSubview(trackView)
        trackView.addSubview(fillView)
        addGestureRecognizer(ScrubTouchGuard(target: nil, action: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A drag that starts on the bar scrubs: the pages' sideways swipe (and any other pan of the
    /// views around it) does not start from here, as a UISlider keeps its track to itself.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g is UIPanGestureRecognizer, g.view !== self { return false }
        return super.gestureRecognizerShouldBegin(g)
    }

    private func fraction(for touch: UITouch) -> Float {
        let x = touch.location(in: self).x
        return bounds.width > 0 ? Float(min(1, max(0, x / bounds.width))) : 0
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        dragging = true
        progress = fraction(for: touch)
        onScrubBegan?()
        onScrubChanged?(progress)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        progress = fraction(for: touch)
        onScrubChanged?(progress)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch { progress = fraction(for: touch); onScrubChanged?(progress) }
        dragging = false
        onScrubEnded?()
    }

    override func cancelTracking(with event: UIEvent?) {
        dragging = false
        onScrubEnded?()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Expand generously upward over the video edge, but stop at +6pt below the bar's midline
        // so the dock's buttonRow (starting at dockView.top + 6) is never obscured.
        let top = bounds.minY - 12
        let bottom = bounds.midY + 6
        return CGRect(x: bounds.minX, y: top, width: bounds.width, height: max(0, bottom - top)).contains(point)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyTrackLayout()
    }

    private func animateTrack() {
        UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.applyTrackLayout()
        }
    }

    private func applyTrackLayout() {
        let trackH: CGFloat = dragging ? 11.0 : 2.5
        let radius: CGFloat = dragging ? trackH / 2 : 0
        let y = (bounds.height - trackH) / 2
        let w = bounds.width
        trackView.frame = CGRect(x: 0, y: y, width: w, height: trackH)
        trackView.layer.cornerRadius = radius
        updateFill()
    }

    private func updateFill() {
        let w = trackView.bounds.width
        let h = trackView.bounds.height
        let fillW = max(0, min(w, w * CGFloat(progress)))
        fillView.frame = CGRect(x: 0, y: 0, width: fillW, height: h)
        fillView.layer.cornerRadius = dragging ? h / 2 : 0
    }
}

/// Holds the drags of the views around the scrub bar (the pages' sideways swipe, the viewer's
/// drag down, the player's own seek / volume / brightness drags) while a finger is on the bar,
/// wherever along the bar it went down: the whole touch scrubs. Asking those drags not to begin
/// (`gestureRecognizerShouldBegin`) is not enough on its own, so they are switched off from the
/// moment the finger lands (a recognizer sees the touch before the page scroller's delayed
/// touches reach the bar) until it lifts. It never recognizes anything itself.
final class ScrubTouchGuard: UIGestureRecognizer {
    private var held: [UIGestureRecognizer] = []

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard held.isEmpty else { return }
        var v = view?.superview
        while let cur = v {
            for g in cur.gestureRecognizers ?? [] where g.isEnabled && (g is UIPanGestureRecognizer || g is UISwipeGestureRecognizer) {
                g.isEnabled = false
                held.append(g)
            }
            v = cur.superview
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        state = .failed
    }

    override func reset() {
        super.reset()
        held.forEach { $0.isEnabled = true }
        held.removeAll()
    }
}

/// Top-centered rounded-rectangle Liquid Glass HUD for player feedback (speed, seek, brightness, volume, lock).
final class HUDView: UIView {
    private let glass: UIVisualEffectView
    private let icon = UIImageView()
    private let label = UILabel()
    private let bar = UIProgressView(progressViewStyle: .bar)
    private var hideWork: DispatchWorkItem?

    override init(frame: CGRect) {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            effect = UIGlassEffect(style: .regular)
        } else {
            effect = UIBlurEffect(style: .systemChromeMaterialDark)
        }
        glass = UIVisualEffectView(effect: effect)
        super.init(frame: frame)
        overrideUserInterfaceStyle = .dark
        backgroundColor = .clear
        alpha = 0
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityIdentifier = "hud"

        glass.overrideUserInterfaceStyle = .dark
        glass.layer.cornerRadius = 14
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        icon.tintColor = .white
        icon.preferredSymbolConfiguration = .init(pointSize: 15, weight: .semibold)
        label.textColor = .white
        label.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        bar.progressTintColor = .white
        bar.trackTintColor = UIColor.white.withAlphaComponent(0.25)
        bar.layer.cornerRadius = 2.5
        bar.clipsToBounds = true
        let stack = UIStackView(arrangedSubviews: [icon, label, bar])
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor), glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor), glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -16),
            bar.widthAnchor.constraint(equalToConstant: 120),
            bar.heightAnchor.constraint(equalToConstant: 5),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(symbol: String, text: String? = nil, progress: Double? = nil, sticky: Bool = false) {
        icon.image = UIImage(systemName: symbol)
        label.text = text
        label.isHidden = text == nil
        accessibilityLabel = text
        bar.isHidden = progress == nil
        if let p = progress { bar.progress = Float(p) }
        hideWork?.cancel()
        if alpha < 1 { UIView.animate(withDuration: 0.12, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { self.alpha = 1 } }
        if !sticky && progress == nil { hide(after: 0.6) }
    }

    func hide(after delay: TimeInterval = 0) {
        hideWork?.cancel()
        let w = DispatchWorkItem { UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) { self.alpha = 0 } }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }
}

final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    init(colors: [UIColor]) {
        super.init(frame: .zero)
        (layer as! CAGradientLayer).colors = colors.map(\.cgColor)
    }
    required init?(coder: NSCoder) { fatalError() }
}
