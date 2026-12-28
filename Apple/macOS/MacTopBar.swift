import AppKit

// The bar of every page but 浏览, drawn here: the system's own toolbar puts buttons away, moves them
// and lets them bounce as it likes. Only the look of glass is the system's.

/// Where the pieces of the bar stand: groups from the left, a title after them, groups from the
/// right. Nothing is ever left out or put away; the title gives way.
struct MacBarLayout: Equatable {
    static let gap: CGFloat = 8, edge: CGFloat = 12, air: CGFloat = 16
    struct Span: Equatable { var x: CGFloat = 0, width: CGFloat = 0 }
    var left: [CGFloat] = [], right: [CGFloat] = [], title = Span()

    /// `l` and `r` are the ends of the bar; the others are widths, from left to right.
    init(from l: CGFloat, to r: CGFloat, left ls: [CGFloat], title wanted: CGFloat, right rs: [CGFloat]) {
        var x = l + Self.edge
        for w in ls { left.append(x); x += w + Self.gap }
        x += 4
        var end = r - Self.edge
        for w in rs.reversed() { end -= w; right.insert(end, at: 0); end -= Self.gap }
        title = Span(x: x, width: max(0, min(wanted, end - Self.air + Self.gap - x)))
    }
}

private let barHeight: CGFloat = 36

extension NSView {
    /// Whether the window is the one being worked in. In full screen the bar sits in a window of the
    /// system's that is never the main one: there the app decides.
    var isInFront: Bool {
        guard let w = window else { return true }
        return w.canBecomeMain ? w.isMainWindow || w.isKeyWindow : NSApp.isActive
    }
    /// Calls `s` whenever `isInFront` may have changed.
    func watchFront(_ s: Selector) {
        for n in [NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                  NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: s, name: n, object: nil)
        }
    }
}

