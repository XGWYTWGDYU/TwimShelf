import AppKit

// MARK: - Inline Search Token Attachment (Photos-style pill inside native NSSearchField)

/// One search token embedded inline in `NSSearchField`'s attributed string.
final class MacSearchToken: NSObject {
    let key: String
    init(_ key: String) { self.key = key }

    var title: String { TokenQuery.title(key) }
    var isExcluded: Bool { TokenQuery.isExcluded(key) }
    var spoken: String { TokenQuery.spoken(key) }
}

private final class TokenAttachment: NSTextAttachment {
    let token: MacSearchToken

    init(token: MacSearchToken) {
        self.token = token
        super.init(data: nil, ofType: nil)
        attachmentCell = TokenAttachmentCell(token: token)
    }

    required init?(coder: NSCoder) { fatalError() }
}

private final class TokenAttachmentCell: NSTextAttachmentCell {
    let token: MacSearchToken
    private static let pillFont = NSFont.systemFont(ofSize: 12.5, weight: .regular)
    private static let horizontalPadding: CGFloat = 7
    private static let outerGap: CGFloat = 2
    private static let pillHeight: CGFloat = 19

    init(token: MacSearchToken) {
        self.token = token
        super.init(textCell: token.title)
    }

    required init(coder: NSCoder) { fatalError() }

    private var displayTitle: String {
        token.isExcluded ? "−" + token.title : token.title
    }

    private var textSize: NSSize {
        let s = (displayTitle as NSString).size(withAttributes: [.font: Self.pillFont])
        return NSSize(width: ceil(s.width), height: ceil(s.height))
    }

    override func cellSize() -> NSSize {
        NSSize(width: textSize.width + Self.horizontalPadding * 2 + Self.outerGap * 2, height: Self.pillHeight)
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: -4)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?, characterIndex charIndex: Int, layoutManager: NSLayoutManager) {
        let selected: Bool = {
            guard let tv = controlView as? NSTextView else { return false }
            return tv.selectedRanges.contains { r in
                let range = r.rangeValue
                return range.length > 0 && NSLocationInRange(charIndex, range)
            }
        }()
        drawPill(in: cellFrame, selected: selected)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        drawPill(in: cellFrame, selected: false)
    }

    private func drawPill(in cellFrame: NSRect, selected: Bool) {
        let pillRect = cellFrame.insetBy(dx: Self.outerGap, dy: 0)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5)

        let fillColor: NSColor
        let textColor: NSColor
        if token.isExcluded {
            fillColor = selected ? .systemRed : NSColor.systemRed.withAlphaComponent(0.18)
            textColor = selected ? .white : .systemRed
        } else if selected {
            fillColor = .controlAccentColor
            textColor = .white
        } else {
            fillColor = NSColor.labelColor.withAlphaComponent(0.10)
            textColor = .labelColor
        }

        fillColor.setFill()
        path.fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.pillFont,
            .foregroundColor: textColor,
        ]
        let sz = textSize
        let origin = NSPoint(
            x: pillRect.minX + ((pillRect.width - sz.width) / 2).rounded(),
            y: pillRect.minY + ((pillRect.height - sz.height) / 2).rounded()
        )
        (displayTitle as NSString).draw(at: origin, withAttributes: attrs)
    }
}

// MARK: - Native NSSearchField with Inline Tokens

/// Native `NSSearchField` that turns condition words, once a space follows them, into inline
/// `TokenAttachment` pills (words to search for stay text), preserving native Liquid Glass bezel,
/// focus ring, cancel button, and IME composition.
final class TokenSearchField: NSSearchField, NSSearchFieldDelegate {
    /// The capsules and text after finished words (nil: nothing became a capsule).
    var splitText: ((String, [MacSearchToken]) -> (tokens: [MacSearchToken], rest: String)?)?
    var onTextChange: (() -> Void)?
    var onBeginEditing: (() -> Void)?
    var onEndEditing: (() -> Void)?
    var onCommit: (() -> Void)?
    var onFocus: (() -> Void)?
    var onClear: (() -> Void)?

