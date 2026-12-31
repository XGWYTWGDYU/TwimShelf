import SwiftUI
import UIKit

/// The media of a folder or collection with those of a post kept together (`PostGrid`): in blocks with
/// a large cover, or in rows under the post's author and date. It does not zoom. Everything else is as in
/// `MediaGridView`: tap opens, long press has the menu, "选择" takes taps and sideways drags.
final class PostGridView: UIView, MediaGridPage, UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDragDelegate, UIGestureRecognizerDelegate {
    /// What one tile stands for: a media, or the last one shown of a post and those not shown.
    private struct Entry: Equatable {
        var media: [FeedItem]
        /// Its place in the post, from 0, and the number of media there.
        var index: Int, total: Int
        var id: String { media.first?.mediaId ?? "" }
    }

    weak var delegate: MediaGridViewDelegate?
    private let style: PostGrid.Style
    private let layout = PostGridLayout()
    private let list: UICollectionView
    private var entries: [Entry] = []
    private var posts: [[FeedItem]] = []
    private let foot = GridFootModel()
    private lazy var footHost = UIHostingController(rootView: GridFoot(model: foot))
    private let veilView = PostGridVeil(device: MTLCreateSystemDefaultDevice())
    private var veilWaits = false
    private let drag = UIPanGestureRecognizer()
    private var hiddenId: String?
    private var menuOpen = false
    private var afterMenu: [() -> Void] = []

    init(style: PostGrid.Style) {
        self.style = style
        list = UICollectionView(frame: .zero, collectionViewLayout: layout)
        super.init(frame: .zero)
        backgroundColor = .systemBackground
        layout.style = style
        list.backgroundColor = .clear
        list.contentInsetAdjustmentBehavior = .never
        list.automaticallyAdjustsScrollIndicatorInsets = false
        list.alwaysBounceVertical = true
        if #available(iOS 26.0, *) { list.topEdgeEffect.isHidden = true }
        list.accessibilityIdentifier = "postGrid"
        list.register(PostGridCell.self, forCellWithReuseIdentifier: "tile")
        list.register(PostTitleView.self, forSupplementaryViewOfKind: PostGridLayout.title, withReuseIdentifier: "title")
        list.dataSource = self
        list.delegate = self
        list.dragDelegate = self
        list.dragInteractionEnabled = true      // (on an iPhone it is off unless asked for)
        addSubview(list)
        footHost.safeAreaRegions = []
        footHost.view.backgroundColor = .clear
        footHost.view.isUserInteractionEnabled = false
        list.addSubview(footHost.view)
        if let veilView { addSubview(veilView) }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (me: Self, _) in me.veilChanged() }
        drag.addTarget(self, action: #selector(dragged(_:)))
        drag.delegate = self
        list.addGestureRecognizer(drag)
    }
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Content