/// A button in a piece of glass: a soft ground under the pointer, a darker one while it is pressed.
final class MacBarButton: NSButton {
    /// Shows this menu instead of doing something.
    var menuMaker: (() -> NSMenu?)?
    var onPress: (() -> Void)?
    /// The chosen one of several.
    var isChosen = false { didSet { if isChosen != oldValue { setAccessibilityValue(isChosen ? 1 : 0); restyle() } } }
    /// A quieter mark than the others.
    var isQuiet = false { didSet { restyle() } }
    /// For one on a coloured ground, which loses its colour behind other windows.
    var fixedInk: NSColor? { didSet { restyle() } }
    private var symbol = ""
    private var hovering = false { didSet { if hovering != oldValue { watch(); restyle() } } }
    /// Only a mark: no ground under the pointer.
    var isPlain = false { didSet { if isPlain != oldValue { restyle() } } }
    /// A button that a click moves away from under the pointer (the sidebar's, the magnifier) is never
    /// told that the pointer left it: as long as one is lit it looks for itself.
    private var looking: Timer?
    private func watch() {
        looking?.invalidate(); looking = nil
        guard hovering else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            MainActor.assumeIsolated { self.look() }
        }
        RunLoop.main.add(t, forMode: .common)
        looking = t
    }
    private func look() {
        guard hovering else { return }
        guard let w = window, isInFront, !isHiddenOrHasHiddenAncestor else { hovering = false; return }
        if !bounds.contains(convert(w.mouseLocationOutsideOfEventStream, from: nil)) { hovering = false }
    }
    private let ground = CALayer()
    let wide: CGFloat

    init(_ symbol: String, _ label: String, size: CGFloat = 15, weight: NSFont.Weight = .regular, width: CGFloat = barHeight, _ press: (() -> Void)? = nil) {
        wide = width
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: barHeight))
        begin(press)
        imagePosition = .imageOnly
        symbolConfiguration = .init(pointSize: size, weight: weight)
        show(symbol, label)
    }
    /// One with words, wide enough for the longest of `words`.
    init(words: [String], weight: NSFont.Weight = .regular, width: CGFloat? = nil, _ press: (() -> Void)? = nil) {
        let f = NSFont.systemFont(ofSize: 13, weight: weight)
        wide = width ?? MacBarButton.width(of: words, f)
        super.init(frame: NSRect(x: 0, y: 0, width: wide, height: barHeight))
        begin(press)
        font = f
        title = words[0]
    }
    required init?(coder: NSCoder) { fatalError() }
    static func width(of words: [String], _ f: NSFont) -> CGFloat { ceil((words.map { ($0 as NSString).size(withAttributes: [.font: f]).width }.max() ?? 0) + 28) }

    private func begin(_ press: (() -> Void)?) {
        onPress = press
        isBordered = false
        refusesFirstResponder = true
        focusRingType = .none
        setButtonType(.momentaryChange)
        target = self
        action = #selector(pressed)
        wantsLayer = true
        ground.cornerCurve = .continuous
        ground.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.insertSublayer(ground, at: 0)
        watchFront(#selector(restyle))
        restyle()
    }
    func show(_ s: String, _ label: String) {
        guard s != symbol || label != toolTip else { return }
        symbol = s
        image = NSImage(systemSymbolName: s, accessibilityDescription: label)
        toolTip = label
        setAccessibilityLabel(label)
    }
    @objc private func pressed() { if menuMaker != nil { showMenu() } else { onPress?() } }
    private func showMenu() {
        guard let m = menuMaker?() else { return }
        m.autoenablesItems = false
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.maxY + 6 : -6), in: self)
        hovering = false
    }

    override var isEnabled: Bool { didSet { restyle() } }
    /// Held down, with the pointer on it. (Not the system's `isHighlighted`: when the press changes the
    /// page, its end is not always told, and the button would stay dark.)
    private var down = false { didSet { if down != oldValue { restyle() } } }
    override func mouseDown(with e: NSEvent) {
        guard isEnabled else { return }
        guard menuMaker == nil else { return showMenu() }
        guard let w = window else { return }
        down = true
        // (looked at now and then as well: letting go outside, or in another app, may not be told)
        while true {
            guard let next = w.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(timeIntervalSinceNow: 0.2), inMode: .eventTracking, dequeue: true) else {
                if NSEvent.pressedMouseButtons & 1 == 0 { down = false; return }
                continue
            }
            down = bounds.contains(convert(next.locationInWindow, from: nil))
            if next.type == .leftMouseUp { break }
        }
        let on = down
        down = false
        if on, isEnabled { sendAction(action, to: target) }
    }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func layout() {
        super.layout()
        ground.frame = bounds.insetBy(dx: 3, dy: 3)
        ground.cornerRadius = ground.bounds.height / 2
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); restyle() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); restyle() }
    override func viewDidHide() { super.viewDidHide(); hovering = false }
    // (the ink below is the ink that is seen: glass would wash it out)
    override var allowsVibrancy: Bool { false }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
        look()
    }
    override func mouseEntered(with e: NSEvent) { hovering = true }
    override func mouseExited(with e: NSEvent) { hovering = false }
    @objc private func restyle() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let a: CGFloat = !isEnabled ? 0 : down ? 0.16 : isChosen ? 0.12 : hovering && !isPlain ? 0.07 : 0
        ground.backgroundColor = NSColor(white: dark ? 1 : 0, alpha: a).cgColor
        let ink: CGFloat = !isEnabled ? 0.25 : !isInFront ? 0.4 : isQuiet ? 0.5 : dark ? 0.95 : 0.9
        contentTintColor = isInFront && isEnabled && fixedInk != nil ? fixedInk : NSColor(white: dark ? 1 : 0, alpha: ink)
    }
}

/// A capsule of glass with things side by side in it. The glass itself never moves or grows.
class MacGlass: NSView {
    let row = NSView()
    private let glass = NSGlassEffectView()
    private(set) var parts: [NSView]
    private var off: Set<ObjectIdentifier> = []
    private let pad: CGFloat, line = NSBox()
    private let divided: Bool