    private static let tokenizers = CharacterSet(charactersIn: " \u{3000}")
    private static let baseFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    private var isSyncing = false

    private let defaultSearchImage: NSImage? = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: L("common.search"))
    private lazy var mascotSearchImage: NSImage = {
        let img = Mascot.icon("search", side: 18)
        img.isTemplate = false
        return img
    }()

    /// A search is being typed (the field edited, something in it, not run yet): the toolbar shows
    /// its 搜索 button beside the field while this is true.
    private(set) var isTypingSearch = false
    var onTypingSearchChanged: ((Bool) -> Void)?
    /// The search just ran (Return or 搜索): the button waits for the next change.
    private var ran = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        allowsEditingTextAttributes = true
        importsGraphics = false
        font = Self.baseFont
        sendsWholeSearchString = false
        sendsSearchStringImmediately = false
        delegate = self
        if let cell = cell as? NSSearchFieldCell {
            cell.cancelButtonCell?.target = self
            cell.cancelButtonCell?.action = #selector(cancelButtonClicked)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func updateLeadingIcon(active: Bool) {
        guard let searchCell = (cell as? NSSearchFieldCell)?.searchButtonCell else { return }
        if active && Mascot.isOn {
            searchCell.image = mascotSearchImage
        } else {
            searchCell.image = defaultSearchImage
        }
        needsDisplay = true
    }

    /// Return or 搜索: the last word too becomes a capsule when it is a condition, and the search
    /// is committed (the list closes).
    func submit() {
        tokenizeFinishedWords(all: true)
        onCommit?()
        ran = true
        updateGoButton()
    }

    private var isEditingHere: Bool {
        guard let editor = currentEditor() else { return false }
        return window?.firstResponder === editor
    }

    /// Whether a search is being typed now (see isTypingSearch), told when it changes.
    func updateGoButton() {
        let now = !ran && isEditingHere && !isEmpty
        guard now != isTypingSearch else { return }
        isTypingSearch = now
        onTypingSearchChanged?(now)
    }

    @objc private func cancelButtonClicked() {
        setContent(tokens: [], typed: "")
        onClear?()
    }

    /// Tokens followed by any trailing untokenized text.
    var tokens: [MacSearchToken] {
        extractParts(from: liveAttributedString).tokens
    }

    var typedText: String {
        extractParts(from: liveAttributedString).typed
    }

    var isEmpty: Bool {
        tokens.isEmpty && typedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Compatibility accessor matching previous `objectValue` usage in callers & debug tours.
    override var objectValue: Any? {
        get {
            let parts = extractParts(from: liveAttributedString)
            return parts.tokens + (parts.typed.isEmpty ? [] : [parts.typed]) as [Any]
        }
        set {
            let list = (newValue as? [Any]) ?? []
            let toks = list.compactMap { $0 as? MacSearchToken }
            let text = list.compactMap { $0 as? String }.joined(separator: " ")
            setContent(tokens: toks, typed: text)
        }
    }

    private var liveAttributedString: NSAttributedString {
        if let tv = currentEditor() as? NSTextView, let storage = tv.textStorage {
            return storage
        }
        return attributedStringValue
    }

    func setContent(tokens: [MacSearchToken], typed: String) {
        let attr = buildAttributedString(tokens: tokens, typed: typed)
        isSyncing = true
        defer { isSyncing = false }
        if let tv = currentEditor() as? NSTextView, let storage = tv.textStorage {
            storage.setAttributedString(attr)
            tv.typingAttributes = Self.textAttributes
            tv.setSelectedRange(NSRange(location: storage.length, length: 0))
        } else {
            attributedStringValue = attr
        }
        needsDisplay = true
        DispatchQueue.main.async { [weak self] in self?.updateGoButton() }
    }

    private static var textAttributes: [NSAttributedString.Key: Any] {
        [.font: baseFont, .foregroundColor: NSColor.labelColor]
    }

    private func buildAttributedString(tokens: [MacSearchToken], typed: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for tok in tokens {
            let att = TokenAttachment(token: tok)
            let s = NSMutableAttributedString(attachment: att)
            s.addAttributes(Self.textAttributes, range: NSRange(location: 0, length: s.length))
            result.append(s)
        }
        if !typed.isEmpty {
            result.append(NSAttributedString(string: typed, attributes: Self.textAttributes))
        }
        return result
    }

    private func extractParts(from attr: NSAttributedString) -> (tokens: [MacSearchToken], typed: String) {
        var toks: [MacSearchToken] = []
        var text = ""
        let full = NSRange(location: 0, length: attr.length)
        attr.enumerateAttributes(in: full, options: []) { attrs, range, _ in
            if let att = attrs[.attachment] as? TokenAttachment {
                toks.append(att.token)
            } else {
                let piece = (attr.string as NSString).substring(with: range)
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                text += piece
            }
        }
        return (toks, text)
    }

    private var composing: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() == true }

    /// Turns the finished condition words (followed by a space, or all of them on Return) into
    /// inline `TokenAttachment`s; the other words stay as they are.
    private func tokenizeFinishedWords(all: Bool) {
        guard !composing else { return }
        let parts = extractParts(from: liveAttributedString)
        guard !parts.typed.isEmpty, let (toks, rest) = splitText?(all ? parts.typed + " " : parts.typed, parts.tokens) else { return }
        setContent(tokens: toks, typed: rest)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { ran = false; DispatchQueue.main.async { [weak self] in self?.updateGoButton() } }
        // the list opens for a click in the field or Tab into it, not when the field gets the
        // focus back on its own (a popover closing on a click elsewhere hands it back)
        if ok, let e = NSApp.currentEvent {
            let here = (e.type == .leftMouseDown || e.type == .leftMouseUp) && e.window === window && bounds.contains(convert(e.locationInWindow, from: nil))
            if here || e.type == .keyDown { DispatchQueue.main.async { [weak self] in self?.onFocus?() } }
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        DispatchQueue.main.async { [weak self] in self?.onFocus?() }
    }

    // MARK: NSSearchFieldDelegate / NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        if let tv = currentEditor() as? NSTextView {
            tv.typingAttributes = Self.textAttributes
        }
        updateGoButton()
        onBeginEditing?()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard !isSyncing else { return }
        if let tv = currentEditor() as? NSTextView {
            tv.typingAttributes = Self.textAttributes
        }
        if typedText.unicodeScalars.contains(where: Self.tokenizers.contains) {
            tokenizeFinishedWords(all: false)
        }
        ran = false
        updateGoButton()
        onTextChange?()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        DispatchQueue.main.async { [weak self] in self?.updateGoButton() }
        onEndEditing?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            submit()
            return true
        }
        return false
    }
}

