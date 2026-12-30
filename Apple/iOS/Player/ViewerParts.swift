import UIKit

/// Bottom vertical dark scrim for compact-landscape video overlay legibility.
final class LandscapeGradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    override init(frame: CGRect) {
        super.init(frame: frame)
        guard let g = layer as? CAGradientLayer else { return }
        g.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.72).cgColor]
        g.startPoint = CGPoint(x: 0.5, y: 0)
        g.endPoint = CGPoint(x: 0.5, y: 1)
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Passes touches through unless they hit an interactive descendant (such as `PassThroughView`).
final class CaptionContainerView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Takes touches only in its bottom `activeHeight` points (the caption); above, they reach what
/// is underneath.
final class PassThroughView: UIView {
    var activeHeight: CGFloat = 0
    override func point(inside p: CGPoint, with e: UIEvent?) -> Bool { p.y >= bounds.height - activeHeight && super.point(inside: p, with: e) }
}

/// A page of the full-screen viewer: its position in the list.
protocol ViewerPage: UIViewController {
    var viewerIndex: Int { get }
    /// Hides the media itself while a transition's morph stands in for it (the page's own
    /// controls stay, so they can fade in or out over the morph).
    func setTransitionMediaHidden(_ hidden: Bool)
    /// Puts a transition's morph where the media is, below the page's own controls.
    func insertTransitionMorph(_ morph: UIView)
}

extension UIViewController {
    /// What can present something over this one (a sheet may be open over the viewer).
    var topPresented: UIViewController {
        var v = self
        while let p = v.presentedViewController, !p.isBeingDismissed { v = p }
        return v
    }
}

/// The viewers' tags button: a tag and how many the media has.
enum ViewerTagsButton {
    static func make(tint: UIColor, id: String) -> UIButton {
        var c = UIButton.Configuration.plain()
        c.baseForegroundColor = tint
        c.imagePadding = 4
        c.contentInsets = .init(top: 0, leading: 6, bottom: 0, trailing: 6)
        c.titleTextAttributesTransformer = .init { var a = $0; a.font = UIFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold); return a }
        let b = UIButton(configuration: c)
        b.accessibilityLabel = L("viewer.tags")
        b.accessibilityIdentifier = id
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        update(b, count: 0, open: false)
        return b
    }

    static func update(_ b: UIButton, count: Int, open: Bool) {
        b.configuration?.image = UIImage(systemName: open ? "tag.fill" : "tag", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        b.configuration?.title = count > 0 ? "\(count)" : nil
        b.accessibilityValue = "\(count)"
        if open { b.accessibilityTraits.insert(.selected) } else { b.accessibilityTraits.remove(.selected) }
    }
}

/// Status reported by a viewer page to the global top offload banner.
struct OffloadBannerState {
    var text: String?
    var progress: Float?
    var retry: (() -> Void)?
}

/// The viewers' bottom bars: a black veil over a live blur of what lies under them. Put behind
/// the bar's other subviews.
func addLiveBlurBackground(to bar: UIView) {
    let blur = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
    let veil = UIView()
    veil.backgroundColor = UIColor.black.withAlphaComponent(0.5)
    for v in [veil, blur] {
        v.isUserInteractionEnabled = false
        v.translatesAutoresizingMaskIntoConstraints = false
        bar.insertSubview(v, at: 0)
        NSLayoutConstraint.activate([v.topAnchor.constraint(equalTo: bar.topAnchor), v.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
                                     v.leadingAnchor.constraint(equalTo: bar.leadingAnchor), v.trailingAnchor.constraint(equalTo: bar.trailingAnchor)])
    }
}

/// The viewers' way back (photo and video alike): the system's back control at the top left, a
/// chevron on Liquid Glass (a blurred capsule before iOS 26).
enum ViewerBackButton {
    static func make(target: Any, action: Selector, id: String) -> UIButton {
        var c: UIButton.Configuration
        if #available(iOS 26.0, *) {
            c = .glass()
        } else {
            c = .gray()
            c.background.visualEffect = UIBlurEffect(style: .systemChromeMaterialDark)
            c.baseForegroundColor = .white
        }
        c.image = UIImage(systemName: "chevron.backward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        c.cornerStyle = .capsule
        c.contentInsets = .init(top: 11, leading: 11, bottom: 11, trailing: 11)
        let b = UIButton(configuration: c)
        b.addTarget(target, action: action, for: .touchUpInside)
        b.accessibilityLabel = L("viewer.close")
        b.accessibilityIdentifier = id
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }
}