    /// Returns the media each tile stands for, in the order of the tiles.
    func setPosts(_ new: [[FeedItem]], footer: String) -> [[FeedItem]] {
        foot.text = footer
        var all = new
        if style == .titled {
            // loose media have no post to name: those that follow each other share one title
            all = []
            for p in new {
                if p.first?.isLoose == true, all.last?.first?.isLoose == true { all[all.count - 1] += p } else { all.append(p) }
            }
        }
        if all != posts || entries.isEmpty {
            let shown = firstShown
            posts = all
            layout.counts = all.map(\.count)
            layout.make(width: list.bounds.width)
            let made = layout.grid.tiles.isEmpty ? PostGrid(style, counts: layout.counts, width: 400).tiles : layout.grid.tiles
            entries = made.map { t in
                let p = all[t.post], alone = p[0].isLoose
                return Entry(media: Array(p[t.index...t.index + t.more]), index: alone ? 0 : t.index, total: alone ? 1 : p.count)
            }
            let ids = Set(entries.map(\.id))
            if !selected.isSubset(of: ids) { selected = selected.intersection(ids) }
            let change = {
                self.list.reloadData()
                self.layout.invalidateLayout()
                self.list.layoutIfNeeded()
                self.placeFoot()
                self.veilChanged()
                // what was at the top of the screen stays there
                if let shown, self.scrolled > 1, let i = shown.ids.compactMap({ id in self.entries.firstIndex { $0.id == id } }).first {
                    self.scroll(to: self.layout.grid.tiles[i].rect.minY - (shown.tops[self.entries[i].id] ?? 0))
                }
            }
            if window != nil, shown != nil { UIView.transition(with: list, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction], animations: change) } else { change() }
        }
        return entries.map(\.media)
    }

    /// The tiles on screen, and how far below the top edge each lies.
    private var firstShown: (ids: [String], tops: [String: CGFloat])? {
        guard !entries.isEmpty, layout.grid.tiles.count == entries.count else { return nil }
        let r = list.bounds, top = list.contentOffset.y
        let on = layout.grid.blocks(in: r).flatMap { Array(layout.grid.blocks[$0].tiles) }.filter { layout.grid.tiles[$0].rect.intersects(r) }
        return (on.map { entries[$0].id }, Dictionary(on.map { (entries[$0].id, layout.grid.tiles[$0].rect.minY - top) }, uniquingKeysWith: { a, _ in a }))
    }

    private func scroll(to y: CGFloat) {
        let inset = list.contentInset
        list.contentOffset.y = max(-inset.top, min(y, layout.grid.height + inset.bottom - list.bounds.height))
    }

    // MARK: Page

    var roomy = false
    var settledIn = false
    var onScrolled: (() -> Void)?
    var onHeaderMoved: (() -> Void)?
    private var header: UIView?
    var headerHeight: ((CGSize, UIEdgeInsets) -> CGFloat)? { didSet { setNeedsLayout() } }
    var veilFrom: CGFloat = 4 { didSet { placeVeil() } }
    var veil: CGFloat = 0 { didSet { if veil != oldValue { setNeedsLayout() } } }
    var scrolled: CGFloat { list.contentOffset.y + list.contentInset.top }
    func forceRedraw() { placeVeil() }

    func setHeader(_ v: UIView?) {
        guard v !== header else { return }
        header?.removeFromSuperview()
        header = v
        if let v { list.addSubview(v) }
        setNeedsLayout()
    }

    override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); setNeedsLayout() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let top = (header == nil ? safeAreaInsets.top : headerHeight?(bounds.size, safeAreaInsets) ?? 0) + 8
        let insets = UIEdgeInsets(top: top, left: 0, bottom: safeAreaInsets.bottom + MediaGridView.footerHeight, right: 0)
        let was = scrolled, wide = list.bounds.width != bounds.width, shown = wide ? firstShown : nil
        if list.frame != bounds { list.frame = bounds }
        if list.contentInset != insets {
            list.contentInset = insets
            // (from the bar down, not from the first tile: the name above the tiles scrolls too)
            list.verticalScrollIndicatorInsets = UIEdgeInsets(top: safeAreaInsets.top, left: 0, bottom: safeAreaInsets.bottom, right: 0)
            if was < 1 { list.contentOffset.y = -top }
        }
        if wide {
            layout.make(width: bounds.width)
            layout.invalidateLayout()
            list.layoutIfNeeded()
            if was >= 1, let shown, let id = shown.ids.first, let i = entries.firstIndex(where: { $0.id == id }) { scroll(to: layout.grid.tiles[i].rect.minY - (shown.tops[id] ?? 0)) }
        }
        placeFoot()
        placeHeader()
        veilView?.frame = CGRect(x: 0, y: 0, width: bounds.width, height: veil)
        placeVeil()
    }

    private func placeFoot() {
        footHost.view.frame = CGRect(x: 0, y: layout.grid.height + 14, width: bounds.width, height: MediaGridView.footerHeight - 14)
    }

    /// The header, which grows when the page is pulled down past its top.
    private func placeHeader() {
        guard let header else { return }
        let top = -list.contentInset.top, more = max(0, top - list.contentOffset.y)
        header.frame = CGRect(x: 0, y: top - more, width: bounds.width, height: list.contentInset.top - 8 + more)
    }

    private func placeVeil() {
        veilView?.show(list, except: header, background: UIColor.systemBackground.resolvedColor(with: traitCollection), strength: min(1, max(0, (scrolled - veilFrom) / 40)))
    }
    /// Something under it changed without a scroll (a picture arrived): drawn again, once for all of them.
    private func veilChanged() {
        guard !veilWaits, scrolled > veilFrom else { return }
        veilWaits = true
        DispatchQueue.main.async { [weak self] in
            self?.veilWaits = false
            self?.placeVeil()
        }
    }

    func scrollViewDidScroll(_ s: UIScrollView) {
        placeHeader()
        placeVeil()
        onScrolled?()
    }

    // MARK: Tiles

    func collectionView(_ c: UICollectionView, numberOfItemsInSection section: Int) -> Int { entries.count }

    func collectionView(_ c: UICollectionView, cellForItemAt p: IndexPath) -> UICollectionViewCell {
        let cell = c.dequeueReusableCell(withReuseIdentifier: "tile", for: p) as! PostGridCell
        let e = entries[p.item]
        guard let item = e.media.first else { return cell }
        cell.show(item, size: layout.grid.tiles[p.item].rect.size, more: e.media.count - 1, favorited: e.media.contains(where: \.isFavorite), scale: traitCollection.displayScale)
        cell.accessibilityIdentifier = item.kind == .video ? "grid-video" : "grid-photo"
        cell.accessibilityLabel = (item.kind == .video ? L("place.videos") : L("place.photos")) + (e.total > 1 ? L("grid.tile.inPost", e.index + 1, e.total) : "")
        mark(cell, e.id)
        cell.onPicture = { [weak self] in self?.veilChanged() }
        return cell
    }

    func collectionView(_ c: UICollectionView, viewForSupplementaryElementOfKind kind: String, at p: IndexPath) -> UICollectionReusableView {
        let v = c.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "title", for: p) as! PostTitleView
        if posts.indices.contains(p.item), let first = posts[p.item].first { v.show(first) }
        return v
    }

    private func mark(_ cell: PostGridCell, _ id: String) {
        let on = selecting && selected.contains(id)
        cell.chosen = on
        cell.accessibilityTraits = on ? [.button, .selected] : .button
        cell.contentView.alpha = id == hiddenId ? 0 : 1
    }
    private func markAll() {
        for p in list.indexPathsForVisibleItems where entries.indices.contains(p.item) {
            if let c = list.cellForItem(at: p) as? PostGridCell { mark(c, entries[p.item].id) }
        }
        veilChanged()
    }

    // MARK: Selection

    var selecting = false { didSet { if !selecting { selected = [] }; markAll() } }
    var selected: Set<String> = [] { didSet { if selected != oldValue { markAll() } } }

    func selectAll(_ on: Bool) {
        selected = on ? Set(entries.map(\.id)) : []
        delegate?.mediaGridSelectionChanged(self)
    }

    func collectionView(_ c: UICollectionView, didSelectItemAt p: IndexPath) {
        c.deselectItem(at: p, animated: false)
        guard entries.indices.contains(p.item) else { return }
        guard selecting else { delegate?.mediaGrid(self, didTap: p.item); return }
        let id = entries[p.item].id
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
        delegate?.mediaGridSelectionChanged(self)
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === drag else { return super.gestureRecognizerShouldBegin(g) }
        // only while selecting, and only a sideways start (vertical drags scroll)
        let v = drag.velocity(in: self)
        return selecting && abs(v.x) > abs(v.y)
    }

    private var dragStart: Int?, dragSelects = true, dragBase: Set<String> = []
    @objc private func dragged(_ g: UIPanGestureRecognizer) {
        let i = list.indexPathForItem(at: g.location(in: list))?.item
        switch g.state {
        case .began, .changed:
            guard let i else { return }
            if dragStart == nil { dragStart = i; dragBase = selected; dragSelects = !selected.contains(entries[i].id) }
            guard let s = dragStart, entries.indices.contains(s) else { return }
            let ids = Set(entries[min(s, i)...max(s, i)].map(\.id))
            selected = dragSelects ? dragBase.union(ids) : dragBase.subtracting(ids)
            delegate?.mediaGridSelectionChanged(self)
        default: dragStart = nil
        }
    }

    // MARK: Menu and dragging out

    func collectionView(_ c: UICollectionView, contextMenuConfigurationForItemsAt ps: [IndexPath], point: CGPoint) -> UIContextMenuConfiguration? {
        guard let p = ps.first, entries.indices.contains(p.item), let menu = delegate?.mediaGrid(self, menuFor: p.item), let item = entries[p.item].media.first else { return nil }
        if selecting, selected.count > 1, selected.contains(entries[p.item].id) {
            let m = UIContextMenuConfiguration(identifier: p as NSIndexPath, previewProvider: nil) { _ in menu }
            m.badgeCount = entries.reduce(0) { $0 + (selected.contains($1.id) ? $1.media.count : 0) }
            return m
        }
        let start = MediaLoader.shared.anyCached(item, near: 600) ?? (c.cellForItem(at: p) as? PostGridCell)?.picture
        return UIContextMenuConfiguration(identifier: p as NSIndexPath, previewProvider: { [weak self] in
            GridPreviewController(item: item, placeholder: start, bounds: self?.window?.bounds ?? UIScreen.main.bounds)
        }) { _ in menu }
    }
    private func preview(_ p: IndexPath) -> UITargetedPreview? {
        guard let cell = list.cellForItem(at: p) as? PostGridCell else { return nil }
        let q = UIPreviewParameters()
        q.visiblePath = UIBezierPath(roundedRect: cell.contentView.bounds, cornerRadius: PostGridCell.radius)
        return UITargetedPreview(view: cell.contentView, parameters: q)
    }
    func collectionView(_ c: UICollectionView, contextMenuConfiguration m: UIContextMenuConfiguration, highlightPreviewForItemAt p: IndexPath) -> UITargetedPreview? { preview(p) }
    func collectionView(_ c: UICollectionView, contextMenuConfiguration m: UIContextMenuConfiguration, dismissalPreviewForItemAt p: IndexPath) -> UITargetedPreview? { preview(p) }
    func collectionView(_ c: UICollectionView, willDisplayContextMenu m: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) { menuOpen = true }
    func collectionView(_ c: UICollectionView, willEndContextMenuInteraction m: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        let done = { [weak self] in
            guard let self else { return }
            self.menuOpen = false
            let work = self.afterMenu
            self.afterMenu = []
            work.forEach { $0() }
        }
        if let animator { animator.addCompletion(done) } else { done() }
    }

    func afterMenuCloses(_ work: @escaping () -> Void) { if menuOpen { afterMenu.append(work) } else { work() } }

    func collectionView(_ c: UICollectionView, itemsForBeginning session: any UIDragSession, at p: IndexPath) -> [UIDragItem] {
        delegate?.mediaGrid(self, dragFrom: p.item)?.dragItems() ?? []
    }

    // MARK: Opening and closing a media

    func transitionInfo(for mediaId: String, in space: UICoordinateSpace, scrollToVisible: Bool) -> GridTileTransitionInfo? {
        guard let i = entries.firstIndex(where: { $0.id == mediaId }), let item = entries[i].media.first, layout.grid.tiles.indices.contains(i) else { return nil }
        let r = layout.grid.tiles[i].rect
        let top = min(list.contentInset.top, safeAreaInsets.top)      // (a header that has scrolled away takes no room)
        var seen = list.bounds.inset(by: UIEdgeInsets(top: top, left: 0, bottom: safeAreaInsets.bottom, right: 0))
        if scrollToVisible, !seen.isEmpty, r.minY < seen.minY || r.maxY > seen.maxY {
            scroll(to: list.contentOffset.y + (r.minY < seen.minY ? r.minY - seen.minY - 12 : r.maxY - seen.maxY + 12))
            list.layoutIfNeeded()
            seen = list.bounds
        }
        guard r.intersects(seen) else { return nil }
        let cell = list.cellForItem(at: IndexPath(item: i, section: 0)) as? PostGridCell
        let img = scrollToVisible ? MediaLoader.shared.anyCached(item, near: 2048) : MediaLoader.shared.loadSync(item, maxPixel: item.kind == .video ? 1280 : 2048)
        return GridTileTransitionInfo(mediaId: mediaId, frame: list.convert(r, to: space), cornerRadius: PostGridCell.radius, image: img ?? cell?.picture)
    }

    func setHiddenMediaId(_ mediaId: String?) {
        guard mediaId != hiddenId else { return }
        hiddenId = mediaId
        markAll()
    }
}