    init(_ parts: [NSView], divided: Bool = false, tint: NSColor? = nil) {
        self.parts = parts
        self.divided = divided
        pad = parts.count > 1 ? 2 : 0
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: barHeight))
        glass.cornerRadius = barHeight / 2
        glass.tintColor = tint
        glass.contentView = row
        addSubview(glass)
        for p in parts { p.setFrameOrigin(.zero); row.addSubview(p) }
        if divided { line.boxType = .separator; row.addSubview(line) }
        setFrameSize(NSSize(width: wide, height: barHeight))
    }
    required init?(coder: NSCoder) { fatalError() }
    /// Whether one of the parts is there; without it the capsule is shorter.
    func has(_ p: NSView, _ yes: Bool) {
        guard off.contains(ObjectIdentifier(p)) == yes else { return }
        if yes { off.remove(ObjectIdentifier(p)) } else { off.insert(ObjectIdentifier(p)) }
        p.isHidden = !yes
        needsLayout = true
    }
    private var shown: [NSView] { parts.filter { !off.contains(ObjectIdentifier($0)) } }
    var wide: CGFloat { shown.reduce(pad * 2) { $0 + $1.frame.width } }
    override var intrinsicContentSize: NSSize { NSSize(width: wide, height: barHeight) }
    // (the glass itself takes no clicks: the window is moved by it)
    override func hitTest(_ p: NSPoint) -> NSView? { super.hitTest(p).flatMap { $0 !== row && $0.isDescendant(of: row) ? $0 : nil } }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); needsLayout = true }
    override func layout() {
        super.layout()
        glass.frame = bounds
        row.frame = NSRect(origin: .zero, size: bounds.size)
        var x = pad
        for p in shown { p.setFrameOrigin(NSPoint(x: x, y: (bounds.height - p.frame.height) / 2)); x += p.frame.width }
        if divided, let f = shown.first { line.frame = NSRect(x: f.frame.maxX - 0.5, y: 10, width: 1, height: bounds.height - 20) }
    }
}

/// A title over a smaller line. What does not fit ends in "…".
final class MacBarTitle: NSView {
    private final class Words: NSTextField { override var allowsVibrancy: Bool { false } }
    private let top = Words(labelWithString: ""), bottom = Words(labelWithString: "")
    init(size: CGFloat, weight: NSFont.Weight, centred: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: barHeight))
        top.font = .systemFont(ofSize: size, weight: weight)
        bottom.font = .systemFont(ofSize: 11)
        watchFront(#selector(restyle))
        restyle()
        for t in [top, bottom] { t.lineBreakMode = .byTruncatingTail; t.alignment = centred ? .center : .left; addSubview(t) }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); restyle() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); restyle() }
    @objc private func restyle() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        top.textColor = NSColor(white: dark ? 1 : 0, alpha: isInFront ? (dark ? 0.95 : 0.9) : 0.4)
        bottom.textColor = NSColor(white: dark ? 1 : 0, alpha: isInFront ? 0.55 : 0.35)
    }
    /// True when it says something else now.
    @discardableResult func set(_ a: String, _ b: String) -> Bool {
        guard top.stringValue != a || bottom.stringValue != b else { return false }
        (top.stringValue, bottom.stringValue) = (a, b)
        needsLayout = true
        return true
    }
    var wide: CGFloat { top.stringValue.isEmpty ? 0 : ceil(max(top.intrinsicContentSize.width, bottom.stringValue.isEmpty ? 0 : bottom.intrinsicContentSize.width)) + 6 }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); needsLayout = true }
    override func layout() {
        super.layout()
        let a = ceil(top.intrinsicContentSize.height), b = bottom.stringValue.isEmpty ? 0 : ceil(bottom.intrinsicContentSize.height), y = (bounds.height - a - b) / 2
        bottom.isHidden = b == 0
        bottom.frame = NSRect(x: 0, y: y, width: bounds.width, height: b)
        top.frame = NSRect(x: 0, y: y + b, width: bounds.width, height: a)
    }
    // (the window is moved by it)
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
}

/// The bar itself. It lies in the title bar, over a toolbar of the system's without any button (which
/// only gives the height). A page changes what is in it at once: nothing moves.
final class MacTopBar: NSView {
    enum Tool: CaseIterable { case back, zoomOut, zoomIn, more, share, favorite, addTo, takeOut, trash, restore, purge, newFolder }
    /// How far the sidebar reaches: the page's bar begins there.
    var sidebar: () -> CGFloat = { 0 }
    let title = MacBarTitle(size: 15, weight: .bold, centred: false)
    private let buttons: [Tool: MacBarButton]
    private let zoomGlass: MacGlass, itemGlass: MacGlass
    private let singles: [Tool: MacGlass]
    private let searchGlass: MacGlass
    private var left: [MacGlass] = [], right: [MacGlass] = []
    private var shown: Set<Tool> = [], searches = false
    subscript(_ t: Tool) -> MacBarButton { buttons[t]! }

