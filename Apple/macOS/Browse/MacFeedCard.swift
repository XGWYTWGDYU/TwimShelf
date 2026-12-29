import AppKit
import SwiftUI
import AVFoundation

/// One card: media pager above the caption (author, text, link, tags).
final class FeedCard: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("FeedCard")
    static let mediaRatio: CGFloat = 1.25

    var onOpen: ((FeedItem) -> Void)?
    var onTag: ((String) -> Void)?
    var onAddTag: ((FeedCard, NSView, NSRect) -> Void)?
    var onFavorite: (() -> Void)?
    var onRecent: (() -> Void)?
    var onPage: (() -> Void)?
    /// Right-click menu of a tag pill.
    var menuForTag: ((TagView, FeedItem) -> NSMenu?)?
    /// Right-click menu of the favorite pill.
    var menuForFavorite: ((FeedItem) -> NSMenu?)?
    private(set) var items: [FeedItem] = []
    private(set) var page = 0

    let mediaView = SwipeMediaView()
    let mediaImage = ImageLayerView()
    let playerLayer = AVPlayerLayer()
    private var inlineReadiness: NSKeyValueObservation?
    private var videoShape: NSKeyValueObservation?
    private var resumeImage: NSImage?
    /// The frame where the card's video stopped (nil while it plays or before it played).
    var inlineStill: NSImage? { resumeImage }
    private let playBadge = NSImageView()
    private let badBadge = NSTextField(labelWithString: L("card.badge.damaged"))
    private let cloudBadge = NSImageView()
    private let counter = NSTextField(labelWithString: "")
    private let prevButton = NSButton()
    private let nextButton = NSButton()
    private let author = NSTextField(labelWithString: "")
    private let body = NSTextField(wrappingLabelWithString: "")
    private let link = NSButton()
    let tagScroll = MacHScroll()
    private var tags: TagStripView { tagScroll.strip }

    var current: FeedItem? { items.indices.contains(page) ? items[page] : nil }

    var viewerSourceFrame: NSRect? {
        guard let item = current, mediaView.window != nil else { return nil }
        let bounds = mediaView.bounds
        let size = mediaImage.image?.size
            ?? (item.width > 0 && item.height > 0 ? CGSize(width: item.width, height: item.height) : bounds.size)
        let video = playerLayer.videoRect
        let frame = video.isEmpty ? AVMakeRect(aspectRatio: size, insideRect: bounds) : video
        guard !frame.isEmpty, frame.intersects(mediaView.visibleRect) else { return nil }
        return mediaView.convert(frame, to: nil)
    }

    /// The corners of `frameInWindow` (the media's place) that are the card's own rounded top
    /// corners: only there does the media look round on the card.
    func viewerSourceCorners(for frameInWindow: NSRect) -> CACornerMask {
        guard mediaView.window != nil else { return [] }
        let b = mediaView.convert(mediaView.bounds, to: nil)
        let near: (CGFloat, CGFloat) -> Bool = { abs($0 - $1) < 1 }
        guard near(frameInWindow.maxY, b.maxY) else { return [] }   // window coordinates: y up
        var c: CACornerMask = []
        if near(frameInWindow.minX, b.minX) { c.insert(.layerMinXMaxYCorner) }
        if near(frameInWindow.maxX, b.maxX) { c.insert(.layerMaxXMaxYCorner) }
        return c
    }

    override func loadView() {
        let root = MacCardView()
        view = root

        mediaView.wantsLayer = true
        mediaView.layer?.cornerRadius = 18
        mediaView.layer?.cornerCurve = .continuous
        mediaView.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        mediaView.layer?.masksToBounds = true
        // a quiet neutral behind images that do not fill the frame (black bars looked like a broken image)
        mediaView.layer?.backgroundColor = MacCardView.mediaFill.cgColor
        playerLayer.videoGravity = .resizeAspect
        mediaView.layer?.addSublayer(playerLayer)
        playBadge.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: L("place.videos"))
        playBadge.symbolConfiguration = .init(pointSize: 40, weight: .regular)
        playBadge.contentTintColor = .white.withAlphaComponent(0.9)
        counter.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        counter.textColor = .white
        counter.wantsLayer = true
        counter.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        counter.layer?.cornerRadius = 8
        for (b, sym, sel) in [(prevButton, "chevron.left.circle.fill", #selector(prev)), (nextButton, "chevron.right.circle.fill", #selector(next))] {
            b.isBordered = false
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            b.symbolConfiguration = .init(pointSize: 22, weight: .regular)
            b.contentTintColor = .white.withAlphaComponent(0.85)
            b.target = self; b.action = sel
        }
        badBadge.font = .systemFont(ofSize: 11, weight: .bold)
        badBadge.textColor = .white
        badBadge.wantsLayer = true
        badBadge.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.85).cgColor
        badBadge.layer?.cornerRadius = 8
        badBadge.isHidden = true
        badBadge.setAccessibilityIdentifier("badBadge")
        cloudBadge.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: nil)
        cloudBadge.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        cloudBadge.contentTintColor = .white
        cloudBadge.wantsLayer = true
        cloudBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.5).cgColor
        cloudBadge.layer?.cornerRadius = 11
        cloudBadge.isHidden = true
        cloudBadge.setAccessibilityIdentifier("offloadedBadge")
        [mediaImage, playBadge, counter, prevButton, nextButton, badBadge, cloudBadge].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; mediaView.addSubview($0) }
        // back to front: the still picture, the playing video over it, the card's controls on top
        playerLayer.zPosition = 1
        for v in [playBadge, counter, prevButton, nextButton, badBadge, cloudBadge] as [NSView] { v.wantsLayer = true; v.layer?.zPosition = 2 }
        NSLayoutConstraint.activate([
            // bottom left: the page counter is at the top right (and next to the bottom right on a short media)
            cloudBadge.bottomAnchor.constraint(equalTo: mediaView.bottomAnchor, constant: -10),
            cloudBadge.leadingAnchor.constraint(equalTo: mediaView.leadingAnchor, constant: 10),
            cloudBadge.widthAnchor.constraint(equalToConstant: 22),
            cloudBadge.heightAnchor.constraint(equalToConstant: 22),
        ])

        author.font = .systemFont(ofSize: 13, weight: .semibold)
        author.lineBreakMode = .byTruncatingTail
        body.font = MacCardLayout.bodyFont
        // the whole text: the card is as tall as it needs
        body.maximumNumberOfLines = 0
        body.lineBreakMode = .byWordWrapping
        link.isBordered = false
        link.contentTintColor = .linkColor
        link.font = .systemFont(ofSize: 11)
        link.alignment = .left
        link.lineBreakMode = .byTruncatingMiddle
        link.target = self; link.action = #selector(openLink)
        tags.sideInset = 14
        tags.onTag = { [weak self] l in self?.onTag?(l) }
        tags.onFavorite = { [weak self] in self?.onFavorite?() }
        tags.onRecent = { [weak self] in self?.onRecent?() }
        tags.onAdd = { [weak self] v, r in if let self { self.onAddTag?(self, v, r) } }
        tags.menuForTag = { [weak self] t in self?.current.flatMap { it in self?.menuForTag?(t, it) } }
        tags.menuForFavorite = { [weak self] in self?.current.flatMap { it in self?.menuForFavorite?(it) } }
        // laid out by hand (`MacCardLayout`): the grid knows every card's height without laying it out
        [mediaView, author, body, link, tagScroll].forEach { $0.translatesAutoresizingMaskIntoConstraints = true; root.addSubview($0) }
        NSLayoutConstraint.activate([
            mediaImage.topAnchor.constraint(equalTo: mediaView.topAnchor), mediaImage.bottomAnchor.constraint(equalTo: mediaView.bottomAnchor),
            mediaImage.leadingAnchor.constraint(equalTo: mediaView.leadingAnchor), mediaImage.trailingAnchor.constraint(equalTo: mediaView.trailingAnchor),
            playBadge.centerXAnchor.constraint(equalTo: mediaView.centerXAnchor), playBadge.centerYAnchor.constraint(equalTo: mediaView.centerYAnchor),
            counter.topAnchor.constraint(equalTo: mediaView.topAnchor, constant: 10), counter.trailingAnchor.constraint(equalTo: mediaView.trailingAnchor, constant: -10),
            badBadge.topAnchor.constraint(equalTo: mediaView.topAnchor, constant: 10), badBadge.leadingAnchor.constraint(equalTo: mediaView.leadingAnchor, constant: 10),
            prevButton.leadingAnchor.constraint(equalTo: mediaView.leadingAnchor, constant: 8), prevButton.centerYAnchor.constraint(equalTo: mediaView.centerYAnchor),
            nextButton.trailingAnchor.constraint(equalTo: mediaView.trailingAnchor, constant: -8), nextButton.centerYAnchor.constraint(equalTo: mediaView.centerYAnchor),
        ])
        mediaView.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
        // Two-finger horizontal swipe over the media flips through a post's pages.
        mediaView.onSwipe = { [weak self] forward in
            guard let self, self.items.count > 1 else { return false }
            if forward { self.next() } else { self.prev() }
            return true
        }
    }

    /// The white part of the card under a layer of glass, its lower corners the card's (one per
    /// card, created once).
    private lazy var captionGlass: NSView? = {
        guard ProcessInfo.processInfo.environment["TL_NO_CARD_GLASS"] == nil else { return nil }
        let clip = NSView()
        clip.wantsLayer = true
        clip.layer?.cornerRadius = 18
        clip.layer?.cornerCurve = .continuous
        clip.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        clip.layer?.masksToBounds = true
        let g = NSGlassEffectView()
        g.cornerRadius = 0
        // past the clip's sides and bottom: the glass's own rim light would show there as a line
        g.frame = NSRect(x: -3, y: -3, width: 6, height: 6)
        g.autoresizingMask = [.width, .height]
        clip.addSubview(g)
        view.addSubview(clip, positioned: .above, relativeTo: mediaView)
        return clip
    }()

    override func viewDidLayout() {
        super.viewDidLayout()
        let b = view.bounds
        if baseWidth != b.width || base == nil { base = MacCardLayout(item: items.first, width: b.width); baseWidth = b.width }
        guard let base else { return }
        // the media takes what the card has above its caption: the grid says how tall the card is
        let l = base.withMedia(height: b.height - base.captionHeight)
        // AppKit's y runs upwards: every part placed from the top edge
        func top(_ r: CGRect) -> NSRect { NSRect(x: r.minX, y: b.height - r.maxY, width: r.width, height: r.height) }
        mediaView.frame = top(CGRect(x: 0, y: 0, width: b.width, height: l.mediaHeight))
        captionGlass?.frame = NSRect(x: 0, y: 0, width: b.width, height: b.height - l.mediaHeight)
        author.frame = l.author.map(top) ?? .zero
        body.frame = l.body.map(top) ?? .zero
        link.frame = l.link.map(top) ?? .zero
        tagScroll.frame = NSRect(x: 0, y: MacCardLayout.bottom, width: b.width, height: MacCardLayout.tagsHeight)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer.frame = mediaView.bounds
        fitVideo()
        view.effectiveAppearance.performAsCurrentDrawingAppearance { mediaView.layer?.backgroundColor = MacCardView.mediaFill.cgColor }
        CATransaction.commit()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        setInlinePlayer(nil)
        resumeImage = nil
        mediaImage.image = nil
        MacMediaLoader.shared.cancel(imageToken); imageToken = nil
        tagScroll.scrollToStart()
        // forget what was shown: a reused card must load its image again (refresh() keeps the
        // image only for a card that is still on screen)
        items = []
    }

    static let decodePixels: CGFloat = 900
    private var imageToken: MacMediaLoader.Token?

    /// The page the next `configure` opens on.
    var startPage = 0
    /// The card's parts at this width, with the first page's height (measuring text is slow, and
    /// this is laid out on every frame while the card changes height).
    private var base: MacCardLayout?
    private var baseWidth: CGFloat = 0
    /// All of the card but its media, at its width.
    var captionHeight: CGFloat { base?.captionHeight ?? 0 }

    func configure(_ items: [FeedItem]) {
        self.items = items
        tagScroll.scrollToStart()
        page = min(max(startPage, 0), max(items.count - 1, 0))
        base = nil
        view.needsLayout = true
        show()
    }

    /// Same media as shown: update tags, text and badges in place (no image reload; the page and
    /// an inline video keep going). Otherwise a full configure.
    #if DEBUG
    var debugHasImage: Bool { mediaImage.image != nil }
    #endif

    func refresh(_ items: [FeedItem]) {
        guard !items.isEmpty, items.map(\.mediaId) == self.items.map(\.mediaId) else { return configure(items) }
        let cameBack = current?.isOffloaded == true
        self.items = items
        base = nil
        view.needsLayout = true
        if cameBack, let it = current, !it.isOffloaded {
            // the original in place of its preview, once it is decoded
            MacMediaLoader.shared.cancel(imageToken)
            imageToken = MacMediaLoader.shared.load(it, maxPixel: Self.decodePixels) { [weak self] img in
                guard let self, let img, self.current?.mediaId == it.mediaId else { return }
                self.mediaImage.image = self.resumeImage ?? img
                self.imageToken = nil
            }
        }
        if let it = current { badBadge.isHidden = it.bad == nil; badBadge.stringValue = " \(it.badText ?? "") "; cloudBadge.isHidden = !it.isOffloaded }
        showCaption()
    }

    func showInlineStill(_ image: CGImage?) {
        guard let image else { return }
        let still = NSImage(cgImage: image, size: .zero)
        resumeImage = still
        mediaImage.image = still
        playBadge.isHidden = true
    }

    /// A video of the card's own shape covers its media area exactly. Fitted inside it, the part
    /// of a pixel the two differ by would show the still around the video, differently on each
    /// frame of a sidebar's movement. One of another shape (very long or wide) stays fitted.
    private func fitVideo() {
        let box = mediaView.bounds.size
        let size = playerLayer.player?.currentItem?.presentationSize ?? .zero
        let same = size.width > 0 && size.height > 0 && box.width > 0 && box.height > 0
            && abs((size.height / size.width) / (box.height / box.width) - 1) < 0.02
        let gravity: AVLayerVideoGravity = same ? .resizeAspectFill : .resizeAspect
        guard playerLayer.videoGravity != gravity else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        playerLayer.videoGravity = gravity
        CATransaction.commit()
    }

    func setInlinePlayer(_ player: AVPlayer?) {
        if let player {
            if let observation = attachInlineVideo(player, to: playerLayer) { inlineReadiness = observation }
            videoShape = player.currentItem?.observe(\.presentationSize, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.fitVideo() }
            }
        } else {
            inlineReadiness = nil
            videoShape = nil
            playerLayer.player = nil
        }
        playBadge.isHidden = current?.kind != .video || player != nil || resumeImage != nil
    }

    private func show() {
        guard let it = current else { return }
        resumeImage = nil
        setInlinePlayer(nil)
        MacMediaLoader.shared.cancel(imageToken)
        let id = it.mediaId
        badBadge.isHidden = it.bad == nil
        badBadge.stringValue = " \(it.badText ?? "") "
        cloudBadge.isHidden = !it.isOffloaded
        // a decoded picture is shown in the same frame; one decoded later fades in, instead of
        // popping onto an empty card
        let cached = MacMediaLoader.shared.isCached(it, maxPixel: Self.decodePixels)
        mediaImage.image = nil
        imageToken = MacMediaLoader.shared.load(it, maxPixel: Self.decodePixels) { [weak self] img in
            if img == nil { MacMediaLoader.shared.reportIfBroken(it) }
            guard let self, self.current?.mediaId == id else { return }
            if !cached {
                let fade = CATransition(); fade.type = .fade; fade.duration = 0.15
                self.mediaImage.layer?.add(fade, forKey: "fade")
            }
            self.mediaImage.image = self.resumeImage ?? img
            self.imageToken = nil
        }
        showCaption()
    }

    /// The words being searched for, highlighted in the fields that were searched.
    var highlight = SearchMarks.none { didSet { if highlight != oldValue { showCaption() } } }
    static let highlightAttrs: [NSAttributedString.Key: Any] = [.backgroundColor: NSColor.systemYellow.withAlphaComponent(0.45)]

    private func marked(_ text: String, _ terms: [String], font: NSFont?, color: NSColor) -> NSAttributedString {
        let a = NSMutableAttributedString(string: text, attributes: [.font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: color])
        SearchHighlight.apply(terms, to: a, Self.highlightAttrs)
        return a
    }

    /// Counter, page buttons, author, text, link and tags of the current media.
    private func showCaption() {
        guard let it = current else { return }
        let multi = items.count > 1
        counter.isHidden = !multi
        counter.stringValue = " \(page + 1)/\(items.count) "
        prevButton.isHidden = !multi || page == 0
        nextButton.isHidden = !multi || page == items.count - 1
        var a = it.authorName ?? ""
        if let sn = it.screenName { a += (a.isEmpty ? "" : "  ") + "@\(sn)" }
        if it.isLoose { a = "◌ " + (it.isAlbum ? L("card.album") : L("card.loose")) }
        author.attributedStringValue = marked(a, highlight.author, font: author.font, color: it.isLoose ? .systemIndigo : .labelColor)
        author.isHidden = a.isEmpty
        body.isSelectable = true   // the text can be selected and copied
        body.attributedStringValue = marked(it.text ?? "", highlight.text, font: body.font, color: body.textColor ?? .labelColor)
        body.isHidden = (it.text ?? "").isEmpty
        link.title = it.url ?? ""
        link.isHidden = it.url == nil
        tags.set(it.tags, favorite: it.isFavorite, recent: it.isRecent, highlight: highlight.tags)
        tagScroll.needsLayout = true
        view.needsLayout = true
    }

    /// Turns to a page without animation (a media shown from elsewhere).
    func show(page p: Int) {
        guard items.indices.contains(p), p != page else { return }
        page = p
        show()
        onPage?()
    }

    /// A short glow around the card: "this one".
    func flash() {
        guard let l = view.layer else { return }
        let ring = CALayer()
        ring.frame = view.bounds.insetBy(dx: 1.5, dy: 1.5)
        ring.cornerRadius = l.cornerRadius
        ring.cornerCurve = .continuous
        ring.borderWidth = 3
        ring.borderColor = NSColor.controlAccentColor.cgColor
        ring.zPosition = 50
        l.addSublayer(ring)
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1; a.toValue = 0
        a.beginTime = CACurrentMediaTime() + 0.9
        a.duration = 0.6
        a.fillMode = .forwards
        a.isRemovedOnCompletion = false
        ring.add(a, forKey: "fade")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { ring.removeFromSuperlayer() }
    }

    @objc private func prev() { if page > 0 { page -= 1; slide(forward: false); show(); onPage?() } else { bounce() } }
    @objc private func next() { if page < items.count - 1 { page += 1; slide(forward: true); show(); onPage?() } else { bounce() } }

    private func slide(forward: Bool) {
        let t = CATransition()
        t.type = .push
        t.subtype = forward ? .fromRight : .fromLeft
        t.duration = 0.22
        t.timingFunction = CAMediaTimingFunction(name: .easeOut)
        mediaView.layer?.add(t, forKey: "page")
    }

    /// At the first/last page: a small shake instead of nothing.
    private func bounce() {
        guard items.count > 1 else { return }
        let a = CAKeyframeAnimation(keyPath: "transform.translation.x")
        a.values = [0, -8, 6, -3, 0]
        a.duration = 0.25
        mediaImage.layer?.add(a, forKey: "bounce")
    }
    @objc private func clicked() { if let c = current { onOpen?(c) } }
    @objc private func openLink() { if let s = current?.url, let u = URL(string: s), ["http", "https"].contains(u.scheme?.lowercased()) { NSWorkspace.shared.open(u) } }

}

