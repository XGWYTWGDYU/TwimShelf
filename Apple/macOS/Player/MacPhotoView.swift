import AppKit
import AVFoundation
import AVKit
import Combine
import SwiftUI

/// The media viewer inside the main window, the same from 浏览 and from a grid: ← → (or the arrow
/// buttons, or a sideways two-finger swipe) go through every photo and video of the list it was
/// opened from; double-click or pinch zooms; Esc or the button at the top left closes; the share
/// button and ⌘C hand the current file to other apps; T opens the tags beside the media.
///
/// The pages lie side by side in a strip (the current one and both neighbours, loaded ahead): a
/// swipe moves the strip with the fingers, so the next photo comes in beside this one, and on
/// release the strip settles on the nearest page, carried on by the swipe's speed. The motion is
/// driven frame by frame (a display link), so a new swipe can catch a page mid-way. At the bottom
/// left, the post's author and text (`PostCaptionView`) under where the media is among its post's;
/// a video has its bar at the bottom (`MacVideoBar`). While one plays and the mouse rests, all of
/// this goes.
final class MacPhotoView: NSView {
    var onClose: (() -> Void)?
    var items: [FeedItem]
    private var videoPositions: [Int: CMTime] = [:]
    private let videoPosition: ((FeedItem) -> CMTime)?
    private let saveVideoPosition: ((FeedItem, CMTime) -> Void)?
    private(set) var index: Int
    let strip = NSView()
    private var pages: [Int: MacViewerPage] = [:]
    /// How far the strip is moved from the current page (pt; negative = towards the next).
    var offset: CGFloat = 0
    private static let gap: CGFloat = 40
    /// Tags, favorite and share: one glass capsule at the top right.
    private let buttons = NSView()
    private let tagButton = NSButton()
    private let favorite = NSButton()
    private let share = NSButton()
    private let prev = ViewerRoundButton(diameter: 40)
    private let next = ViewerRoundButton(diameter: 40)
    /// The way back, at the top left.
    private let back = NSButton()
    private let offloadBanner = NSVisualEffectView()
    private let offloadIcon = NSImageView()
    private let offloadLabel = NSTextField(labelWithString: "")
    private let offloadProgress = NSProgressIndicator()
    private let offloadRetry = NSButton(title: L("offload.retry"), target: nil, action: nil)
    private var offloadRetryAction: (() -> Void)?
    private var bannerTop: NSLayoutConstraint!
    private let caption = CaptionHostView(rootView: PostCaptionView(item: nil))
    /// The video's bar.
    private var bar: NSHostingView<MacVideoBar>?
    private var barWidth: NSLayoutConstraint?
    private var watching: Set<AnyCancellable> = []

    /// The tags beside the media, while they are open (closed whenever the viewer opens).
    private(set) var tags: ViewerTagsModel?
    private var tagsHost: NSHostingView<ViewerTagsView>?
    /// They stand on the app's own colour, there from the first frame (SwiftUI draws a moment
    /// later: the black of the viewer showed through until then).
    let panelSurface = MacOpaqueView(color: .windowBackgroundColor)
    private var panelWidth: NSLayoutConstraint!
    private var panelEdge: NSLayoutConstraint!
    private var mediaEdge: NSLayoutConstraint!
    /// The menu of a tag, as on a card.
    var tagMenu: ((TagView, FeedItem, ViewerTagsModel) -> NSMenu?)?
    /// What the tags take of the viewer's width now (they slide in and out).
    private var panelRoom: CGFloat = 0
    private var panelMotion: (from: CGFloat, to: CGFloat, start: CFTimeInterval)?
    private var panelLink: CADisplayLink?
    /// What the window's sidebar takes: it stays while a media is open, and one that is near goes on under it.
    private var sideRoom: CGFloat = 0
    private var backHeight: NSLayoutConstraint!
    /// The way back: beside the sidebar it is level with the window's buttons, where a page's bar has
    /// it; without one those buttons are there, and it stands below the title bar.
    private var backTop: CGFloat { let bar = safeAreaInsets.top; return sideRoom > 0 && bar >= 40 ? ((bar - 40) / 2).rounded() : bar + 12 }
    private var clear: NSEdgeInsets { NSEdgeInsets(top: 0, left: sideRoom, bottom: 0, right: 0) }
    /// The pages' width: all but the tags.
    private var pageWidth: CGFloat { max(0, bounds.width - panelRoom) }
    /// Behind it all: black where the media is, the window's own colour under the sidebar (its glass
    /// would be grey over black).
    private let backdrop = NSView()
    private let ground = MacOpaqueView(color: .windowBackgroundColor), dark = MacOpaqueView(color: .black)
    /// The black part, in the viewer.
    var darkRect: NSRect { NSRect(x: sideRoom, y: 0, width: max(0, bounds.width - sideRoom), height: bounds.height) }
    /// Where the media and its controls are: the viewer less the sidebar and the tags.
    private let mediaGuide = NSLayoutGuide()
    private var appearanceObservation: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []

