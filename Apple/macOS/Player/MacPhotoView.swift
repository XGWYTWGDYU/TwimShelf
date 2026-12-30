import AppKit
import AVFoundation
import AVKit
import SwiftUI

/// Media viewer for a post inside the main window: ← → (or the arrow buttons, or a sideways
/// two-finger swipe) go through every photo and video of the list it was opened from; double-click
/// or pinch zooms; Esc or ✕ closes; the share button and ⌘C hand the current file to other apps.
///
/// The pages lie side by side in a strip (the current one and both neighbours, loaded ahead): a
/// swipe moves the strip with the fingers, so the next photo comes in beside this one, and on
/// release the strip settles on the nearest page, carried on by the swipe's speed. The motion is
/// driven frame by frame (a display link), so a new swipe can catch a page mid-way. Over the
/// bottom, the post's author and text (`PostCaptionView`); a click on a photo hides or shows it
/// with the buttons.
final class MacPhotoView: NSView, MacViewerChrome {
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
    /// Landscape photo controls: Favorite and Share housed together in one Liquid Glass capsule.
    private let photoPill = NSView()
    private let favorite = NSButton()
    private let share = NSButton()
    /// Portrait photo controls: solid black bottom dock (matching Twitter).
    private let photoDock = NSView()
    private let dockFavorite = NSButton()
    private let dockShare = NSButton()
    private let prev = ViewerRoundButton(diameter: 40)
    private let next = ViewerRoundButton(diameter: 40)
    /// Back, at the top left (a video page has its own).
    private let back = NSButton()
    /// Where the media is among its post's: dots, below the media (over the caption's text when
    /// the caption is over the media).
    private let dots = NSHostingView(rootView: MacPostDots(count: 0, current: 0, onSelect: { _ in }))
    private var dotsBottom: NSLayoutConstraint!
    /// Opened from 浏览: the post beside the media (the grids keep the caption over it).
    var showsPostPanel = false { didSet { updateChrome() } }
    private let offloadBanner = NSVisualEffectView()
    private let offloadIcon = NSImageView()
    private let offloadLabel = NSTextField(labelWithString: "")
    private let offloadProgress = NSProgressIndicator()
    private let offloadRetry = NSButton(title: L("offload.retry"), target: nil, action: nil)
    private var offloadRetryAction: (() -> Void)?
    private let caption = CaptionHostView(rootView: PostCaptionView(item: nil))
    private var captionBottom: NSLayoutConstraint!
    /// The post beside the media (as X on the web): author, text, date, then its tags. Wide
    /// windows only; a narrow one keeps the caption over the media.
    private let panel = NSHostingView(rootView: MacPostPanel(item: nil))
    /// It stands on the app's own colour, there from the first frame (the SwiftUI panel draws a
    /// moment later: the black of the viewer showed through until then).
    let panelSurface = MacOpaqueView(color: .windowBackgroundColor)
    private var mediaEdge: NSLayoutConstraint!
    private static let panelSide: CGFloat = 340
    /// What the panel takes of the viewer's width.
    private var panelRoom: CGFloat = 0
    /// What the window's sidebar takes: it stays while a media of a grid is open, and one that is near
    /// goes on under it. (From 浏览 the viewer covers it: nothing.)
    private var sideRoom: CGFloat = 0
    private var backHeight: NSLayoutConstraint!
    /// The way back: beside the sidebar it is level with the window's buttons, where a page's bar has
    /// it; without one those buttons are there, and it stands below the title bar.
    private var backTop: CGFloat { let bar = safeAreaInsets.top; return sideRoom > 0 && bar >= 40 ? ((bar - 40) / 2).rounded() : bar + 12 }
    private var clear: NSEdgeInsets { NSEdgeInsets(top: 0, left: sideRoom, bottom: 0, right: 0) }
    /// The pages' width: all but the post's panel.
    private var pageWidth: CGFloat { max(0, bounds.width - panelRoom) }
    /// Behind it all: black where the media is, the window's own colour under the sidebar (its glass
    /// would be grey over black).
    private let backdrop = NSView()
    private let ground = MacOpaqueView(color: .windowBackgroundColor), dark = MacOpaqueView(color: .black)
    /// The black part, in the viewer (the panel's place too while a picture is pulled: the panel is away then).
    var darkRect: NSRect { NSRect(x: sideRoom, y: 0, width: max(0, bounds.width - sideRoom - (hero == nil ? panelRoom : 0)), height: bounds.height) }
    /// Where the media and its controls are: the viewer less the post's panel.
    private let mediaGuide = NSLayoutGuide()
    private var appearanceObservation: NSKeyValueObservation?
    private var videoControlsVisible = true
    private var isPortraitLayout: Bool { pageWidth > 0 && bounds.height >= pageWidth }
    private var lastPortraitLayout: Bool?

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
        applyAppearance()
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
            b.toolTip = label
            b.target = self
            b.action = sel
            b.setAccessibilityIdentifier(id)
        }
        MacPlayerView.styleBack(back, target: self, action: #selector(closeTapped), id: "photoClose")
        style(favorite, "star", L("common.favorite"), "photoFavorite", #selector(toggleFavorite))
        style(share, "square.and.arrow.up", L("viewer.share.mac"), "photoShare", #selector(shareTapped))
        style(dockFavorite, "star", L("common.favorite"), "photoDockFavorite", #selector(toggleFavorite))
        style(dockShare, "square.and.arrow.up", L("viewer.share.mac"), "photoDockShare", #selector(shareTapped))
        style(prev, "chevron.left", L("viewer.previous.mac"), "photoPrev", #selector(goPrev), size: 16)
        style(next, "chevron.right", L("viewer.next.mac"), "photoNext", #selector(goNext), size: 16)

        // Landscape Liquid Glass pill holding Favorite + Share + Close
        photoPill.wantsLayer = true
        let pillBg = NSGlassEffectView()
        pillBg.cornerRadius = 20
        pillBg.translatesAutoresizingMaskIntoConstraints = false
        photoPill.addSubview(pillBg)
        let pillRow = NSStackView(views: [favorite, share])
        pillRow.spacing = 6
        pillRow.alignment = .centerY
        pillRow.translatesAutoresizingMaskIntoConstraints = false
        photoPill.addSubview(pillRow)
        for b in [favorite, share] {
            b.widthAnchor.constraint(equalToConstant: 32).isActive = true
            b.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        NSLayoutConstraint.activate([
            pillBg.topAnchor.constraint(equalTo: photoPill.topAnchor), pillBg.bottomAnchor.constraint(equalTo: photoPill.bottomAnchor),
            pillBg.leadingAnchor.constraint(equalTo: photoPill.leadingAnchor), pillBg.trailingAnchor.constraint(equalTo: photoPill.trailingAnchor),
            pillRow.leadingAnchor.constraint(equalTo: photoPill.leadingAnchor, constant: 8),
            pillRow.trailingAnchor.constraint(equalTo: photoPill.trailingAnchor, constant: -8),
            pillRow.topAnchor.constraint(equalTo: photoPill.topAnchor, constant: 4),
            pillRow.bottomAnchor.constraint(equalTo: photoPill.bottomAnchor, constant: -4),
        ])

        // the portrait dock (counter, Favorite, Share): the video's bar, a dark veil over a live blur
        photoDock.wantsLayer = true
        addLiveBlurBackground(to: photoDock)
        for b in [dockFavorite, dockShare] {
            b.contentTintColor = .white
            b.widthAnchor.constraint(equalToConstant: 32).isActive = true
            b.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        let dockSpacer = NSView()
        dockSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let dockRow = NSStackView(views: [dockSpacer, dockFavorite, dockShare])
        dockRow.spacing = 12
        dockRow.alignment = .centerY
        dockRow.translatesAutoresizingMaskIntoConstraints = false
        photoDock.addSubview(dockRow)
        NSLayoutConstraint.activate([
            dockRow.leadingAnchor.constraint(equalTo: photoDock.leadingAnchor, constant: 18),
            dockRow.trailingAnchor.constraint(equalTo: photoDock.trailingAnchor, constant: -18),
            dockRow.centerYAnchor.constraint(equalTo: photoDock.centerYAnchor),
        ])

        dots.sizingOptions = [.intrinsicContentSize]
        dots.setAccessibilityIdentifier("photoCounter")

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
        panel.sizingOptions = []
        panel.setAccessibilityIdentifier("postPanel")
        panel.translatesAutoresizingMaskIntoConstraints = false
        panelSurface.addSubview(panel)
        panelSurface.isHidden = true
        [caption, photoPill, photoDock, prev, next, back, dots, offloadBanner, panelSurface].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        addLayoutGuide(mediaGuide)
        captionBottom = caption.bottomAnchor.constraint(equalTo: bottomAnchor)
        mediaEdge = mediaGuide.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            panelSurface.topAnchor.constraint(equalTo: topAnchor), panelSurface.bottomAnchor.constraint(equalTo: bottomAnchor),
            panelSurface.trailingAnchor.constraint(equalTo: trailingAnchor), panelSurface.widthAnchor.constraint(equalToConstant: Self.panelSide),
            panel.topAnchor.constraint(equalTo: panelSurface.topAnchor), panel.bottomAnchor.constraint(equalTo: panelSurface.bottomAnchor),
            panel.leadingAnchor.constraint(equalTo: panelSurface.leadingAnchor), panel.trailingAnchor.constraint(equalTo: panelSurface.trailingAnchor),
            mediaGuide.topAnchor.constraint(equalTo: topAnchor), mediaGuide.bottomAnchor.constraint(equalTo: bottomAnchor),
            mediaGuide.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor), mediaEdge,
            caption.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor), caption.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor), captionBottom,
            caption.topAnchor.constraint(equalTo: topAnchor),
            photoPill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20), photoPill.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor, constant: -20),
            photoDock.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor), photoDock.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor),
            photoDock.bottomAnchor.constraint(equalTo: bottomAnchor), photoDock.heightAnchor.constraint(equalToConstant: MacPlayerView.barHeight),
            // (see `backTop`)
            { backHeight = back.topAnchor.constraint(equalTo: topAnchor, constant: 12); return backHeight }(), back.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor, constant: 20),
            dots.centerXAnchor.constraint(equalTo: mediaGuide.centerXAnchor),
            { dotsBottom = dots.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -30); return dotsBottom }(),
            // centred, but clear of the page counter and of the right edge when the window is narrow
            { let c = offloadBanner.centerXAnchor.constraint(equalTo: mediaGuide.centerXAnchor); c.priority = .defaultHigh; return c }(),
            offloadBanner.leadingAnchor.constraint(greaterThanOrEqualTo: back.trailingAnchor, constant: 12),
            offloadBanner.trailingAnchor.constraint(lessThanOrEqualTo: mediaGuide.trailingAnchor, constant: -20),
            offloadBanner.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 14),
            offloadRow.topAnchor.constraint(equalTo: offloadBanner.topAnchor, constant: 8),
            offloadRow.bottomAnchor.constraint(equalTo: offloadBanner.bottomAnchor, constant: -8),
            offloadRow.leadingAnchor.constraint(equalTo: offloadBanner.leadingAnchor, constant: 14),
            offloadRow.trailingAnchor.constraint(equalTo: offloadBanner.trailingAnchor, constant: -14),
            offloadProgress.widthAnchor.constraint(equalToConstant: 96),
            prev.leadingAnchor.constraint(equalTo: mediaGuide.leadingAnchor, constant: 20), prev.centerYAnchor.constraint(equalTo: centerYAnchor),
            next.trailingAnchor.constraint(equalTo: mediaGuide.trailingAnchor, constant: -20), next.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        // the panel is the app's (light or dark as the app is), not the viewer's black: from the start,
        // or its first frame would be dark
        for v in [panelSurface, ground] { v.appearance = NSApp.effectiveAppearance }
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] app, _ in
            DispatchQueue.main.async { self?.panelSurface.appearance = app.effectiveAppearance; self?.ground.appearance = app.effectiveAppearance }
        }
        appearance = NSAppearance(named: .darkAqua)
        applyAppearance()
        preparePages()
        activatePage()
        updateChrome()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        paint()
        share.contentTintColor = .white
        updateFavoriteButtons()
    }

    private func updateFavoriteButtons() {
        let fav = current.isFavorite
        let label = fav ? L("common.unfavorite") : L("common.favorite")
        let img = NSImage(systemSymbolName: fav ? "star.fill" : "star", accessibilityDescription: label)
        let tint: NSColor = fav ? MacPlayerView.starGold : .white
        for b in [favorite, dockFavorite] {
            b.image = img
            b.contentTintColor = tint
            b.toolTip = label
        }
        page?.player?.isFavorited = fav
    }

    var chromeViews: [NSView] { [caption, photoPill, photoDock, prev, next, back, dots, offloadBanner] }
    func prepareChromeFadeIn() {
        chromeViews.forEach { $0.alphaValue = 0 }
        page?.player?.prepareChromeFadeIn()
    }
    func fadeInChrome() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            chromeViews.forEach { $0.animator().alphaValue = 1 }
        }
        page?.player?.fadeInChrome()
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
    /// The media's part of the viewer (the sidebar and the post's panel take the rest).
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
        videoControlsVisible = true
        page?.activate(videoStart: time, isFavorited: current.isFavorite,
                       onClose: { [weak self] in self?.onClose?() },
                       onToggleFavorite: { [weak self] in self?.toggleFavorite() },
                       onControlsVisible: { [weak self] on in
            guard let self else { return }
            self.videoControlsVisible = on
            self.updateChrome()
        },
                       player: index == lentIndex ? lentPlayer : nil)
    }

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
            p.backTop = backTop
            if p.frame != f { p.frame = f }
            // a video's controls stay put while its video slides
            p.player?.pinControls(dx: -f.minX, shown: abs(f.minX) < b.width / 2)
        }
        // the caption belongs to the post: while the strip moves towards another post's media
        // it fades with the fingers (and the new one fades in once that page settles)
        let towards = index + (offset < 0 ? 1 : -1)
        let leaving = offset != 0 && items.indices.contains(towards) && items[towards].postId != current.postId
        caption.alphaValue = hero != nil ? 0 : leaving ? max(0, 1 - abs(offset) / max(1, stride * 0.4)) : 1
    }

    override func layout() {
        updatePanel()
        super.layout()
        layoutPages()
        captionMaxHeight = bounds.height * 0.5
        let portrait = isPortraitLayout
        if lastPortraitLayout != portrait {
            lastPortraitLayout = portrait
            updateChrome()
        }
    }

    /// The strip settled one page further (or back): that page is the current one now.
    func commit(_ delta: Int) {
        guard delta != 0, items.indices.contains(index + delta) else { offset = 0; layoutPages(); return }
        rememberCurrentVideo()
        page?.deactivate()
        index += delta
        updateOffloadBanner(for: index, state: nil)
        offset += CGFloat(delta) * stride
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

    /// Counter, arrows, buttons and caption for the current page.
    private func updateChrome() {
        let it = current
        holdMedia(it.mediaId)
        // a video still being fetched (or that could not be) has no player and its controls yet:
        // the photo's buttons (close, share, favorite) until it plays
        let isVideo = it.kind == .video && page?.player != nil
        let hidden = isVideo && !videoControlsVisible
        let portrait = isPortraitLayout
        let multi = items.count > 1
        prev.isHidden = !multi || index == 0 || hidden
        next.isHidden = !multi || index == items.count - 1 || hidden
        // the position within the current post
        let post = it.postId
        var lo = index, hi = index
        while lo > 0, items[lo - 1].postId == post, !post.isEmpty { lo -= 1 }
        while hi < items.count - 1, items[hi + 1].postId == post, !post.isEmpty { hi += 1 }
        postRange = multi && hi > lo ? lo...hi : nil
        // Landscape photo: Liquid Glass pill with Favorite & Share; Portrait photo: solid black dock
        photoPill.isHidden = isVideo || portrait
        photoDock.isHidden = isVideo || !portrait
        back.isHidden = isVideo
        // the dots: below the media beside the post's panel; over the caption's text otherwise
        let dotsView = stripDots()
        dots.isHidden = hidden || dotsView == nil || !panelShown
        if let dotsView { dots.rootView = dotsView }
        dotsBottom.constant = isVideo || portrait ? -(MacPlayerView.barHeight + 18) : -32
        // Caption always sits in the media region right above the bottom dock (video or portrait photo)
        captionBottom.constant = isVideo || portrait ? -MacPlayerView.barHeight : 0
        updateFavoriteButtons()
        updatePanel()
        setCaption()
    }

    /// The post's panel: opened from 浏览, in a window wide enough for it beside the media (a
    /// post with no text shows it too, with only its tags, or nothing).
    private var panelShown: Bool { showsPostPanel && bounds.width - sideRoom >= 760 }

    /// The media of the current post around it, when there are more than one.
    private var postRange: ClosedRange<Int>?
    private func stripDots() -> MacPostDots? {
        guard let r = postRange else { return nil }
        let lo = r.lowerBound
        return MacPostDots(count: r.count, current: index - lo, onSelect: { [weak self] j in self?.jump(to: lo + j) })
    }

    /// To another media of the post at once (the dots): no sliding.
    private func jump(to i: Int) {
        finishMotion()
        guard items.indices.contains(i), i != index else { return }
        rememberCurrentVideo()
        page?.deactivate()
        index = i
        offset = 0
        updateOffloadBanner(for: index, state: nil)
        preparePages()
        activatePage(turnedTo: true)
        updateChrome()
        window?.makeFirstResponder(self)
    }

    private func updatePanel() {
        let side = safeAreaInsets.left, moved = side != sideRoom
        sideRoom = side
        if backHeight.constant != backTop { backHeight.constant = backTop; layoutPages() }
        let shown = panelShown
        let w: CGFloat = shown ? Self.panelSide : 0
        panelSurface.isHidden = !shown
        if shown { panel.rootView = MacPostPanel(item: current) }
        guard panelRoom != w || moved else { return }
        panelRoom = w
        mediaEdge.constant = -w
        needsLayout = true
        layoutPages()
        setCaption()
    }

    private var captionMaxHeight: CGFloat = 320 { didSet { if abs(captionMaxHeight - oldValue) > 1 { setCaption() } } }
    private var captionStartsExpanded = false
    #if DEBUG
    func debugExpandCaption() { captionStartsExpanded = true; setCaption(); captionStartsExpanded = false }
    #endif
    private func setCaption() {
        let it = current
        let isVideo = it.kind == .video
        let hidden = isVideo && !videoControlsVisible
        let trailing: CGFloat = (isVideo || isPortraitLayout) ? 16 : 160
        // a photo's text lines up with the buttons' bubble at the bottom right (20 pt from the
        // bottom, as the bubble); where the scrim starts stays the same
        let lift: CGFloat = (isVideo || isPortraitLayout) ? 0 : 8
        // over the media, the dots sit above the caption's text (as on iOS)
        let header = panelShown ? nil : stripDots().map { AnyView($0) }
        caption.rootView = PostCaptionView(item: hidden ? nil : it, maxExpandedHeight: captionMaxHeight, trailingInset: trailing, textLift: lift,
                                           onHeight: { [weak self] h in self?.caption.contentHeight = h }, startsExpanded: captionStartsExpanded,
                                           header: header)
        // beside the media, the panel has the post: no caption over it then
        caption.isHidden = hidden || (!PostCaptionView.shows(it) && header == nil) || panelShown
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
    static let flightTime = 0.25
    override func hitTest(_ p: NSPoint) -> NSView? { leaving ? nil : super.hitTest(p) }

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
    var debugPull: (hero: NSRect?, cover: CGFloat, media: NSRect, panel: NSRect) { (hero?.frame, cover, mediaFrame, panelSurface.isHidden ? .zero : panelSurface.frame) }
    /// Zooms the photo by `k` into the middle, and pushes it as far as it goes to its left.
    func debugZoom(_ k: CGFloat) -> NSRect {
        guard let p = page else { return .zero }
        p.scroll.setMagnification(k, centeredAt: NSPoint(x: sideRoom + mediaWidth / 2, y: bounds.height / 2))
        return p.pictureFrame
    }
    var debugPageCount: Int { pages.count }
    #endif

    // MARK: Buttons, keys, clicks

    /// Stops the video on screen (the viewer is closing).
    func teardown() {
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
        updateFavoriteButtons()
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
    }
    @objc private func shareTapped() {
        let anchor = isPortraitLayout ? dockShare : share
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
        // ← → turn the page, on a video too (they never seek); space, ↑ ↓ and F go to the video
        if let p = page?.player, p.handleViewerKey(event) { return }
        switch event.keyCode {
        case 53: onClose?()
        case 123: goPrev()
        case 124: goNext()
        default:
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "c" { copy(nil) } else { super.keyDown(with: event) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard current.kind == .photo, let p = page else { return }
        // (a click in the post's panel is the panel's)
        if !panelSurface.isHidden, panelSurface.frame.contains(convert(event.locationInWindow, from: nil)) { return }
        // a double click zooms; one click does nothing on the Mac (the buttons stay)
        if event.clickCount == 2 { p.toggleZoom(at: event.locationInWindow) }
    }
}