/// Where the parts of a Mac card go (the same numbers for the grid's heights and the card's
/// layout): media 4:5, then author, the whole text and the link — each only when the post has
/// it — then the tag row. As on iOS (`CardLayout`).
struct MacCardLayout {
    static let side: CGFloat = 14, captionTop: CGFloat = 10, gap: CGFloat = 5, authorHeight: CGFloat = 17, linkHeight: CGFloat = 16
    static let tagsGap: CGFloat = 8, tagsHeight: CGFloat = 20, bottom: CGFloat = 14
    static let bodyFont = NSFont.systemFont(ofSize: 13)

    private(set) var mediaHeight: CGFloat
    var author: CGRect?
    var body: CGRect?
    var link: CGRect?
    private(set) var height: CGFloat
    /// All of the card but its media.
    var captionHeight: CGFloat { height - mediaHeight }

    /// The same card with its media this tall.
    func withMedia(height h: CGFloat) -> MacCardLayout {
        var l = self
        let d = h - mediaHeight
        l.mediaHeight = h
        l.height += d
        l.author = author?.offsetBy(dx: 0, dy: d)
        l.body = body?.offsetBy(dx: 0, dy: d)
        l.link = link?.offsetBy(dx: 0, dy: d)
        return l
    }

    init(item it: FeedItem?, width w: CGFloat) {
        mediaHeight = (w * (it?.cardMediaRatio ?? FeedCard.mediaRatio)).rounded()
        var y = mediaHeight + Self.captionTop
        let inner = w - Self.side * 2
        var gap: CGFloat = 0
        if let it, it.isLoose || it.authorName != nil || it.screenName != nil {
            author = CGRect(x: Self.side, y: y, width: inner, height: Self.authorHeight)
            y += Self.authorHeight
            gap = Self.gap
        }
        if let text = it?.text, !text.isEmpty {
            y += gap
            let h = Self.textHeight(text, width: inner)
            body = CGRect(x: Self.side, y: y, width: inner, height: h)
            y += h
            gap = Self.gap
        }
        if it?.url != nil {
            y += gap
            link = CGRect(x: Self.side, y: y, width: inner, height: Self.linkHeight)
            y += Self.linkHeight
        }
        if author == nil && body == nil && link == nil { y = mediaHeight }
        height = ceil(y + Self.tagsGap + Self.tagsHeight + Self.bottom)
    }

