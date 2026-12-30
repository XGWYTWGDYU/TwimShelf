import CoreGraphics
import Foundation

/// Geometry and the constants measured from the Photos app (see FINDINGS.md).
struct GridConfig {
    var width: CGFloat
    var height: CGFloat
    var scale: CGFloat
    var insetTop: CGFloat
    var insetBottom: CGFloat
    var count: Int

    /// Column counts the zoom settles on, densest first. Level index = position here.
    /// Measured on a phone in portrait: 5 / 3 / 1. Wider views (landscape, iPad, Mac windows)
    /// keep the three levels at about the same tile sizes (`columns(forWidth:)`).
    var columns: [Int] = [5, 3, 1]

    /// The levels for a width: 10 / 5 / 3 / 1 up to a large phone (Photos has the last three; the
    /// first is one more, with tiles half as large), then as many columns as keep
    /// the tiles about as big as the phone's (80 / 134 / 402 pt).
    /// The columns of a grid in a window: chosen once for a window's width, so a sidebar opening or
    /// closing beside the grid makes its tiles larger or smaller and moves none of them to another
    /// row or column, as in Photos. Only the window itself changing size chooses again.
    static func columns(forWidth w: CGFloat, windowWidth: CGFloat?) -> [Int] {
        guard let windowWidth else { return columns(forWidth: w) }
        if let chosen = windowColumns, chosen.width == windowWidth { return chosen.columns }
        let columns = columns(forWidth: w)
        windowColumns = (windowWidth, columns)
        return columns
    }
    nonisolated(unsafe) private static var windowColumns: (width: CGFloat, columns: [Int])?

    /// A wide iPad: larger tiles, five to a row.
    static func padColumns(windowWidth w: CGFloat) -> [Int] { w > 700 ? [16, 8, 5, 3] : [10, 5, 3, 2] }

    static func columns(forWidth w: CGFloat) -> [Int] {
        guard w > 500 else { return [10, 5, 3, 1] }
        let one = max(1, Int((w / 402).rounded()))
        let three = max(one + 1, Int((w / 134).rounded()))
        let five = max(three + 1, Int((w / 80.4).rounded()))
        return [five * 2, five, three, one]
    }

    /// The level a grid was left at. (Under the older key they were counted without the densest one.)
    static func savedLevel(_ key: String) -> Int {
        let d = UserDefaults.standard
        return d.object(forKey: key + ".step") as? Int ?? (d.object(forKey: key + ".level") as? Int ?? 1) + 1
    }

    // MARK: measured constants

    static let gapPixelsAt3x: CGFloat = 5
    static let cornerRadius: CGFloat = 2.5
    /// Direction-latched layer switch thresholds, as log-fractions between adjacent rest sides.
    static let upFraction: [CGFloat] = [0.118, 0.423]     // 5→3, 3→1 (while zooming in)
    static let downFraction: [CGFloat] = [0.931, 0.893]   // 3→5, 1→3 (while zooming out)
    /// Cross-fade progress rate: base + gain·|d ln(side)/dt| per second; layer alpha = progress².
    static let fadeBase: CGFloat = 1.0
    static let fadeGain: CGFloat = 0.9
    /// The cross-fade is never further behind the size than this many seconds (a frame of 60).
    static let fadeCatchUp: CGFloat = 1.0 / 60
    /// Rubber band below the 5-column side (log space).
    static let rubberC: CGFloat = 0.467
    static let rubberDepth: CGFloat = 0.0566
    /// Hard limit above the 1-column side.
    static let maxSideFactor: CGFloat = 1.2214
    /// Critically damped settle spring on ln(raw side).
    static let springOmega: CGFloat = 12
    /// How far a release velocity carries on when deciding the final layer: a scroll view's own
    /// deceleration (0.992 per ms), 0.992 / (1 − 0.992) ms.
    static let releaseProjection: CGFloat = 0.124
    /// Growth or shrinking that is meant as a step even when the fingers rested before lifting.
    static let stepIntent: CGFloat = 0.10
    /// Seconds in which what stands above the pictures takes its new place after a zoom.
    static let headerGlide: CGFloat = 0.25
    /// The side follows the fingers over about two frames, which takes the jitter out.
    static let pinchSmoothing: CGFloat = 1 / 30
    /// A trackpad's pinch counts half.
    static let trackpadDamping: CGFloat = 0.5

    /// In filmstrips the room between media is part of their layout (`FilmstripSizes`): a cell is its
    /// share of the width.
    var strips = false

    var gap: CGFloat { strips ? 0 : max(1, (Self.gapPixelsAt3x * scale / 3).rounded()) / scale }
    var levels: Int { columns.count }

    /// Tiles of exactly the width's share (1) or of whole pixels (0). On the Mac, whose sidebar
    /// resizes the grid continuously, always exact: whole pixels grow in steps, and going back to
    /// them when the sidebar stops moves every tile once more.
    var exactness: CGFloat = 0

    func side(_ level: Int) -> CGFloat {
        let n = CGFloat(columns[level])
        let exact = (width - gap * (n - 1)) / n
        let whole = floor(exact * scale) / scale
        if strips { return max(exact, 1) }
        // (at least a point: a view not laid out yet has no width, and zooming divides by this)
        return max(whole + (exact - whole) * exactness, 1)
    }

    func pitch(_ level: Int) -> CGFloat { side(level) + gap }

    /// The thresholds were measured for the last two switches; the denser ones go as the first of them.
    private func measured(_ level: Int) -> Int { max(0, level - (levels - Self.upFraction.count - 1)) }

    /// Side above which zooming in latches level+1.
    func up(_ level: Int) -> CGFloat {
        side(level) * pow(side(level + 1) / side(level), Self.upFraction[measured(level)])
    }

    /// Side below which zooming out latches `level` again (coming from level+1).
    func down(_ level: Int) -> CGFloat {
        side(level) * pow(side(level + 1) / side(level), Self.downFraction[measured(level)])
    }

    var minSide: CGFloat { side(0) }
    var maxSide: CGFloat { side(levels - 1) * Self.maxSideFactor }

    // MARK: resting layout

    func rows(level: Int, phase: Int) -> Int {
        let n = columns[level]
        return (count + phase + n - 1) / n
    }

    func contentHeight(level: Int, phase: Int) -> CGFloat {
        count == 0 ? 0 : CGFloat(rows(level: level, phase: phase)) * pitch(level) - gap
    }

    func maxOffset(level: Int, phase: Int) -> CGFloat {
        max(0, contentHeight(level: level, phase: phase) + insetTop + insetBottom - height)
    }

    /// Phase that makes the last row full.
    func bottomPhase(_ level: Int) -> Int {
        let n = columns[level]
        return (n - count % n) % n
    }

    func cell(of index: Int, level: Int, phase: Int) -> (col: Int, row: Int) {
        let n = columns[level]
        let k = index + phase
        return (k % n, k / n)
    }

    /// Displayed side for a raw (finger-driven) side: rubber band below, hard stop above.
    func displaySide(lnRaw: CGFloat) -> CGFloat {
        let raw = exp(lnRaw)
        if raw < minSide {
            let u = log(minSide / raw)
            let d = Self.rubberDepth
            return minSide * exp(-d * (1 - 1 / (Self.rubberC * u / d + 1)))
        }
        return min(raw, maxSide)
    }
}

struct RestState: Equatable {
    var level: Int
    var phase: Int
    /// Scroll offset: content y shown at the top inset line.
    var offset: CGFloat
}

@inline(__always) func clampf(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat { min(max(v, lo), hi) }
@inline(__always) func posmod(_ a: Int, _ n: Int) -> Int { ((a % n) + n) % n }