// MARK: - Photos-Style Borderless Frosted Dropdown Window

/// Borderless child window positioned directly under the search field (no popover arrow), matching
/// macOS Photos' frosted glass search suggestions dropdown.
private final class SuggestionsDropdownWindow: NSWindow {
    private let listView: MacSuggestionList
    private let surface: NSView

    init(list: MacSuggestionList) {
        self.listView = list
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 14
            self.surface = glass
        } else {
            let vfx = NSVisualEffectView()
            vfx.material = .popover
            vfx.blendingMode = .behindWindow
            vfx.state = .active
            vfx.wantsLayer = true
            vfx.layer?.cornerRadius = 12
            vfx.layer?.masksToBounds = true
            self.surface = vfx
        }
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        isReleasedWhenClosed = false
        collectionBehavior = [.transient, .ignoresCycle]

        surface.translatesAutoresizingMaskIntoConstraints = false
        list.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(surface)
        if #available(macOS 26.0, *), let glass = surface as? NSGlassEffectView {
            glass.contentView = list
        } else {
            surface.addSubview(list)
            NSLayoutConstraint.activate([
                list.topAnchor.constraint(equalTo: surface.topAnchor),
                list.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
                list.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
                list.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            ])
        }
        NSLayoutConstraint.activate([
            surface.topAnchor.constraint(equalTo: root.topAnchor),
            surface.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: root.trailingAnchor),
        ])
        contentView = root
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(under anchor: NSView, size: NSSize) {
        guard let parent = anchor.window else { return }
        let rectInWindow = anchor.convert(anchor.bounds, to: nil)
        let rectOnScreen = parent.convertToScreen(rectInWindow)
        let width = size.width
        let height = size.height
        // Align left edge with the search field (clamping to screen right edge if needed).
        var originX = rectOnScreen.minX
        if let screen = parent.screen ?? NSScreen.main {
            let maxX = screen.visibleFrame.maxX - 12
            if originX + width > maxX { originX = max(screen.visibleFrame.minX + 12, maxX - width) }
        }
        let originY = rectOnScreen.minY - height - 6
        setFrame(NSRect(x: originX.rounded(), y: originY.rounded(), width: width.rounded(), height: height.rounded()), display: true)
        if self.parent !== parent {
            self.parent?.removeChildWindow(self)
            parent.addChildWindow(self, ordered: .above)
        }
        orderFront(nil)
    }

    func dismiss() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }
}