    /// The text's height as the card's wrapping label lays it out (one label kept for measuring).
    private static let probe: NSTextField = {
        let f = NSTextField(wrappingLabelWithString: "")
        f.font = bodyFont
        f.maximumNumberOfLines = 0
        f.lineBreakMode = .byWordWrapping
        return f
    }()
    static func textHeight(_ text: String, width: CGFloat) -> CGFloat {
        probe.stringValue = text
        return ceil(probe.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 17)
    }
}

/// Media area of a card that turns two-finger horizontal trackpad swipes into page flips, while
/// vertical scrolling keeps scrolling the feed. One flip per gesture; momentum is ignored.
/// Which way a two-finger gesture goes, decided once per gesture from its first movement.
enum SwipeAxis {
    case horizontal, vertical
    /// Movement needed before deciding (pt), and how much more horizontal than vertical a
    /// gesture must be to page instead of scroll. Scrolling wins every doubtful case.
    static let decideAfter: CGFloat = 10
    static let ratio: CGFloat = 2
    /// nil = not enough movement yet.
    static func decide(dx: CGFloat, dy: CGFloat) -> SwipeAxis? {
        let (ax, ay) = (abs(dx), abs(dy))
        guard ax + ay >= decideAfter else { return nil }
        return ax >= ay * ratio ? .horizontal : .vertical
    }
}

