import UIKit

/// The 浏览 grid: cards as tall as their content in columns (as many as the width allows, each
/// card in the shortest column), and the footer at the end.
/// The placement is `FeedMasonry` (shared with the Mac).
final class FeedMasonryLayout: UICollectionViewLayout {
    /// The exact height of entry `i` at a column width.
    var height: ((Int, CGFloat) -> CGFloat)?
    /// Builds a per-pass fast sizer (cached exact height if available, otherwise O(len) estimate)
    /// so trait/cache-bucket setup runs once per layout pass instead of once per card.
    var makeFastSizer: ((CGFloat) -> ((Int) -> (height: CGFloat, exact: Bool)))?
    /// Called after `prepare()` finishes a layout that used any estimated heights, so the caller
    /// can populate exact heights off the main thread.
    var onApproximatePlan: ((CGFloat) -> Void)?
    private var plan: FeedMasonry?
    private var dirty = true
    private var passes = 0

    var currentColumnWidth: CGFloat { plan?.metrics.columnWidth ?? 0 }

    /// The entries changed (new order, other text, grouping): heights are read again.
    func invalidateHeights() { dirty = true; invalidateLayout() }

    /// One card is this tall now. Returns how much a pass of the grid grew.
    func resize(item: Int, height: CGFloat) -> CGFloat {
        let grown = plan?.resize(item: item, height: height) ?? 0
        invalidateLayout()
        return grown
    }

    /// The width the cards may use: the view less its safe area at the sides (a floating tab
    /// rail, a notch in landscape), which the collection view adds to its content insets.
    private func usableWidth(_ cv: UICollectionView) -> CGFloat {
        max(0, cv.bounds.width - cv.adjustedContentInset.left - cv.adjustedContentInset.right)
    }

    private func metrics(_ cv: UICollectionView) -> FeedMasonry.Metrics {
        let width = usableWidth(cv)
        let columns = LibraryPrefs.feedColumns(width: width, height: cv.bounds.height, base: 400, maxColumns: 4)
        return FeedMasonry.Metrics(width: width, columns: columns, side: width > 700 ? 24 : 12, columnGap: 14, rowGap: 18, footer: FeedEndView.height)
    }

    /// Builds `plan` for the current `collectionView` metrics, computes the anchored target scroll Y
    /// for `anchor`, refines ONLY the visible cards around that target Y synchronously (< 0.5 ms),
    /// and returns the clamped target `contentOffset.y`.
    func prepareAnchored(anchor: (ip: IndexPath, screenOffset: CGFloat)?, restingAtTop: Bool) -> CGFloat {
        guard let cv = collectionView else { return 0 }
        let minY = -cv.adjustedContentInset.top
        passes = cv.numberOfSections
        let count = passes > 0 ? cv.numberOfItems(inSection: 0) : 0
        let m = metrics(cv)

        let needsBuild = dirty || plan?.metrics != m || plan?.frames.count != count
        var built: FeedMasonry
        var hadApproximate = false
        if needsBuild {
            let keeping: FeedMasonry? = (!dirty && plan?.frames.count == count && plan?.metrics.columns == m.columns) ? plan : nil
            if let makeFastSizer {
                let sizer = makeFastSizer(m.columnWidth)
                built = FeedMasonry(count: count, metrics: m, keeping: keeping) { i, _ in
                    let r = sizer(i)
                    if !r.exact { hadApproximate = true }
                    return r.height
                }
            } else {
                built = FeedMasonry(count: count, metrics: m, keeping: keeping) { [weak self] i, w in
                    self?.height?(i, w) ?? w * 1.25
                }
            }
        } else {
            built = plan!
        }

        func computeTargetY(in masonry: FeedMasonry) -> CGFloat {
            let contentH = masonry.contentHeight(passes: passes)
            let maxY = max(minY, contentH - cv.bounds.height + cv.adjustedContentInset.bottom)
            if restingAtTop { return minY }
            if let anchor, anchor.ip.item < masonry.frames.count, anchor.ip.section < passes {
                let frame = masonry.frame(item: anchor.ip.item, pass: anchor.ip.section)
                return max(minY, min(maxY, frame.minY - anchor.screenOffset))
            }
            return max(minY, min(maxY, cv.contentOffset.y))
        }

        var targetY = computeTargetY(in: built)
        if hadApproximate, let exactHeight = height, count > 0, m.columnWidth > 0 {
            let visRect = CGRect(x: 0, y: targetY, width: max(1, m.width), height: cv.bounds.height).insetBy(dx: 0, dy: -cv.bounds.height * 0.35)
            let visible = built.elements(in: visRect, passes: passes).items
            var seen = Set<Int>()
            for e in visible where seen.insert(e.item).inserted {
                let exact = exactHeight(e.item, m.columnWidth)
                built.resize(item: e.item, height: exact)
            }
            targetY = computeTargetY(in: built)
        }

        if needsBuild {
            plan = built
            dirty = false
            invalidateLayout()
            if hadApproximate, m.columnWidth > 0 {
                let colW = m.columnWidth
                DispatchQueue.main.async { [weak self] in
                    self?.onApproximatePlan?(colW)
                }
            }
        }
        return targetY
    }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        passes = cv.numberOfSections
        let count = passes > 0 ? cv.numberOfItems(inSection: 0) : 0
        let m = metrics(cv)
        guard dirty || plan?.metrics != m || plan?.frames.count != count else { return }