// MARK: - MacTokenSearch Controller

/// Coordinates `TokenSearchField` (hosted in a native `NSSearchToolbarItem`) and the Photos-style
/// suggestions dropdown window. Action buttons live independently as native `NSToolbarItem`s.
final class MacTokenSearch: NSObject {
    let field = TokenSearchField()
    var onChange: ((TokenQuery) -> Void)?
    var onEditingChanged: ((Bool) -> Void)?
    var onActiveChanged: ((Bool) -> Void)?
    /// A search is being typed (the toolbar's 搜索 button shows beside the field), told on changes.
    var onTypingSearchChanged: ((Bool) -> Void)?
    var isTypingSearch: Bool { field.isTypingSearch }
    /// The toolbar's 搜索 button: what Return does.
    func submit() {
        field.window?.makeFirstResponder(field)
        field.submit()
    }

    private(set) var isActive = false
    private var tagCache: [TagCount] = []
    private var folderCache: [(name: String, count: Int)] = []
    private var tagsLoading = false
    private var tagsLoaded = false
    private let list = MacSuggestionList()
    private lazy var dropdown = SuggestionsDropdownWindow(list: list)
    private var clickMonitor: Any?
    private var mascotObserver: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?
    private var suppressFocusOpen = false

    override init() {
        super.init()
        field.placeholderString = L("search.placeholder")
        field.setAccessibilityIdentifier("search")
        field.splitText = { [weak self] text, toks in
            guard let self, let (keys, rest) = TokenQuery.split(text, existing: toks.map(\.key)) else { return nil }
            return (keys.map { MacSearchToken(self.knownFolderCase($0)) }, rest)
        }
        field.onTextChange = { [weak self] in self?.changed(); self?.showSuggestions() }
        field.onBeginEditing = { [weak self] in self?.tagsLoaded = false; self?.showSuggestions(); self?.onEditingChanged?(true) }
        field.onEndEditing = { [weak self] in self?.endedEditing(); self?.onEditingChanged?(false) }
        field.onCommit = { [weak self] in
            guard let self else { return }
            TokenQuery.words(self.field.typedText).filter { TokenQuery.negated($0) == nil }.map(TokenQuery.term).forEach(SearchHistory.add)
            self.changed(); self.closeList()
        }
        field.onClear = { [weak self] in self?.clearSearch() }
        field.onTypingSearchChanged = { [weak self] t in self?.onTypingSearchChanged?(t) }
        field.onFocus = { [weak self] in
            guard let self else { return }
            if self.suppressFocusOpen { self.suppressFocusOpen = false; return }
            self.showSuggestions()
        }
        list.onPick = { [weak self] in self?.focusAfterPick() }
        // the list stays under the field when the window is resized (it moves with it anyway)
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let self, (n.object as? NSWindow) === self.field.window, self.dropdown.isVisible else { return }
                self.showSuggestions()
            }
        }
        mascotObserver = NotificationCenter.default.addObserver(forName: Mascot.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.field.updateLeadingIcon(active: self.isActive)
            }
        }
    }

    deinit {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let mascotObserver { NotificationCenter.default.removeObserver(mascotObserver) }
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
    }

    private var tokens: [MacSearchToken] { field.tokens }
    /// The whole search as keys (the words as "t:" keys), to search again with a change.
    var keys: [String] { TokenQuery.keys(tokens.map(\.key), text: field.typedText) }

    /// A word to search for (a tag's "search this"): into the text beside the capsules.
    func addTerm(_ t: String) {
        let t = t.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return }
        SearchHistory.add(t)
        field.setContent(tokens: tokens, typed: TokenQuery.appending([t], to: field.typedText))
        changed()
    }

    /// The search of a filter (an author, a tag, a folder …): its conditions as capsules, its
    /// words as text; added to the search, or in place of it.
    func search(keys new: [String], replacing: Bool) {
        let (conds, words) = TokenQuery.separate(new)
        let old = replacing ? [] : tokens.map(\.key)
        let text = replacing ? TokenQuery.appending(words, to: "") : TokenQuery.appending(words, to: field.typedText)
        field.setContent(tokens: TokenQuery.adding(conds, to: old).map { MacSearchToken($0) }, typed: text)
        changed()
    }

    /// A tag was renamed: the search follows the new name.
    func renameTerm(_ old: String, to new: String) {
        guard let text = TokenQuery.renaming(old, to: new, in: field.typedText) else { return }
        field.setContent(tokens: tokens, typed: text)
        changed()
    }

    func clearSearch() {
        // the clear button is inside the field: its click must not open the list again
        suppressFocusOpen = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.suppressFocusOpen = false }
        field.setContent(tokens: [], typed: "")
        changed()
        closeList()
        field.window?.makeFirstResponder(nil)
    }

    func closeList() {
        dropdown.dismiss()
    }

    private func endedEditing() {
        changed()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.dropdown.isVisible,
                  self.field.window?.firstResponder !== self.field.currentEditor() else { return }
            self.closeList()
        }
    }

    private func watchClicks() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] e in
            guard let self else { return e }
            if e.type == .keyDown {
                if e.keyCode == 53, self.dropdown.isVisible { self.closeList(); return nil }   // Esc
                return e
            }
            if e.window === self.dropdown { return e }
            let inField = e.window === self.field.window && self.field.bounds.contains(self.field.convert(e.locationInWindow, from: nil))
            if self.dropdown.isVisible {
                self.closeList()
                if inField {
                    self.suppressFocusOpen = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.suppressFocusOpen = false }
                }
            } else if inField, e.type == .leftMouseDown {
                DispatchQueue.main.async { if !self.suppressFocusOpen { self.showSuggestions() } }
            }
            return e
        }
    }

    #if DEBUG
    func debugType(_ text: String) {
        field.window?.makeFirstResponder(field)
        field.currentEditor()?.insertText(text)
        changed()
        showSuggestions()
    }

    var debugPopoverWindow: NSWindow? { dropdown.isVisible ? dropdown : nil }
    var debugSuggestions: String {
        list.sections.map { "\($0.title ?? "")(\($0.rows.map(\.title).joined(separator: ",")))" }.joined(separator: " ")
            + " size=\(dropdown.frame.size) list=\(list.frame.size)"
    }
    #endif

    private var typed: String { field.typedText.trimmingCharacters(in: .whitespaces) }

    private func focusAfterPick() {
        field.window?.makeKeyAndOrderFront(nil)
        field.window?.makeFirstResponder(field)
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: (ed.string as NSString).length, length: 0) }
        showSuggestions()
    }

    private func showSuggestions() {
        if !tagsLoaded, !tagsLoading {
            tagsLoading = true
            // back on the main thread after the wait: the dropdown is a window (made lazily here
            // when the field has not shown it yet), and AppKit ends the app for a window made on
            // any other thread
            Task { @MainActor [weak self] in
                let (tags, folders) = await Task.detached { (Core.allTags(), Core.folders()) }.value
                guard let self else { return }
                self.tagCache = tags; self.folderCache = folders; self.tagsLoading = false; self.tagsLoaded = true
                if self.dropdown.isVisible { self.showSuggestions() }
            }
        }
        list.sections = suggestionSections()
        // (shown from the search field's events, always on the main thread)
        let stats = MainActor.assumeIsolated { ActivityCenter.shared.statsLine }
        list.footer = (stats.isEmpty ? "" : stats + "\n") + SearchHighlight.guide
        guard field.window != nil, !field.isHiddenOrHasHiddenAncestor else { return }
        let size = list.fittingSize(width: max(field.bounds.width, 360))
        list.setFrameSize(size)
        dropdown.show(under: field, size: size)
        watchClicks()
    }

    private func suggestionSections() -> [MacSuggestionList.Section] {
        SearchSuggestions.sections(text: field.typedText, keys: tokens.map(\.key), tags: tagCache, folders: folderCache).map { sec in
            .init(title: sec.title, rows: sec.rows.map { r in
                let tint: NSColor = switch r.tint {
                case .accent: .controlAccentColor
                case .folder: .systemTeal
                case .secondary: .secondaryLabelColor
                case .exclude: .systemRed
                }
                return MacSuggestionList.Row(id: r.id, title: r.title, subtitle: r.subtitle, symbol: r.symbol, tint: tint, destructive: r.destructive,
                                             action: r.action.map { a in { [weak self] in self?.perform(a) } })
            })
        }
    }

    private func perform(_ a: SearchSuggestion.Action) {
        let keep = tokens
        // the other words stay; the one being typed gives way to what was picked
        let text = field.typedText
        let others = TokenQuery.appending([], to: String(text.dropLast(TokenQuery.typedWord(text).count)))
        switch a {
        case .key(let k):
            field.setContent(tokens: keep.contains { $0.key == k } ? keep : keep + [MacSearchToken(k)], typed: others)
        case .word(let w):
            if TokenQuery.negated(w) == nil { SearchHistory.add(w) }
            field.setContent(tokens: keep, typed: TokenQuery.replacingTyped(text, with: w))
        case .folder(let name, let excluded):
            var t = keep
            if let last = t.last?.key, last == TokenQuery.pendingFolder || last == TokenQuery.minus + TokenQuery.pendingFolder { t.removeLast() }
            if !excluded { t.removeAll { $0.key.hasPrefix("d:") } }
            field.setContent(tokens: t + [MacSearchToken((excluded ? TokenQuery.minus : "") + TokenQuery.folderKey(name))], typed: others)
        case .clearHistory:
            SearchHistory.clear()
        }
        changed()
    }

    /// The capsules and the words typed beside them decide the search (the word being typed too,
    /// so the results follow the typing).
    private func changed() {
        let keys = tokens.map(\.key)
        let nowActive = !keys.isEmpty || !field.isEmpty
        field.updateLeadingIcon(active: nowActive)
        if nowActive != isActive {
            isActive = nowActive
            onActiveChanged?(nowActive)
        }
        onChange?(TokenQuery(keys: keys, text: field.typedText))
    }

    /// A folder capsule named as the folder is (a typed name matches it in any case).
    private func knownFolderCase(_ key: String) -> String {
        let minus = key.hasPrefix(TokenQuery.minus)
        let bare = minus ? String(key.dropFirst()) : key
        guard bare.hasPrefix("d:") else { return key }
        let typed = String(bare.dropFirst(2))
        let name = folderCache.first { $0.name.lowercased() == typed.lowercased() }?.name ?? typed
        return (minus ? TokenQuery.minus : "") + TokenQuery.folderKey(name)
    }
}