/// The media area of a card. A two-finger gesture that starts on it is held back until it has
/// moved 10 pt; then it either pages (clearly sideways: twice as much horizontal as vertical
/// movement) or is handed to the feed in full, buffered events included, so a vertical scroll
/// never loses its start and never flips a page. A gesture that began elsewhere (the feed
/// scrolled the card under the pointer) always scrolls. Momentum after a page flip is swallowed.
final class SwipeMediaView: NSView {
    /// forward = next page. Returns false when there is nothing to flip (the event then scrolls the feed).
    var onSwipe: ((Bool) -> Bool)?
    private enum State { case idle, deciding, horizontal, vertical }
    private var state = State.idle
    private var buffer: [NSEvent] = []
    private var dx: CGFloat = 0, dy: CGFloat = 0
    private var accum: CGFloat = 0
    private var fired = false
    private var lastWasPage = false
    #if DEBUG
    /// Events handed on to the feed (self-test).
    static var forwarded = 0
    #endif
    private func forward(_ e: NSEvent) {
        #if DEBUG
        Self.forwarded += 1
        #endif
        super.scrollWheel(with: e)
    }

    override func scrollWheel(with e: NSEvent) {
        // Mouse wheels (no phases) always scroll the feed.
        guard e.hasPreciseScrollingDeltas, onSwipe != nil else { return forward(e) }
        if !e.momentumPhase.isEmpty { if lastWasPage { return }; return forward(e) }
        if e.phase == .mayBegin { return forward(e) }
        if e.phase == .began { state = .deciding; buffer = []; dx = 0; dy = 0; accum = 0; fired = false; lastWasPage = false }
        let ending = e.phase == .ended || e.phase == .cancelled
        switch state {
        case .idle, .vertical:
            forward(e)
        case .deciding:
            buffer.append(e)
            dx += e.scrollingDeltaX; dy += e.scrollingDeltaY
            if let axis = SwipeAxis.decide(dx: dx, dy: dy) {
                if axis == .horizontal { state = .horizontal; lastWasPage = true; page(by: dx, e); buffer = [] }
                else { state = .vertical; flush() }
            } else if ending { flush() }   // too small to mean anything: let the feed have it
        case .horizontal:
            page(by: e.scrollingDeltaX, e)
        }
        if ending { state = .idle; buffer = [] }
    }

