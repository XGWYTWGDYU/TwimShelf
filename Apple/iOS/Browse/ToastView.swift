import UIKit

/// Short message above the bottom bar with an optional action (e.g. undo).
final class ToastView: UIView {
    private let label = UILabel()
    private let button = UIButton(type: .system)
    private var action: (() -> Void)?
    private var hideWork: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
        blur.translatesAutoresizingMaskIntoConstraints = false
        blur.layer.cornerRadius = 18
        blur.layer.cornerCurve = .continuous
        blur.clipsToBounds = true
        addSubview(blur)
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white
        label.numberOfLines = 2
        var cfg = UIButton.Configuration.tinted()
        cfg.cornerStyle = .medium
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        cfg.baseForegroundColor = .tintColor
        cfg.baseBackgroundColor = .tintColor
        cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .systemFont(ofSize: 14, weight: .semibold)
            return out
        }
        button.configuration = cfg
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addAction(UIAction { [weak self] _ in self?.action?(); self?.hide() }, for: .touchUpInside)
        button.accessibilityIdentifier = "toastAction"
        let st = UIStackView(arrangedSubviews: [label, button])
        st.spacing = 14
        st.alignment = .center
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([
            blur.topAnchor.constraint(equalTo: topAnchor), blur.bottomAnchor.constraint(equalTo: bottomAnchor),
            blur.leadingAnchor.constraint(equalTo: leadingAnchor), blur.trailingAnchor.constraint(equalTo: trailingAnchor),
            st.topAnchor.constraint(equalTo: topAnchor, constant: 12), st.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            st.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18), st.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
        alpha = 0
        isHidden = true
        accessibilityIdentifier = "toast"
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, action title: String? = nil, _ action: (() -> Void)? = nil) {
        label.text = text
        var cfg = button.configuration ?? UIButton.Configuration.tinted()
        cfg.title = title
        cfg.baseForegroundColor = tintColor
        cfg.baseBackgroundColor = tintColor
        button.configuration = cfg
        button.isHidden = title == nil
        self.action = action
        hideWork?.cancel()
        isHidden = false
        superview?.bringSubviewToFront(self)
        transform = CGAffineTransform(translationX: 0, y: 12)
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.5) { self.alpha = 1; self.transform = .identity }
        let w = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
    }

    func hide() {
        hideWork?.cancel()
        UIView.animate(withDuration: 0.2, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0, animations: { self.alpha = 0 }) { _ in self.isHidden = true; self.action = nil }
    }
}

extension UIViewController {
    /// The app's one toast (as in 浏览 and the grids) on any page: made the first time a page
    /// needs one, above the bottom edge, and reused after that.
    func showToast(_ text: String, action title: String? = nil, _ action: (() -> Void)? = nil) {
        let toast = view.subviews.lazy.compactMap { $0 as? ToastView }.first ?? {
            let t = ToastView()
            t.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(t)
            NSLayoutConstraint.activate([
                t.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
                t.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
                t.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -32),
            ])
            return t
        }()
        toast.show(text, action: title, action)
    }
}