// MARK: - Layout

final class PostGridLayout: UICollectionViewLayout {
    static let title = "title", tray = "tray"
    var style = PostGrid.Style.bento
    var counts: [Int] = []
    private(set) var grid = PostGrid()

    override init() {
        super.init()
        register(TrayView.self, forDecorationViewOfKind: Self.tray)
    }
    required init?(coder: NSCoder) { fatalError() }

    func make(width: CGFloat) { grid = width > 0 ? PostGrid(style, counts: counts, width: width) : PostGrid() }

    override var collectionViewContentSize: CGSize { CGSize(width: collectionView?.bounds.width ?? 0, height: grid.height) }
    // (the view makes the layout for its width itself, and keeps what is on screen in its place)
    override func shouldInvalidateLayout(forBoundsChange r: CGRect) -> Bool { false }

    override func layoutAttributesForElements(in r: CGRect) -> [UICollectionViewLayoutAttributes]? {
        var out: [UICollectionViewLayoutAttributes] = []
        for b in grid.blocks(in: r) {
            let p = IndexPath(item: b, section: 0)
            if grid.blocks[b].tray != nil, let a = layoutAttributesForDecorationView(ofKind: Self.tray, at: p) { out.append(a) }
            if let t = grid.blocks[b].title, t.intersects(r), let a = layoutAttributesForSupplementaryView(ofKind: Self.title, at: p) { out.append(a) }
            for i in grid.blocks[b].tiles where grid.tiles[i].rect.intersects(r) { out.append(layoutAttributesForItem(at: IndexPath(item: i, section: 0))!) }
        }
        return out
    }
    override func layoutAttributesForItem(at p: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard grid.tiles.indices.contains(p.item) else { return nil }
        let a = UICollectionViewLayoutAttributes(forCellWith: p)
        a.frame = grid.tiles[p.item].rect
        return a
    }
    override func layoutAttributesForSupplementaryView(ofKind kind: String, at p: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard grid.blocks.indices.contains(p.item), let t = grid.blocks[p.item].title else { return nil }
        let a = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: p)
        a.frame = t
        return a
    }
    override func layoutAttributesForDecorationView(ofKind kind: String, at p: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard grid.blocks.indices.contains(p.item), let c = grid.blocks[p.item].tray else { return nil }
        let a = TrayAttributes(forDecorationViewOfKind: kind, with: p)
        a.frame = grid.blocks[p.item].rect
        a.color = c
        a.zIndex = -1
        return a
    }
}