    /// Hands the held-back events to the feed, in order.
    private func flush() {
        let held = buffer
        buffer = []
        for h in held { forward(h) }
    }

    private func page(by delta: CGFloat, _ e: NSEvent) {
        // finger direction: with natural scrolling the deltas already follow the fingers
        accum += e.isDirectionInvertedFromDevice ? delta : -delta
        if !fired, abs(accum) > 40 {
            fired = true
            // fingers moving left = next page (like Photos); nothing to flip → the feed scrolls
            if onSwipe?(accum < 0) == false { state = .vertical; lastWasPage = false }
        }
    }
}

/// A feed card: a lighter surface with a hairline edge, so cards stand apart from the feed
/// background in light and dark mode (the system control and window colors are nearly equal).
final class MacCardView: NSView {
    static func dynamic(light: CGFloat, dark: CGFloat) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: dark, alpha: 1) : NSColor(white: light, alpha: 1) }
    }
    /// 浏览's background: not quite white. Its cards are white, with no grey anywhere.
    static let feedBackground = dynamic(light: 0.975, dark: 0.07)
    static let fill = dynamic(light: 1.0, dark: 0.16)
    static let mediaFill = dynamic(light: 1.0, dark: 0.11)
    static let edge = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.10) : .clear }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        // a very faint ring around the card; the media clip themselves to its corners
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.08
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -1)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 18, cornerHeight: 18, transform: nil)
    }
    override var wantsUpdateLayer: Bool { true }
    // resolved here, so a light/dark switch recolors cards (a cgColor set once would not)
    override func updateLayer() {
        layer?.backgroundColor = Self.fill.cgColor
        layer?.borderColor = Self.edge.cgColor
    }
}