// MARK: - Suggestion List (Photos-style rows with hairline footer divider)

final class MacSuggestionList: NSView {
    struct Row {
        var id: String
        var title: String
        var subtitle: String? = nil
        var symbol: String? = nil
        var tint: NSColor = .controlAccentColor
        var destructive = false
        var action: (() -> Void)? = nil
    }
    struct Section { var title: String?; var rows: [Row] }

    var sections: [Section] = [] { didSet { rebuild() } }
    var footer = "" { didSet { rebuild() } }
    var onPick: (() -> Void)?
    private let stack = NSStackView()
    private let scroll = NSScrollView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityIdentifier("searchSuggestions")
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 10, right: 8)
        let doc = FlippedStackHost()
        doc.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor), doc.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor), stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func fittingSize(width: CGFloat) -> NSSize {
        let headerH = ceil(NSFont.systemFont(ofSize: 11, weight: .semibold).boundingRectForFont.height)
        var h: CGFloat = stack.edgeInsets.top
        for sec in sections {
            if sec.title != nil { h += headerH + 4 }
            h += CGFloat(sec.rows.count) * 28 + CGFloat(max(0, sec.rows.count - 1)) * stack.spacing + 10
        }
        if !footer.isEmpty {
            let f = NSTextField(wrappingLabelWithString: footer)
            f.font = .systemFont(ofSize: 11)
            h += 13 + ceil(f.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - 24, height: .greatestFiniteMagnitude)).height)
        } else if !sections.isEmpty {
            h -= 10
        }
        h += stack.edgeInsets.bottom
        return NSSize(width: width, height: min(ceil(h), 520))
    }

    private func rebuild() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for s in sections {
            if let t = s.title {
                let h = NSTextField(labelWithString: t)
                h.font = .systemFont(ofSize: 11, weight: .semibold)
                h.textColor = .secondaryLabelColor
                stack.addArrangedSubview(h)
                stack.setCustomSpacing(4, after: h)
            }
            for r in s.rows {
                let v = MacSuggestionRow(r) { [weak self] in r.action?(); self?.onPick?() }
                stack.addArrangedSubview(v)
                v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
            }
            if let last = stack.arrangedSubviews.last { stack.setCustomSpacing(10, after: last) }
        }
        if !footer.isEmpty {
            if !sections.isEmpty {
                let sep = NSBox()
                sep.boxType = .separator
                stack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
                stack.setCustomSpacing(8, after: sep)
            }
            let f = NSTextField(wrappingLabelWithString: footer)
            f.font = .systemFont(ofSize: 11)
            f.textColor = .secondaryLabelColor
            f.setAccessibilityIdentifier("statsLine")
            stack.addArrangedSubview(f)
            f.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
    }
}

