import AppKit

/// Short message at the bottom of the feed with an optional action (e.g. undo).
final class MacToast: NSVisualEffectView {
    private let label = NSTextField(labelWithString: "")
    private let button = NSButton()
    private var action: (() -> Void)?
    private var hideWork: DispatchWorkItem?

    init() {
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 14
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        button.bezelStyle = .inline
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 7
        button.layer?.cornerCurve = .continuous
        button.target = self
        button.action = #selector(fire)
        button.setAccessibilityIdentifier("toastAction")
        let st = NSStackView(views: [label, button])
        st.spacing = 14
        st.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 14)
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([st.topAnchor.constraint(equalTo: topAnchor), st.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     st.leadingAnchor.constraint(equalTo: leadingAnchor), st.trailingAnchor.constraint(equalTo: trailingAnchor)])
        alphaValue = 0
        isHidden = true
        setAccessibilityIdentifier("toast")
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: String, action title: String? = nil, _ action: (() -> Void)? = nil) {
        label.stringValue = text
        button.isHidden = title == nil
        button.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
        button.attributedTitle = NSAttributedString(string: title.map { "  \($0)  " } ?? "", attributes: [.foregroundColor: NSColor.controlAccentColor, .font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        self.action = action
        hideWork?.cancel()
        isHidden = false
        layer?.zPosition = 100
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; $0.timingFunction = .springy; animator().alphaValue = 1 }
        let w = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: w)
    }

    func hide() {
        hideWork?.cancel()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; $0.timingFunction = .springy; animator().alphaValue = 0 }) { [weak self] in self?.isHidden = true; self?.action = nil }
    }

    @objc private func fire() { action?(); hide() }
}