    /// The feed card's player of the opened video (one player for both), and where it goes back.
    private var lentPlayer: AVPlayer?
    private let lentIndex: Int
    private let giveBack: ((AVPlayer) -> Void)?

    init(items: [FeedItem], index: Int, player: AVPlayer? = nil, giveBack: ((AVPlayer) -> Void)? = nil,
         videoPosition: ((FeedItem) -> CMTime)? = nil, saveVideoPosition: ((FeedItem, CMTime) -> Void)? = nil) {
        lentPlayer = player
        lentIndex = index
        self.giveBack = giveBack
        self.videoPosition = videoPosition
        self.saveVideoPosition = saveVideoPosition
        self.items = items
        self.index = max(0, min(index, items.count - 1))
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityIdentifier("photoViewer")
        strip.wantsLayer = true
        strip.layer?.masksToBounds = true
        backdrop.wantsLayer = true
        for v in [ground, dark] { backdrop.addSubview(v) }
        addSubview(backdrop)
        addSubview(strip)
        func style(_ b: NSButton, _ sym: String, _ label: String, _ id: String, _ sel: Selector, size: CGFloat = 14) {
            b.isBordered = false
            b.imagePosition = .imageOnly
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: label)
            b.symbolConfiguration = .init(pointSize: size, weight: .semibold)
            b.contentTintColor = .white
            b.toolTip = label
            b.target = self
            b.action = sel
            b.setAccessibilityIdentifier(id)
        }
        styleBack()
        style(tagButton, "tag", L("viewer.tags.tip"), "photoTags", #selector(toggleTags))
        style(favorite, "star", L("common.favorite"), "photoFavorite", #selector(toggleFavorite))
        style(share, "square.and.arrow.up", L("viewer.share.mac"), "photoShare", #selector(shareTapped))
        style(prev, "chevron.left", L("viewer.previous.mac"), "photoPrev", #selector(goPrev), size: 16)
        style(next, "chevron.right", L("viewer.next.mac"), "photoNext", #selector(goNext), size: 16)

        buttons.wantsLayer = true
        let glass = NSGlassEffectView()
        glass.cornerRadius = 20
        glass.translatesAutoresizingMaskIntoConstraints = false
        buttons.addSubview(glass)
        let row = NSStackView(views: [tagButton, favorite, share])
        row.spacing = 6
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        buttons.addSubview(row)
        for b in [tagButton, favorite, share] {
            b.widthAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
            b.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: buttons.topAnchor), glass.bottomAnchor.constraint(equalTo: buttons.bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: buttons.leadingAnchor), glass.trailingAnchor.constraint(equalTo: buttons.trailingAnchor),
            row.leadingAnchor.constraint(equalTo: buttons.leadingAnchor, constant: 8), row.trailingAnchor.constraint(equalTo: buttons.trailingAnchor, constant: -8),
            row.topAnchor.constraint(equalTo: buttons.topAnchor, constant: 4), row.bottomAnchor.constraint(equalTo: buttons.bottomAnchor, constant: -4),
        ])

        offloadBanner.material = .hudWindow
        offloadBanner.blendingMode = .withinWindow
        offloadBanner.state = .active
        offloadBanner.wantsLayer = true
        offloadBanner.layer?.cornerRadius = 16
        offloadBanner.layer?.masksToBounds = true
        offloadBanner.isHidden = true
        offloadIcon.image = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: nil)
        offloadIcon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        offloadIcon.contentTintColor = .white
        offloadLabel.font = .systemFont(ofSize: 13, weight: .medium)
        offloadLabel.textColor = .white
        offloadLabel.maximumNumberOfLines = 2
        // in a narrow window the words wrap (two lines) rather than push the banner wider
        offloadLabel.cell?.wraps = true
        offloadLabel.lineBreakMode = .byWordWrapping
        offloadLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        offloadProgress.style = .bar
        offloadProgress.isIndeterminate = false
        offloadProgress.minValue = 0
        offloadProgress.maxValue = 1
        offloadProgress.isHidden = true
        offloadProgress.translatesAutoresizingMaskIntoConstraints = false
        offloadRetry.bezelStyle = .rounded
        offloadRetry.controlSize = .small
        offloadRetry.target = self
        offloadRetry.action = #selector(offloadRetryTapped)
        offloadRetry.isHidden = true
        let offloadRow = NSStackView(views: [offloadIcon, offloadLabel, offloadProgress, offloadRetry])
        offloadRow.orientation = .horizontal
        offloadRow.alignment = .centerY
        offloadRow.spacing = 8
        offloadRow.translatesAutoresizingMaskIntoConstraints = false
        offloadBanner.addSubview(offloadRow)

        caption.setAccessibilityIdentifier("postCaptionHost")
        // Sized by its constraints only (it fills the viewer). With the default options the
        // SwiftUI content's size becomes required constraints: a loose media shows no caption,
        // its content is then 0 wide at most, and AppKit shrank the whole window to 0 to obey.
        caption.sizingOptions = []
        panelSurface.isHidden = true
        [caption, buttons, prev, next, back, offloadBanner, panelSurface].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        addLayoutGuide(mediaGuide)
        mediaEdge = mediaGuide.trailingAnchor.constraint(equalTo: trailingAnchor)
        panelEdge = panelSurface.leadingAnchor.constraint(equalTo: trailingAnchor)
        panelWidth = panelSurface.widthAnchor.constraint(equalToConstant: 300)
        backHeight = back.topAnchor.constraint(equalTo: topAnchor, constant: 12)
        bannerTop = offloadBanner.topAnchor.constraint(equalTo: topAnchor, constant: 14)
        NSLayoutConstraint.activate([
            panelSurface.topAnchor.constraint(equalTo: topAnchor), panelSurface.bottomAnchor.constraint(equalTo: bottomAnchor), panelEdge, panelWidth,
            mediaGuide.topAnchor.constraint(equalTo: topAnchor), mediaGuide.bottomAnchor.constraint(equalTo: bottomAnchor),
            mediaGuide.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor), mediaEdge,
            caption.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor), caption.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor),
            caption.topAnchor.constraint(equalTo: topAnchor), caption.bottomAnchor.constraint(equalTo: bottomAnchor),
            // (see `backTop`)
            backHeight, back.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor, constant: 20),
            buttons.centerYAnchor.constraint(equalTo: back.centerYAnchor), buttons.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor, constant: -20),
            { let c = offloadBanner.centerXAnchor.constraint(equalTo: mediaGuide.centerXAnchor); c.priority = .defaultHigh; return c }(),
            offloadBanner.leadingAnchor.constraint(greaterThanOrEqualTo: mediaGuide.leadingAnchor, constant: 20),
            offloadBanner.trailingAnchor.constraint(lessThanOrEqualTo: mediaGuide.trailingAnchor, constant: -20), bannerTop,
            offloadRow.topAnchor.constraint(equalTo: offloadBanner.topAnchor, constant: 8),
            offloadRow.bottomAnchor.constraint(equalTo: offloadBanner.bottomAnchor, constant: -8),
            offloadRow.leadingAnchor.constraint(equalTo: offloadBanner.leadingAnchor, constant: 14),
            offloadRow.trailingAnchor.constraint(equalTo: offloadBanner.trailingAnchor, constant: -14),
            offloadProgress.widthAnchor.constraint(equalToConstant: 96),
            prev.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor, constant: 20), prev.centerYAnchor.constraint(equalTo: centerYAnchor),
            next.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor, constant: -20), next.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        // the tags are the app's (light or dark as the app is), not the viewer's black: from the
        // start, or their first frame would be dark
        for v in [panelSurface, ground] { v.appearance = NSApp.effectiveAppearance }
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] app, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                for v in [self.panelSurface, self.ground, self.bar].compactMap({ $0 as NSView? }) { v.appearance = app.effectiveAppearance }
            }
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        observers = [
            // tags added elsewhere (the AI, another device) count here too
            NotificationCenter.default.addObserver(forName: .libraryChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.readTags() }
            },
            // a menu was open (the speeds): the time the mouse rests starts again
            NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.wake() }
            },
        ]
        paint()
        preparePages()
        activatePage()
        updateChrome()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The way back: a chevron on a glass button.
    private func styleBack() {
        back.bezelStyle = .glass
        back.controlSize = .large
        back.image = NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: L("viewer.close.mac"))
        back.imagePosition = .imageOnly
        back.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        back.toolTip = L("viewer.close.mac")
        back.setAccessibilityIdentifier("photoClose")
        back.target = self
        back.action = #selector(closeTapped)
        back.widthAnchor.constraint(equalToConstant: 40).isActive = true
        back.heightAnchor.constraint(equalToConstant: 40).isActive = true
    }

    private func updateButtons() {
        let fav = current.isFavorite, label = fav ? L("common.unfavorite") : L("common.favorite")
        favorite.image = NSImage(systemSymbolName: fav ? "star.fill" : "star", accessibilityDescription: label)
        favorite.contentTintColor = fav ? MacPlayerView.starGold : .white
        favorite.toolTip = label
        let n = current.tags.count, open = tags != nil
        tagButton.image = NSImage(systemSymbolName: open ? "tag.fill" : "tag", accessibilityDescription: L("viewer.tags"))
        tagButton.imagePosition = n > 0 ? .imageLeading : .imageOnly
        tagButton.attributedTitle = NSAttributedString(string: n > 0 ? " \(n)" : "", attributes: [
            .foregroundColor: NSColor.white, .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)])
        tagButton.setAccessibilityLabel(L("format.labelValue", L("viewer.tags"), "\(n)"))
    }

    // MARK: The controls, there and gone

    /// While a transition or a pull has the picture in the air, there are no controls.
    private var undressed = false
    /// A video plays and the mouse has not moved for a while.
    private var resting = false
    private var idle: Timer?
    private var textOpen = false
    private var lastMouse = NSPoint.zero
    private var chrome: [NSView] { [caption, buttons, prev, next, back, offloadBanner] + [bar].compactMap { $0 } }

    /// How visible one of them is: none at rest; the text and the bar also go with their page.
    private func level(of v: NSView) -> CGFloat {
        if undressed || (resting && v !== offloadBanner) { return 0 }
        let towards = index + (offset < 0 ? 1 : -1)
        guard offset != 0, items.indices.contains(towards) else { return 1 }
        let gone = max(0, 1 - abs(offset) / max(1, stride * 0.4))
        // the text belongs to the post: it fades with the fingers towards another post's media (and
        // the new one fades in once that page settles), as the bar does towards a photo
        if v === caption, items[towards].postId != current.postId { return gone }
        if v === bar, items[towards].kind != .video { return gone }
        return 1
    }
    private func showChrome(over duration: Double) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            for v in chrome { v.animator().alphaValue = level(of: v) }
        }
    }
    func prepareChromeFadeIn() { undressed = true; chrome.forEach { $0.alphaValue = 0 } }
    func fadeInChrome() { undressed = false; showChrome(over: 0.22); wake() }
    /// The buttons, the text and the tags beside the media.
    func dress(_ on: Bool) {
        undressed = !on
        showChrome(over: 0.18)
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; panelSurface.animator().alphaValue = on ? 1 : 0 }
        if on { wake() }
    }

    private var controlsStay: Bool {
        let video = page?.player?.playback
        return NSWorkspace.shared.isVoiceOverEnabled
            || ViewerRules.controlsStay(videoPlaying: video?.playing == true, scrubbing: video?.scrubbing == true, tagsOpen: tags != nil, textOpen: textOpen)
    }

    /// Something happened: the controls are there, and go once the mouse has rested over a playing video.
    func wake() {
        idle?.invalidate()
        idle = nil
        if resting { resting = false; showChrome(over: 0.15) }
        guard !controlsStay else { return }
        idle = Timer.scheduledTimer(withTimeInterval: ViewerRules.restAfter, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.controlsStay, !self.undressed, self.window != nil else { return }
                self.resting = true
                self.showChrome(over: 0.3)
                if self.window?.isKeyWindow == true, self.bounds.contains(self.convert(self.window!.mouseLocationOutsideOfEventStream, from: nil)) { NSCursor.setHiddenUntilMouseMoves(true) }
            }
        }
    }
    override func mouseMoved(with event: NSEvent) {
        // (one is also sent when a view under a still mouse changes)
        guard event.locationInWindow != lastMouse else { return }
        lastMouse = event.locationInWindow
        wake()
    }

    override func hitTest(_ p: NSPoint) -> NSView? {
        if leaving { return nil }
        let hit = super.hitTest(p)
        // a control that is not to be seen is not to be clicked either: the click is the media's
        if resting, let hit, chrome.contains(where: { hit.isDescendant(of: $0) }) { return page?.player ?? self }
        return hit
    }

    @objc private func offloadRetryTapped() {
        offloadRetryAction?()
    }

    private func updateOffloadBanner(for pageIndex: Int, state: MacOffloadBannerState?) {
        guard pageIndex == index else { return }
        guard let state, let text = state.text, !text.isEmpty else {
            offloadRetryAction = nil
            offloadBanner.isHidden = true
            return
        }
        offloadLabel.stringValue = text
        if let p = state.progress {
            offloadProgress.doubleValue = max(0.05, p)
            offloadProgress.isHidden = false
        } else {
            offloadProgress.isHidden = true
        }
        offloadRetryAction = state.retry
        offloadRetry.isHidden = state.retry == nil
        offloadBanner.isHidden = false
    }

    var current: FeedItem { items[index] }
    var page: MacViewerPage? { pages[index] }
    var stride: CGFloat { pageWidth + Self.gap }
    /// The media's part of the viewer (the sidebar and the tags take the rest).
    private var mediaWidth: CGFloat { max(0, pageWidth - sideRoom) }

    var mediaFrame: CGRect {
        guard let page else { return bounds }
        let item = current
        let size = item.width > 0 && item.height > 0 ? CGSize(width: item.width, height: item.height) : bounds.size
        return page.mediaFrame(in: self, size: size)
    }

    var currentPhotoImage: NSImage? {
        guard page?.player == nil else { return nil }
        return page?.currentImage
    }

    func showTransitionPoster(_ image: NSImage) {
        page?.showTransitionPoster(image)
    }

    func transitionVideoLayer(opening: Bool) -> AVPlayerLayer? {
        page?.player?.transitionVideoLayer(opening: opening)
    }

    /// `turnedTo`: reached by moving between pages. Only the media the viewer opened on goes on
    /// from where its card was; one turned to starts from its beginning (seeking a new player
    /// would show its first frame before jumping to the remembered place).
    private func activatePage(turnedTo: Bool = false) {
        let time = turnedTo ? .zero : (videoPositions[index] ?? videoPosition?(current) ?? .zero)
        if turnedTo, index == lentIndex { lentPlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) }
        page?.activate(videoStart: time, player: index == lentIndex ? lentPlayer : nil)
        attachBar()
        wake()
    }

    /// The bar of the video on screen (none over a photo).
    private func attachBar() {
        watching.removeAll()
        guard let p = page?.player else {
            bar?.removeFromSuperview()
            bar = nil
            return
        }
        p.onTouched = { [weak self] in self?.wake() }
        p.playback.$playing.removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.wake() }.store(in: &watching)
        p.playback.$scrubbing.removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.wake() }.store(in: &watching)
        if let bar { bar.rootView = MacVideoBar(video: p.playback); return }
        let b = NSHostingView(rootView: MacVideoBar(video: p.playback))
        b.sizingOptions = []
        // its glass is the app's, light in a light app (the viewer's other glass is always dark)
        b.appearance = NSApp.effectiveAppearance
        b.translatesAutoresizingMaskIntoConstraints = false
        addSubview(b, positioned: .above, relativeTo: caption)
        let w = b.widthAnchor.constraint(equalToConstant: ViewerRules.barWidth(media: mediaWidth))
        NSLayoutConstraint.activate([w, b.heightAnchor.constraint(equalToConstant: MacVideoBar.grown),
                                     b.centerXAnchor.constraint(equalTo: mediaGuide.centerXAnchor), b.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.barBottom)])
        barWidth = w
        bar = b
        b.alphaValue = 0
        showChrome(over: 0.2)
    }
    private static let barBottom: CGFloat = 20

    private func rememberCurrentVideo() {
        guard let player = page?.player else { return }
        let time = player.playbackPosition
        videoPositions[index] = time
        if !player.isLent { saveVideoPosition?(current, time) }
    }

    // MARK: Pages

    /// The current page and its neighbours exist (made ahead, so a swipe shows them loaded);
    /// pages further away go.
    private func preparePages() {
        let want = Set((index - 1)...(index + 1)).filter { items.indices.contains($0) }
        for (i, p) in pages where !want.contains(i) { p.teardown(); p.removeFromSuperview(); pages[i] = nil }
        for i in want.sorted() where pages[i] == nil {
            let p = MacViewerPage(item: items[i])
            p.onSwipe = { [weak self] e in self?.swipe(e) ?? false }
            p.onOffloadStatus = { [weak self] st in self?.updateOffloadBanner(for: i, state: st) }
            strip.addSubview(p)
            pages[i] = p
        }
        layoutPages()
    }

    func layoutPages() {
        let b = NSRect(x: 0, y: 0, width: pageWidth, height: bounds.height)
        if strip.frame != b { strip.frame = b }
        backdrop.frame = bounds
        ground.frame = bounds
        dark.frame = darkRect
        for (i, p) in pages {
            let f = NSRect(x: CGFloat(i - index) * stride + offset, y: 0, width: b.width, height: b.height)
            p.clear = clear
            if p.frame != f { p.frame = f }
        }
        // (the others keep still, and only fade)
        if offset != 0 || caption.alphaValue < 1, !resting, !undressed {
            for v in [caption, bar].compactMap({ $0 }) { v.alphaValue = level(of: v) }
        }
    }

    override func layout() {
        updateRoom()
        super.layout()
        layoutPages()
        let room = CGSize(width: mediaWidth, height: bounds.height)
        guard room != textRoom else { return }
        textRoom = room
        barWidth?.constant = ViewerRules.barWidth(media: mediaWidth)
        setCaption()
    }
    /// What the text and the bar were last placed in.
    private var textRoom = CGSize.zero

    /// The strip settled one page further (or back): that page is the current one now.
    func commit(_ delta: Int) {
        guard delta != 0, items.indices.contains(index + delta) else { offset = 0; layoutPages(); return }
        turn(to: index + delta, offset: offset + CGFloat(delta) * stride)
    }

    /// To another media of the post at once (its square or dot): no sliding.
    private func jump(to i: Int) {
        guard ViewerRules.canTurnPages(tagsOpen: tags != nil) else { return }
        finishMotion()
        guard items.indices.contains(i), i != index else { return }
        turn(to: i, offset: 0)
    }

    private func turn(to i: Int, offset o: CGFloat) {
        rememberCurrentVideo()
        page?.deactivate()
        index = i
        offset = o
        updateOffloadBanner(for: index, state: nil)
        preparePages()
        activatePage(turnedTo: true)
        updateChrome()
        window?.makeFirstResponder(self)
    }

    private var heldMediaId: String?
    private func holdMedia(_ id: String?) {
        guard heldMediaId != id else { return }
        if let prev = heldMediaId { Core.mediaHold(prev, held: false) }
        heldMediaId = id
        if let id {
            Core.mediaHold(id, held: true)
            Core.mediaUsed(id)
        }
    }
    deinit {
        if let prev = heldMediaId { Core.mediaHold(prev, held: false) }
    }

    /// Arrows, buttons and text for the current page.
    private func updateChrome() {
        holdMedia(current.mediaId)
        let turns = items.count > 1 && ViewerRules.canTurnPages(tagsOpen: tags != nil)
        prev.isHidden = !turns || index == 0
        next.isHidden = !turns || index == items.count - 1
        updateButtons()
        setCaption()
    }

    /// The media of the current post around it.
    private var postRange: ClosedRange<Int> {
        let post = current.postId
        var lo = index, hi = index
        guard !post.isEmpty else { return lo...hi }
        while lo > 0, items[lo - 1].postId == post { lo -= 1 }
        while hi < items.count - 1, items[hi + 1].postId == post { hi += 1 }
        return lo...hi
    }

    /// Where the media is among its post's (not while the tags are open: nothing is turned then).
    private func mediaStrip() -> AnyView? {
        guard ViewerRules.canTurnPages(tagsOpen: tags != nil) else { return nil }
        let r = postRange, post = Array(items[r])
        guard PostMediaStrip.wanted(post) else { return nil }
        return AnyView(PostMediaStrip(items: post, current: index - r.lowerBound) { [weak self] j in self?.jump(to: r.lowerBound + j) })
    }

    private var captionStartsExpanded = false
    #if DEBUG
    func debugExpandCaption() { captionStartsExpanded = true; setCaption(); captionStartsExpanded = false }
    #endif
    private func setCaption() {
        let it = current, header = mediaStrip()
        let place = ViewerRules.text(media: mediaWidth, bar: bar == nil ? nil : ViewerRules.barWidth(media: mediaWidth))
        let bottom: CGFloat = place.aboveBar ? Self.barBottom + MacVideoBar.grown + 10 : Self.barBottom
        caption.rootView = PostCaptionView(item: it, maxExpandedHeight: max(80, min(bounds.height * 0.5, bounds.height - bottom - 190)),
                                           leadingInset: 20, trailingInset: 20, bottomInset: bottom, maxWidth: place.width,
                                           onExpandedChange: { [weak self] open in self?.textOpen = open; self?.wake() },
                                           onHeight: { [weak self] h in self?.caption.contentHeight = h }, startsExpanded: captionStartsExpanded,
                                           header: header)
        if textPost != it.postId { textPost = it.postId; textOpen = false }
        caption.isHidden = !PostCaptionView.shows(it) && header == nil
        caption.barRoom = place.aboveBar && bar != nil ? Self.barBottom + MacVideoBar.grown : 0
    }
    /// Whose text it is (another post's starts closed).
    private var textPost: String?

    // MARK: Tags

    @objc func toggleTags() { tags == nil ? openTags() : closeTags() }

    private func openTags() {
        finishMotion()
        guard tags == nil, let model = ViewerTagsModel(item: current) else { return }
        model.onChange = { [weak self] _ in self?.readTags() }
        tags = model
        var view = ViewerTagsView(model: model) { [weak self] in self?.closeTags() }
        view.menu = { [weak self, weak model] t in
            guard let self, let model else { return nil }
            return self.tagMenu?(t, self.current, model)
        }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        // (the window's title bar has nothing on this side to keep clear of)
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        tagsHost?.removeFromSuperview()
        panelSurface.addSubview(host)
        NSLayoutConstraint.activate([host.topAnchor.constraint(equalTo: panelSurface.topAnchor), host.bottomAnchor.constraint(equalTo: panelSurface.bottomAnchor),
                                     host.leadingAnchor.constraint(equalTo: panelSurface.leadingAnchor), host.trailingAnchor.constraint(equalTo: panelSurface.trailingAnchor)])
        tagsHost = host
        panelSurface.isHidden = false
        slidePanel()
    }

    func closeTags() {
        guard tags != nil else { return }
        tags = nil
        window?.makeFirstResponder(self)
        slidePanel()
    }

    /// The tags' own width, open.
    private var panelSide: CGFloat { ViewerRules.tagsWidth(available: bounds.width - sideRoom) }

    /// The tags come in from the right (or go), and the media gives them room.
    private func slidePanel() {
        updateChrome()
        wake()
        let to = tags == nil ? 0 : panelSide
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window != nil else { panelMotion = nil; return setPanel(to) }
        panelMotion = (panelRoom, to, CACurrentMediaTime())
        if panelLink == nil {
            let l = displayLink(target: self, selector: #selector(panelTick))
            l.add(to: .main, forMode: .common)
            panelLink = l
        }
        // (a window nobody sees gets no display frames)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.panelTick() }
    }

    @objc private func panelTick() {
        guard let m = panelMotion else { panelLink?.invalidate(); panelLink = nil; return }
        let t = min(1, (CACurrentMediaTime() - m.start) / 0.25), e = CGFloat(1 - pow(1 - t, 3))
        if t >= 1 { panelMotion = nil; panelLink?.invalidate(); panelLink = nil }
        setPanel(m.from + (m.to - m.from) * e)
    }

    private func setPanel(_ room: CGFloat) {
        panelRoom = room
        mediaEdge.constant = -room
        panelEdge.constant = -room
        if room == 0, tags == nil { panelSurface.isHidden = true; tagsHost?.removeFromSuperview(); tagsHost = nil }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// The tags of the post's media as they are now (they change while the viewer is open).
    private func readTags() {
        var changed = false
        for i in postRange {
            let known = Dictionary(items[i].tags.map { ($0.label, $0.models) }, uniquingKeysWith: { a, _ in a })
            let now = Core.tagViews(of: items[i].mediaId).map { TagView(label: $0.label, origin: $0.origin, models: known[$0.label] ?? []) }
            if now != items[i].tags { items[i].tags = now; changed = true }
        }
        if changed { updateButtons() }
    }

    /// The window's width, its sidebar or its title bar changed.
    private func updateRoom() {
        sideRoom = safeAreaInsets.left
        if backHeight.constant != backTop { backHeight.constant = backTop }
        let banner = mediaWidth < 620 ? backTop + 52 : safeAreaInsets.top + 14
        if bannerTop.constant != banner { bannerTop.constant = banner }
        guard tags != nil else { return }
        if panelWidth.constant != panelSide { panelWidth.constant = panelSide }
        if panelMotion == nil, panelRoom != panelSide { panelRoom = panelSide; mediaEdge.constant = -panelSide; panelEdge.constant = -panelSide }
        else if let m = panelMotion, m.to > 0, m.to != panelSide { panelMotion = (m.from, panelSide, m.start) }
    }

    // MARK: Moving between pages

    var motion: (from: CGFloat, to: CGFloat, start: CFTimeInterval, duration: Double, done: () -> Void)?
    var link: CADisplayLink?

    // MARK: Swipes

    var swiping = false
    /// What the fingers moved before the gesture was known to be sideways.
    var pending = CGSize.zero
    /// The last moments of the fingers' movement (time, sideways distance), for their speed.
    var samples: [(t: TimeInterval, dx: CGFloat)] = []

    // MARK: Pulling it shut
    //
    // Two fingers pulling down take the picture along, smaller by as much as it moved, while what is
    // behind the viewer comes through; letting go sends it back into its tile, as in Photos.

    /// Where the picture on screen belongs (nil: that is not in view, and it fades where it is).
    var home: ((FeedItem) -> MacGridTileTransitionInfo?)?
    /// The tile's own picture is away while this one is in the air.
    var hideAtHome: ((String?) -> Void)?
    /// Let go far enough down: it closes, from where the picture is now. (None: it cannot be pulled.)
    var onPulledShut: (() -> Void)?
    /// How much of what is behind is covered.
    var cover: CGFloat = 1 { didSet { paint() } }
    private func paint() { backdrop.alphaValue = cover }
    var hero: ViewerHero? { didSet { dark.frame = darkRect } }
    var flight: (from: NSRect, to: NSRect, cover: (CGFloat, CGFloat), alpha: (CGFloat, CGFloat), radius: (CGFloat, CGFloat), start: CFTimeInterval, done: () -> Void)?
    var flightLink: CADisplayLink?
    var leaving = false
    #if DEBUG
    /// TL_CLOSE_TOUR: closing, this many times slower.
    static var slow = 1.0
    static var flightTime: Double { 0.25 * slow }
    #else
    static let flightTime = 0.25
    #endif

    var pulling = false
    var pulled = CGSize.zero
    var pullSamples: [(t: TimeInterval, dy: CGFloat)] = []
    var restRect = NSRect.zero

    /// Two-finger scrolling that reaches the viewer (a video page passes its own on).
    override func scrollWheel(with e: NSEvent) { if !swipe(e) { super.scrollWheel(with: e) } }

    #if DEBUG
    /// A sideways swipe as the trackpad sends it (phases, then the momentum after release), for the tour.
    func debugSwipe(dx: CGFloat, dy: CGFloat = 0, steps: Int = 8, end: Bool = true, momentum: Int = 0) -> [CGFloat] {
        var seen: [CGFloat] = []
        // delivered as AppKit would: to the view under the pointer (a page's scroll view, a player)
        let target: (NSEvent) -> Void = { [weak self] e in
            guard let self else { return }
            let hit = self.hitTest(NSPoint(x: self.bounds.midX, y: self.bounds.midY)) ?? self
            hit.scrollWheel(with: e)
        }
        func send(_ x: CGFloat, _ y: CGFloat, phase: Int64, momentumPhase: Int64) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0) else { return }
            cg.setIntegerValueField(CGEventField(rawValue: 88)!, value: 1)
            cg.setIntegerValueField(CGEventField(rawValue: 99)!, value: phase)
            cg.setIntegerValueField(CGEventField(rawValue: 123)!, value: momentumPhase)
            cg.timestamp = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)      // (or every event would be of the same moment)
            if let e = NSEvent(cgEvent: cg) { target(e) }
            seen.append(offset)
        }
        for i in 0..<steps {
            // phases: began, changed…, ended (or, with `end` off, still changing; a lone `end` step is the release)
            let phase: Int64 = steps == 1 && end ? 4 : i == 0 ? 1 : (i == steps - 1 && end ? 4 : 2)
            send(dx / CGFloat(steps), dy / CGFloat(steps), phase: phase, momentumPhase: 0)
        }
        // the trackpad's momentum after the release: began, changed…, ended, slowing down
        for i in 0..<momentum {
            let f = CGFloat(momentum - i) / CGFloat(max(1, momentum))
            send(dx / CGFloat(steps) * f, dy / CGFloat(steps) * f, phase: 0, momentumPhase: i == 0 ? 1 : (i == momentum - 1 ? 3 : 2))
        }
        return seen
    }
    var debugOffset: CGFloat { offset }
    /// What the tours look at: the picture on screen, the one in the air, and how much is covered.
    var debugPull: (hero: NSRect?, cover: CGFloat, media: NSRect, panel: NSRect) { (hero?.frame, cover, mediaFrame, tags == nil ? .zero : panelSurface.frame) }
    /// Zooms the photo by `k` into the middle, and pushes it as far as it goes to its left.
    func debugZoom(_ k: CGFloat) -> NSRect {
        guard let p = page else { return .zero }
        p.scroll.setMagnification(k, centeredAt: NSPoint(x: sideRoom + mediaWidth / 2, y: bounds.height / 2))
        return p.pictureFrame
    }
    var debugPageCount: Int { pages.count }
    var debugResting: Bool { resting }
    #endif

    // MARK: Buttons, keys, clicks

    /// Stops the video on screen (the viewer is closing).
    func teardown() {
        idle?.invalidate(); idle = nil
        watching.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        panelMotion = nil
        panelLink?.invalidate(); panelLink = nil
        holdMedia(nil)
        finishMotion()
        stopLink()
        stopFlight()
        rememberCurrentVideo()
        // closing: the card's player goes back to it (playing on, or paused where it was left)
        if let p = lentPlayer {
            lentPlayer = nil
            pages[lentIndex]?.handBack()
            giveBack?(p)
        }
        pages.values.forEach { $0.teardown() }
    }

    override var acceptsFirstResponder: Bool { true }
    @objc private func closeTapped() { onClose?() }
    @objc private func toggleFavorite() {
        let next = !current.isFavorite
        guard (try? Core.action(next ? .favorite : .unfavorite, media: [current.mediaId])) != nil else { return }
        items[index].favorite = next
        updateButtons()
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
    }
    @objc private func shareTapped() {
        let anchor = share
        let item = current
        if let vp = Core.mediaViewPath(item.mediaId), vp.original {
            NSSharingServicePicker(items: [vp.url]).show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            return
        }
        Task { [weak self] in
            let outcome = await OffloadSupport.ensureOriginal(item.mediaId) { _ in }
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                case .done(let url):
                    // (the media it fetched: the page may have been turned meanwhile)
                    if let i = self.items.firstIndex(where: { $0.mediaId == item.mediaId }) { self.items[i].offloaded = false }
                    NotificationCenter.default.post(name: .libraryChanged, object: nil)
                    // turned to another media meanwhile: its menu would share the wrong one
                    guard self.current.mediaId == item.mediaId else { return }
                    NSSharingServicePicker(items: [url]).show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
                case .unavailable, .failed:
                    macAlert(self.window, L("common.notDone"), L("offload.share.unavailable"))
                case .cancelled:
                    break
                }
            }
        }
    }
    /// ⌘C: the file (and, for a photo, the image) on the clipboard.
    @objc func copy(_ sender: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        // the original when it is here (an offloaded one: only the picture shown, for a photo)
        var objs: [NSPasteboardWriting] = []
        if let vp = Core.mediaViewPath(current.mediaId), vp.original { objs.append(vp.url as NSURL) }
        if current.kind == .photo, let img = page?.image.image { objs.append(img) }
        guard !objs.isEmpty else { NSSound.beep(); return }
        pb.writeObjects(objs)
    }
    override func keyDown(with event: NSEvent) {
        // ← → turn the page, on a video too (they never seek); space, ↑ and ↓ go to the video. (What
        // is typed beside the media, in the tags' field, never gets here.)
        if let p = page?.player, p.handleViewerKey(event) { return }
        let plain = event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        switch event.keyCode {
        case 53:
            switch ViewerRules.escape(tagsOpen: tags != nil) {
            case .closeTags: closeTags()
            case .closeViewer: onClose?()
            }
        case 123: goPrev()
        case 124: goNext()
        case 17 where plain: toggleTags()
        case 3 where plain: window?.toggleFullScreen(nil)
        default:
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "c" { copy(nil) } else { super.keyDown(with: event) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        wake()
        // (a click beside the tags' field ends the typing: the keys are the viewer's again)
        window?.makeFirstResponder(self)
        guard current.kind == .photo, let p = page, p.frame.contains(convert(event.locationInWindow, from: nil)) else { return }
        // a double click zooms; one click does nothing on the Mac (the buttons stay)
        if event.clickCount == 2 { p.toggleZoom(at: event.locationInWindow) }
    }
}

/// The caption's host: as tall as the viewer (the caption sits at its bottom and may grow), but
/// only the caption itself takes clicks; above it, and where the video's bar is, they reach what is there.
final class CaptionHostView: NSHostingView<PostCaptionView> {
    var contentHeight: CGFloat = 0
    /// What the bar takes at the bottom, under the text.
    var barRoom: CGFloat = 0
    override func hitTest(_ point: NSPoint) -> NSView? {
        let p = convert(point, from: superview)
        // (its y runs down when it is flipped, as a hosting view's does)
        let up = isFlipped ? bounds.height - p.y : p.y
        return up <= contentHeight && up >= barRoom ? super.hitTest(point) : nil
    }
}
