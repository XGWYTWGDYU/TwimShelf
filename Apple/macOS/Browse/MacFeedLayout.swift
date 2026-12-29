import AppKit

/// The 浏览 grid on the Mac: cards as tall as their content in as many columns as fit (each card
/// in the shortest column), one section per pass of the looping feed with its footer. The
/// placement is `FeedMasonry` (shared with iOS).
/// During a live resize only visible cells need to lay out text. Re-measure the full
/// masonry once the drag ends, including a drag that leaves the column width unchanged.
final class ResizingFeedCollectionView: NSCollectionView {
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        (collectionViewLayout as? MacFeedMasonryLayout)?.widthSettled()
    }
}

final class MacFeedMasonryLayout: NSCollectionViewLayout {
    /// The height of entry `i` at a column width.
    var height: ((Int, CGFloat) -> CGFloat)?
    /// How much of that is the media: it follows the width exactly on every frame of a resize.
    var mediaHeight: ((Int, CGFloat) -> CGFloat)?
    /// What each card has besides its media, from the last full measure. Its text is not measured
    /// again while the width is moving (too slow for every card on every frame).
    private var captions: [CGFloat] = []
    private var plan: FeedMasonry?
    private var dirty = true
    private var passes = 0

    /// The entries changed (new order, other text, grouping): heights are read again.
    func invalidateHeights() { dirty = true; invalidateLayout() }

    /// The width stopped moving: its text is measured again, and every card stays where it is.
    func widthSettled() { keepColumns = true; dirty = true; invalidateLayout() }
    private var keepColumns = false

    /// The columns are chosen once for a window's width: a sidebar opening or closing makes the
    /// cards wider or narrower and moves none of them to another column.
    private var chosenColumns: (windowWidth: CGFloat, density: Int, columns: Int)?
    private func columns(_ cv: NSCollectionView, width: CGFloat) -> Int {
        let density = LibraryPrefs.cardDensityLandscape
        if let c = chosenColumns, c.windowWidth == cv.window?.frame.width, c.density == density { return c.columns }
        let n = LibraryPrefs.feedColumns(width: width - 40, height: cv.enclosingScrollView?.contentSize.height ?? cv.bounds.height, base: 300, maxColumns: 6)
        if let w = cv.window?.frame.width { chosenColumns = (w, density, n) }
        return n
    }

    /// One card is this tall now. Returns how much a pass of the grid grew.
    func resize(item: Int, height: CGFloat) -> CGFloat {
        let grown = plan?.resize(item: item, height: height) ?? 0
        invalidateLayout()
        return grown
    }

    private func metrics(_ cv: NSCollectionView) -> FeedMasonry.Metrics {
        let width = cv.enclosingScrollView?.contentSize.width ?? cv.bounds.width
        return FeedMasonry.Metrics(width: width, columns: columns(cv, width: width), side: 20, columnGap: 16, rowGap: 18, top: 12, footer: 56,
                                   pixel: 1 / (cv.window?.backingScaleFactor ?? 2))
    }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        passes = cv.numberOfSections
        let count = passes > 0 ? cv.numberOfItems(inSection: 0) : 0
        let m = metrics(cv)
        if dirty || plan?.metrics != m || plan?.frames.count != count {
            let approximate = cv.inLiveResize && captions.count == count && mediaHeight != nil
            var measured = [CGFloat](repeating: 0, count: approximate ? 0 : count)
            plan = FeedMasonry(count: count, metrics: m, keeping: approximate || keepColumns ? plan : nil) { [weak self] i, w in
                guard let self else { return w * FeedCard.mediaRatio }
                let media = self.mediaHeight?(i, w)
                if approximate, let media { return self.captions[i] + media }
                let h = self.height?(i, w) ?? w * FeedCard.mediaRatio
                measured[i] = h - (media ?? h)
                return h
            }
            if !approximate { captions = measured }
            keepColumns = false
            dirty = false
        }
    }

    override var collectionViewContentSize: NSSize {
        NSSize(width: plan?.metrics.width ?? 0, height: (plan?.contentHeight(passes: passes) ?? 0) + 12)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard let plan else { return [] }
        let found = plan.elements(in: rect, passes: passes)
        var out = found.items.map { e -> NSCollectionViewLayoutAttributes in
            let a = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: e.item, section: e.pass))
            a.frame = plan.frame(item: e.item, pass: e.pass)
            return a
        }
        for s in found.footers { if let a = layoutAttributesForSupplementaryView(ofKind: NSCollectionView.elementKindSectionFooter, at: IndexPath(item: 0, section: s)) { out.append(a) } }
        return out
    }

    override func layoutAttributesForItem(at ip: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard let plan, ip.item < plan.frames.count, ip.section < passes else { return nil }
        let a = NSCollectionViewLayoutAttributes(forItemWith: ip)
        a.frame = plan.frame(item: ip.item, pass: ip.section)
        return a
    }

    override func layoutAttributesForSupplementaryView(ofKind kind: NSCollectionView.SupplementaryElementKind, at ip: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard let plan, ip.section < passes else { return nil }
        let a = NSCollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: ip)
        a.frame = plan.footerFrame(pass: ip.section)
        return a
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        guard let plan else { return true }
        return abs(newBounds.width - plan.metrics.width) > 0.5
    }

    override func invalidateLayout(with context: NSCollectionViewLayoutInvalidationContext) {
        // a batch update (cards removed, a pass appended) changes what is placed where
        if context.invalidateDataSourceCounts || context.invalidateEverything { dirty = true }
        super.invalidateLayout(with: context)
    }
}

/// Full-width divider at the end of the feed: "共 12 条帖子，已经到底".
final class MacFeedEnd: NSView, NSCollectionViewElement {
    static let id = NSUserInterfaceItemIdentifier("MacFeedEnd")
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        let left = NSBox(), right = NSBox()
        [left, right].forEach { $0.boxType = .separator; $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        setAccessibilityIdentifier("feedEnd")
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            left.centerYAnchor.constraint(equalTo: centerYAnchor), right.centerYAnchor.constraint(equalTo: centerYAnchor),
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24), left.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -12),
            right.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 12), right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(count: Int) {
        label.stringValue = "✓  " + L("feed.end.posts", count)
    }
}