/// A one-line row that scrolls sideways (trackpad, or Shift + mouse wheel) when its content is
/// wider than the row. Vertical scrolling passes through to the feed, so the row never traps it.
final class MacHScroll: NSScrollView {
    let strip = TagStripView()
    private var passing = false

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        hasHorizontalScroller = false
        hasVerticalScroller = false
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .allowed
        documentView = strip
        strip.onResize = { [weak self] in self?.tile() }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The strip is as wide as its pills (sized by hand: no constraints to solve while scrolling).
    override func tile() {
        super.tile()
        let f = NSRect(x: 0, y: 0, width: max(strip.contentWidth, contentView.bounds.width), height: contentView.bounds.height)
        if strip.frame != f { strip.frame = f }
    }

    func scrollToStart() {
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }

    override func scrollWheel(with e: NSEvent) {
        // decide once per gesture (and per wheel click): mostly vertical → the feed scrolls
        if e.phase == .began || e.phase == .mayBegin || (e.phase.isEmpty && e.momentumPhase.isEmpty) {
            passing = abs(e.scrollingDeltaY) >= abs(e.scrollingDeltaX) || strip.frame.width <= contentView.bounds.width + 0.5
        }
        if passing { (superview?.enclosingScrollView ?? nextResponder)?.scrollWheel(with: e); return }
        // moved by hand: a scroll view without a horizontal scroller ignores sideways scrolling
        let maxX = max(0, strip.frame.width - contentView.bounds.width)
        let dx = e.hasPreciseScrollingDeltas ? e.scrollingDeltaX : e.scrollingDeltaX * 10
        let x = min(maxX, max(0, contentView.bounds.origin.x - dx))
        contentView.scroll(to: NSPoint(x: x, y: 0))
        reflectScrolledClipView(contentView)
    }
}