private final class TrayAttributes: UICollectionViewLayoutAttributes {
    var color = 0
    override func copy(with zone: NSZone? = nil) -> Any { let c = super.copy(with: zone) as! TrayAttributes; c.color = color; return c }
    override func isEqual(_ o: Any?) -> Bool { super.isEqual(o) && (o as? TrayAttributes)?.color == color }
}

/// The coloured tray under the media of a post.
private final class TrayView: UICollectionReusableView {
    /// Light and dark, for `PostGrid.trayColors` posts in turn.
    private static let colors: [UIColor] = [(0x9A93E8, 0x7068CF), (0x8FBF4A, 0x67912C), (0xEA7F9F, 0xC2506F), (0x4FBF97, 0x2A9673), (0xE8A93F, 0xB37C20), (0x66ACEA, 0x3B82C7)].map { light, dark in
        func c(_ v: Int) -> UIColor { UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }
        return UIColor { $0.userInterfaceStyle == .dark ? c(dark) : c(light) }
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = PostGridCell.radius + PostGrid.trayEdge
        layer.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { fatalError() }
    override func apply(_ a: UICollectionViewLayoutAttributes) {
        super.apply(a)
        backgroundColor = Self.colors[((a as? TrayAttributes)?.color ?? 0) % Self.colors.count]
    }
}

// MARK: - Cells

/// A post's author and date. The dot has a colour of the author's own.
private final class PostTitleView: UICollectionReusableView {
    private let dot = UIView(), name = UILabel(), date = UILabel()
    private static let colors: [UIColor] = [.systemGreen, .systemIndigo, .systemTeal, .systemOrange, .systemPink, .systemBlue, .systemBrown, .systemPurple]