        let keeping: FeedMasonry? = (!dirty && plan?.frames.count == count && plan?.metrics.columns == m.columns) ? plan : nil
        var hadApproximate = false
        var built: FeedMasonry
        if let makeFastSizer {
            let sizer = makeFastSizer(m.columnWidth)
            built = FeedMasonry(count: count, metrics: m, keeping: keeping) { i, _ in
                let r = sizer(i)
                if !r.exact { hadApproximate = true }
                return r.height
            }
        } else {
            built = FeedMasonry(count: count, metrics: m, keeping: keeping) { [weak self] i, w in
                self?.height?(i, w) ?? w * 1.25
            }
        }

        // Immediately refine just the currently visible items synchronously (< 0.5 ms) so on-screen
        // cards have exact caption heights on frame 0 with zero visual jump.
        if hadApproximate, let exactHeight = height, count > 0, m.columnWidth > 0 {
            let visRect = CGRect(origin: cv.contentOffset, size: cv.bounds.size).insetBy(dx: 0, dy: -cv.bounds.height * 0.35)
            let visible = built.elements(in: visRect, passes: passes).items
            var seen = Set<Int>()
            for e in visible where seen.insert(e.item).inserted {
                let exact = exactHeight(e.item, m.columnWidth)
                built.resize(item: e.item, height: exact)
            }
        }

        plan = built
        dirty = false

        if hadApproximate, m.columnWidth > 0 {
            let colW = m.columnWidth
            DispatchQueue.main.async { [weak self] in
                self?.onApproximatePlan?(colW)
            }
        }
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: collectionView.map(usableWidth) ?? 0, height: plan?.contentHeight(passes: passes) ?? 0)
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard let plan else { return [] }
        let found = plan.elements(in: rect, passes: passes)
        var out = found.items.map { e -> UICollectionViewLayoutAttributes in
            let a = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: e.item, section: e.pass))
            a.frame = plan.frame(item: e.item, pass: e.pass)
            return a
        }
        for s in found.footers { if let a = layoutAttributesForSupplementaryView(ofKind: FeedEndView.kind, at: IndexPath(item: 0, section: s)) { out.append(a) } }
        return out
    }

    override func layoutAttributesForItem(at ip: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let plan, ip.item < plan.frames.count, ip.section < passes else { return nil }
        let a = UICollectionViewLayoutAttributes(forCellWith: ip)
        a.frame = plan.frame(item: ip.item, pass: ip.section)
        return a
    }

    override func layoutAttributesForSupplementaryView(ofKind kind: String, at ip: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let plan, ip.section < passes else { return nil }
        let a = UICollectionViewLayoutAttributes(forSupplementaryViewOfKind: kind, with: ip)
        a.frame = plan.footerFrame(pass: ip.section)
        return a
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        guard let cv = collectionView else { return false }
        return abs(newBounds.width - cv.bounds.width) > 0.5
    }

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
        // a batch update (cards removed, a pass appended) changes what is placed where
        if context.invalidateDataSourceCounts || context.invalidateEverything { dirty = true }
        super.invalidateLayout(with: context)
    }
}

/// Full-width divider at the end of the feed: "共 12 条帖子，已经到底".
final class FeedEndView: UICollectionReusableView {
    static let kind = "feed-end"
    static let height: CGFloat = 64
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let left = UIView(), right = UIView()
        [left, right].forEach { $0.backgroundColor = .separator; $0.translatesAutoresizingMaskIntoConstraints = false; addSubview($0) }
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        isAccessibilityElement = true
        accessibilityIdentifier = "feedEnd"
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            left.centerYAnchor.constraint(equalTo: centerYAnchor), right.centerYAnchor.constraint(equalTo: centerYAnchor),
            left.heightAnchor.constraint(equalToConstant: 1), right.heightAnchor.constraint(equalToConstant: 1),
            left.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24), left.trailingAnchor.constraint(equalTo: label.leadingAnchor, constant: -12),
            right.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 12), right.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(count: Int) {
        let a = NSMutableAttributedString(attachment: NSTextAttachment(image: UIImage(systemName: "checkmark.circle")!.withTintColor(.secondaryLabel)))
        a.append(NSAttributedString(string: "  " + L("feed.end.posts", count)))
        label.attributedText = a
        accessibilityLabel = label.text
    }
}