    init(search: NSView) {
        func b(_ s: String, _ key: String, _ id: String, width: CGFloat = 36) -> MacBarButton { let b = MacBarButton(s, L(key), width: width); b.setAccessibilityIdentifier(id); return b }
        func w(_ key: String, _ id: String) -> MacBarButton { let b = MacBarButton(words: [L(key)]); b.setAccessibilityIdentifier(id); return b }
        let all: [Tool: MacBarButton] = [
            .back: b("chevron.left", "mac.toolbar.back", "barBack"),
            .zoomOut: b("minus", "grid.zoomOut", "barZoomOut", width: 38), .zoomIn: b("plus", "grid.zoomIn", "barZoomIn", width: 38),
            .more: b("ellipsis", "grid.more", "barMore"),
            .share: b("square.and.arrow.up", "viewer.share", "barShare"), .favorite: b("star", "common.favorite", "barFavorite"),
            .addTo: b("folder.badge.plus", "common.addToFolder", "barAddTo"), .takeOut: b("folder.badge.minus", "common.removeFromFolder", "barTakeOut"),
            .trash: b("trash", "grid.moveToTrash", "barTrash"),
            .restore: w("common.restore", "barRestore"), .purge: w("common.deletePermanently", "barPurge"),
            .newFolder: b("folder.badge.plus", "common.newFolder", "barNewFolder"),
        ]
        buttons = all
        zoomGlass = MacGlass([all[.zoomOut]!, all[.zoomIn]!], divided: true)
        itemGlass = MacGlass([all[.share]!, all[.favorite]!, all[.addTo]!, all[.takeOut]!, all[.trash]!])
        singles = Dictionary(uniqueKeysWithValues: [Tool.back, .more, .restore, .purge, .newFolder].map { ($0, MacGlass([all[$0]!])) })
        searchGlass = MacGlass([search])
        super.init(frame: .zero)
        for v in [title, zoomGlass, itemGlass, searchGlass] + Array(singles.values) as [NSView] { v.isHidden = true; addSubview(v) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// What the page has: its buttons, and whether it can be searched.
    func set(_ tools: Set<Tool>, search: Bool) {
        guard tools != shown || search != searches else { return }
        (shown, searches) = (tools, search)
        itemGlass.has(self[.takeOut], tools.contains(.takeOut))
        left = tools.contains(.back) ? [singles[.back]!] : []
        right = [tools.contains(.zoomIn) ? zoomGlass : nil, tools.contains(.more) ? singles[.more] : nil, tools.contains(.newFolder) ? singles[.newFolder] : nil,
                 tools.contains(.share) ? itemGlass : nil, tools.contains(.restore) ? singles[.restore] : nil, tools.contains(.purge) ? singles[.purge] : nil,
                 search ? searchGlass : nil].compactMap { $0 }
        needsLayout = true
    }

    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); needsLayout = true }
    override func layout() {
        super.layout()
        let p = MacBarLayout(from: sidebar(), to: bounds.width, left: left.map(\.wide), title: title.wide, right: right.map(\.wide))
        func put(_ v: NSView, _ x: CGFloat, _ w: CGFloat) {
            let f = NSRect(x: x.rounded(), y: ((bounds.height - barHeight) / 2).rounded(), width: w, height: barHeight)
            if v.frame != f { v.frame = f }
        }
        for (v, x) in zip(left + right, p.left + p.right) { put(v, x, v.wide) }
        put(title, p.title.x, p.title.width)
        let here = left + right
        for v in subviews { let gone = v !== title && !here.contains { $0 === v }; if v.isHidden != gone { v.isHidden = gone } }
    }
    // what is between the buttons is the window's title bar, which moves it
    override func hitTest(_ p: NSPoint) -> NSView? { let v = super.hitTest(p); return v === self ? nil : v }
}