private final class FlippedStackHost: NSView { override var isFlipped: Bool { true } }

private final class MacSuggestionRow: NSView {
    private let pick: () -> Void
    private var area: NSTrackingArea?

    init(_ r: MacSuggestionList.Row, pick: @escaping () -> Void) {
        self.pick = pick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        let icon = NSImageView(image: r.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) } ?? NSImage())
        icon.contentTintColor = r.destructive ? .systemRed : r.tint
        icon.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        let t = NSTextField(labelWithString: r.title)
        t.font = .systemFont(ofSize: 13)
        if r.destructive { t.textColor = .systemRed }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let d = NSTextField(labelWithString: r.subtitle ?? "")
        d.font = .systemFont(ofSize: 12)
        d.textColor = .secondaryLabelColor
        d.lineBreakMode = .byTruncatingTail
        d.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let st = NSStackView(views: [icon, t, spacer, d])
        st.spacing = 8
        st.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: topAnchor), st.bottomAnchor.constraint(equalTo: bottomAnchor),
            st.leadingAnchor.constraint(equalTo: leadingAnchor), st.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(equalToConstant: 28), icon.widthAnchor.constraint(equalToConstant: 18),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(r.title)
        setAccessibilityIdentifier("sugg-" + r.id)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area!)
    }
    /// The one row lit up under the pointer: lighting another puts it out (a row the list rebuilt or
    /// scrolled from under a still pointer may never be told the pointer left).
    private static weak var lit: MacSuggestionRow?
    private func light(_ on: Bool) {
        layer?.backgroundColor = on ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.18).cgColor : nil
    }
    override func mouseEntered(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if Self.lit !== self { Self.lit?.light(false) }
        Self.lit = self
        light(true)
    }
    override func mouseExited(with event: NSEvent) {
        if Self.lit === self { Self.lit = nil }
        light(false)
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, Self.lit === self { Self.lit = nil; light(false) }
    }
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { pick() } }
    override func accessibilityPerformPress() -> Bool { pick(); return true }
}