    override init(frame: CGRect) {
        super.init(frame: frame)
        dot.layer.cornerRadius = 5
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        date.font = .systemFont(ofSize: 12)
        date.textColor = .secondaryLabel
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [dot, name, date])
        row.spacing = 7
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 10), dot.heightAnchor.constraint(equalToConstant: 10),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1), row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .header
        accessibilityIdentifier = "postTitle"
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ item: FeedItem) {
        name.text = item.isLoose ? L("place.loose") : item.authorName ?? item.authorDisplay
        date.text = item.isLoose ? nil : PostDate.parse(item.createdAt)?.formatted(date: .abbreviated, time: .omitted)
        date.isHidden = date.text == nil
        let k = (item.authorKey ?? "").unicodeScalars.reduce(5381) { ($0 &* 33 &+ Int($1.value)) & 0xFFFFFF }
        dot.backgroundColor = item.isLoose ? .systemGray : Self.colors[k % Self.colors.count]
        accessibilityLabel = [name.text, date.text].compactMap { $0 }.joined(separator: ", ")
    }
}

private final class PostGridCell: UICollectionViewCell {
    static let radius: CGFloat = 6
    private let image = UIImageView(), light = UIView(), check = UIImageView()
    private let star = UIImageView(image: UIImage(systemName: "star.fill")), play = UIImageView(image: UIImage(systemName: "play.fill"))
    private let number = UILabel()
    private lazy var badges = UIStackView(arrangedSubviews: [star, play])
    private var shown = "", token: MediaLoader.Token?
    var picture: UIImage? { image.image }
    var onPicture: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .secondarySystemBackground
        contentView.clipsToBounds = true
        contentView.layer.cornerRadius = Self.radius
        contentView.layer.cornerCurve = .continuous
        image.contentMode = .scaleAspectFill
        light.backgroundColor = UIColor.white.withAlphaComponent(0.25)
        number.textColor = .white
        number.textAlignment = .center
        number.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        for v in [image, number, light] {
            v.frame = contentView.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            contentView.addSubview(v)
        }
        for v in [star, play] {
            v.tintColor = .white
            v.preferredSymbolConfiguration = .init(pointSize: 11)
            v.layer.shadowOpacity = 0.5
            v.layer.shadowRadius = 1.5
            v.layer.shadowOffset = .zero
        }
        badges.spacing = 4
        check.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20).applying(UIImage.SymbolConfiguration(paletteColors: [.white, .systemBlue])))
        for v in [badges, check] { v.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(v) }
        NSLayoutConstraint.activate([
            badges.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 6), badges.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -6),
            check.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -4), check.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
        ])
        isAccessibilityElement = true
        chosen = false
    }
    required init?(coder: NSCoder) { fatalError() }

    var chosen = false { didSet { light.isHidden = !chosen; check.isHidden = !chosen } }

    override func prepareForReuse() {
        super.prepareForReuse()
        MediaLoader.shared.cancel(token)
        token = nil
        shown = ""
        image.image = nil
    }

    func show(_ item: FeedItem, size: CGSize, more: Int, favorited: Bool, scale: CGFloat) {
        star.isHidden = !favorited
        play.isHidden = item.kind != .video
        number.isHidden = more < 1
        number.text = "+\(more)"
        number.font = .systemFont(ofSize: min(26, size.width * 0.3), weight: .semibold)
        shown = item.mediaId
        let set = { [weak self] (img: UIImage?) in
            guard let self, self.shown == item.mediaId else { return }
            if let img { self.image.image = img; self.onPicture?() } else { MediaLoader.shared.reportIfBroken(item) }
        }
        // the small square ones are kept on the disk; a large or a long tile has its own
        if abs(size.width - size.height) < 0.15 * size.width, size.width <= 150 { SquarePictures.shared.load(item, scale: scale, wanted: { [weak self] in self?.shown == item.mediaId }, done: set) }
        else { token = MediaLoader.shared.load(item, maxPixel: 1200, completion: set) }
    }
}

/// The small square pictures of media, from the files the zooming grid keeps.
private final class SquarePictures {
    static let shared = SquarePictures()
    private let cache = NSCache<NSString, UIImage>()
    private let queue = OperationQueue()
    private var observer: NSObjectProtocol?
    init() {
        cache.totalCostLimit = 80 * 1024 * 1024
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        observer = NotificationCenter.default.addObserver(forName: MemoryPressure.changed, object: nil, queue: .main) { [weak self] _ in self?.cache.removeAllObjects() }
    }

    /// `wanted`: asked when its turn comes; a cell that has scrolled away needs none.
    func load(_ item: FeedItem, scale: CGFloat, wanted: @escaping () -> Bool, done: @escaping (UIImage?) -> Void) {
        let key = item.mediaId as NSString
        if let img = cache.object(forKey: key) { done(img); return }
        queue.addOperation { [cache] in
            guard DispatchQueue.main.sync(execute: wanted) else { return }
            let img = autoreleasepool { GridThumbnails.smallImage(item, scale: scale).map { UIImage(cgImage: $0) } }
            if let img, let cg = img.cgImage { cache.setObject(img, forKey: key, cost: cg.bytesPerRow * cg.height) }
            DispatchQueue.main.async { done(img) }
        }
    }
}