/// The tags of a card, drawn as pills by one view: no subviews, layers or constraints, so a card
/// coming on screen costs a few text measurements instead of a dozen buttons to lay out (that
/// was most of the time per frame while scrolling fast). Click a pill to search for the tag,
/// right-click for its menu, "+" to add a tag.
final class TagStripView: NSView, NSViewToolTipOwner {
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        pills.first { $0.rect.contains(point) }.flatMap(Self.tip) ?? ""
    }

    var onTag: ((String) -> Void)?
    var onFavorite: (() -> Void)?
    var onRecent: (() -> Void)?
    var onAdd: ((NSView, NSRect) -> Void)?
    var menuForTag: ((TagView) -> NSMenu?)?
    var menuForFavorite: (() -> NSMenu?)?
    var onResize: (() -> Void)?
    /// Room before the first and after the last pill (the card's margin).
    var sideInset: CGFloat = 0

    private enum Kind { case favorite, recent, tag(TagView), add }
    private struct Pill { let kind: Kind; let text: NSAttributedString?; var rect: NSRect }
    private var pills: [Pill] = []
    private(set) var contentWidth: CGFloat = 0
    var count: Int { pills.count }
    /// A pill: a neutral rounded box with a hairline edge, a dot in the tag's colour (as Finder's
    /// tags), then the name in the text colour.
    private static let height: CGFloat = 20, gap: CGFloat = 5, pad: CGFloat = 7, dot: CGFloat = 6, star: CGFloat = 10, dotGap: CGFloat = 5
    private static let font = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let starImage: NSImage = NSImage(systemSymbolName: "star.fill", accessibilityDescription: L("card.favoritePill"))?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold).applying(.init(paletteColors: [MacPlayerView.starGold]))) ?? NSImage()

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func set(_ tags: [TagView], favorite: Bool = false, recent: Bool, highlight: [String] = []) {
        var list: [Pill] = []
        if favorite { list.append(Pill(kind: .favorite, text: NSAttributedString(string: L("card.favoritePill"), attributes: [.font: Self.font, .foregroundColor: NSColor.labelColor]), rect: .zero)) }
        if recent { list.append(Pill(kind: .recent, text: NSAttributedString(string: L("card.recentPill"), attributes: [.font: Self.font, .foregroundColor: NSColor.labelColor]), rect: .zero)) }
        for t in tags {
            let text = NSMutableAttributedString(string: t.label, attributes: [.font: Self.font, .foregroundColor: NSColor.labelColor])
            SearchHighlight.apply(highlight, to: text, FeedCard.highlightAttrs)
            list.append(Pill(kind: .tag(t), text: text, rect: .zero))
        }
        list.append(Pill(kind: .add, text: nil, rect: .zero))
        var x: CGFloat = sideInset
        for i in list.indices {
            let lead: CGFloat
            if case .favorite = list[i].kind { lead = Self.star } else { lead = Self.dot }
            let w = list[i].text.map { ceil($0.size().width) + Self.pad * 2 + lead + Self.dotGap - 1 } ?? Self.height
            list[i].rect = NSRect(x: x, y: 0, width: w, height: Self.height)
            x += w + Self.gap
        }
        pills = list
        contentWidth = max(0, x - Self.gap + sideInset)
        // The strip itself owns its tooltips: AppKit does not retain a tooltip's owner, and a
        // temporary string as owner was freed before the tooltip showed (a crash).
        removeAllToolTips()
        for p in pills where Self.tip(for: p) != nil { addToolTip(p.rect, owner: self, userData: nil) }
        needsDisplay = true
        onResize?()
    }

    private static func tip(for p: Pill) -> String? {
        switch p.kind {
        case .tag(let t) where !t.models.isEmpty: return L("format.labelValue", "AI", t.models.map { ModelStore.shared.displayName($0) }.joined(separator: L("list.separator")))
        case .favorite: return L("place.favorites")
        case .recent: return L("card.recent.tip")
        case .add: return L("card.addTag")
        default: return nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        for p in pills where p.rect.intersects(dirtyRect) {
            let box = NSBezierPath(roundedRect: p.rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            box.fill()
            NSColor.labelColor.withAlphaComponent(0.12).setStroke()
            box.lineWidth = 1
            box.stroke()
            if let text = p.text {
                let lead: CGFloat
                if case .favorite = p.kind {
                    lead = Self.star
                    let z = Self.starImage.size
                    Self.starImage.draw(in: NSRect(x: p.rect.minX + Self.pad + (Self.star - z.width) / 2, y: p.rect.midY - z.height / 2, width: z.width, height: z.height))
                } else {
                    lead = Self.dot
                    let dotColor: NSColor
                    switch p.kind {
                    case .recent: dotColor = .systemOrange
                    case .tag(let t): dotColor = NSColor.tagColor(t)
                    case .favorite, .add: dotColor = .clear
                    }
                    dotColor.setFill()
                    NSBezierPath(ovalIn: NSRect(x: p.rect.minX + Self.pad, y: p.rect.midY - Self.dot / 2, width: Self.dot, height: Self.dot)).fill()
                }
                let size = text.size()
                text.draw(at: NSPoint(x: p.rect.minX + Self.pad + lead + Self.dotGap, y: p.rect.midY - size.height / 2))
            } else {
                let z = Self.plus.size
                Self.plus.draw(in: NSRect(x: p.rect.midX - z.width / 2, y: p.rect.midY - z.height / 2, width: z.width, height: z.height))
            }
        }
    }

    /// "+" in the secondary label color (a palette color resolves when drawn, so it follows light/dark mode).
    private static let plus: NSImage = NSImage(systemSymbolName: "plus", accessibilityDescription: L("card.addTag"))?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .bold).applying(.init(paletteColors: [.secondaryLabelColor]))) ?? NSImage()

    private func pill(at event: NSEvent) -> Pill? {
        let p = convert(event.locationInWindow, from: nil)
        return pills.first { $0.rect.contains(p) }
    }

    // a click on a pill is a click on it; elsewhere it is the card's
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        return pills.contains { $0.rect.contains(p) } ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard let p = pill(at: event) else { return }
        switch p.kind {
        case .favorite: onFavorite?()
        case .recent: onRecent?()
        case .tag(let t): onTag?(t.label)
        case .add: onAdd?(self, p.rect)
        }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        switch pill(at: event)?.kind {
        case .tag(let t): return menuForTag?(t)
        case .favorite: return menuForFavorite?()
        default: return nil
        }
    }

    // VoiceOver: each pill is a button
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? {
        pills.map { p in
            let e = NSAccessibilityElement()
            e.setAccessibilityParent(self)
            e.setAccessibilityRole(.button)
            e.setAccessibilityFrameInParentSpace(p.rect)
            switch p.kind {
            case .favorite: e.setAccessibilityLabel(L("card.favoritePill")); e.setAccessibilityIdentifier("favoriteBadge")
            case .recent: e.setAccessibilityLabel(L("place.recent")); e.setAccessibilityIdentifier("recentBadge")
            case .tag(let t): e.setAccessibilityLabel(t.label); e.setAccessibilityIdentifier(t.label)
            case .add: e.setAccessibilityLabel(L("card.addTag")); e.setAccessibilityIdentifier("addTag")
            }
            return e
        }
    }
}

/// Shows a picture as its layer's contents, scaled by the GPU. An NSImageView redraws (and
/// rescales) its image on the main thread whenever a card appears, which during a fast scroll
/// took more time per frame than everything else together.
final class ImageLayerView: NSView {
    var image: NSImage? {
        didSet { layer?.contents = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
    }
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
}
