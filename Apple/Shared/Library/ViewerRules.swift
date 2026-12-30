import Foundation

/// What the media viewer does, apart from how it is drawn: the same on iPhone, iPad and Mac.
enum ViewerRules {
    /// The post's media are not turned while its tags are open: the tags belong to the one on screen.
    static func canTurnPages(tagsOpen: Bool) -> Bool { !tagsOpen }

    enum Escape { case closeTags, closeViewer }
    /// Esc puts the tags away first, then the viewer.
    static func escape(tagsOpen: Bool) -> Escape { tagsOpen ? .closeTags : .closeViewer }

    // MARK: Where the media is among its post's

    enum Strip { case none, squares, dots }
    /// More squares than this would not fit a phone's width.
    static let maxSquares = 7
    /// One media shows nothing; a few photos are small squares; many, or any video, dots.
    static func strip(videos: [Bool]) -> Strip {
        if videos.count < 2 { return .none }
        return videos.count <= maxSquares && !videos.contains(true) ? .squares : .dots
    }

    // MARK: The controls going while a video plays

    static let restAfter: TimeInterval = 2
    /// Everything stays while there is something to do with it: only over a video that plays, with
    /// its text closed and no tags beside it, do the controls go.
    static func controlsStay(videoPlaying: Bool, scrubbing: Bool, tagsOpen: Bool, textOpen: Bool) -> Bool {
        !videoPlaying || scrubbing || tagsOpen || textOpen
    }

    // MARK: Where things go in a window

    /// The width of the tags beside the media. A narrow window gives them less, never the media nothing.
    static func tagsWidth(available: CGFloat) -> CGFloat { min(300, max(220, (available * 0.45).rounded())) }

    /// The video's bar in a media area this wide.
    static func barWidth(media: CGFloat) -> CGFloat { min(520, max(0, media - 40)) }

    struct TextPlace: Equatable {
        /// The most the text may take of the width.
        var width: CGFloat
        /// It stands above the bar instead of beside it.
        var aboveBar: Bool
    }
    /// The post's text at the bottom left: beside the bar where there is room for it, else above.
    static func text(media: CGFloat, bar: CGFloat?) -> TextPlace {
        guard let bar else { return TextPlace(width: 680, aboveBar: false) }
        let beside = (media - bar) / 2 - 20 - 24
        return beside >= 260 ? TextPlace(width: min(680, beside), aboveBar: false) : TextPlace(width: 680, aboveBar: true)
    }
}

/// Bringing a card back on screen for the media the viewer closes on.
enum FeedReturn {
    /// Less of a media than this on screen, and it counts as out of sight.
    private static let sliver: CGFloat = 24

    /// Where the page has to begin so that the media (at `top`, `height` tall) is on screen; nil
    /// when some of it is already: the page then stays as it was left, and the media goes back into
    /// the part of it that shows. As little as possible is scrolled; one taller than the page shows
    /// from its top.
    static func scroll(top: CGFloat, height: CGFloat, visibleTop: CGFloat, visibleBottom: CGFloat, margin: CGFloat = 12) -> CGFloat? {
        let room = visibleBottom - visibleTop
        guard room > 0, min(top + height, visibleBottom) - max(top, visibleTop) < min(sliver, height) else { return nil }
        if height + margin * 2 > room || top < visibleTop { return top - margin }
        return top + height + margin - room
    }

    /// The cards come again and again, pass after pass: which of a media's places (their tops) is
    /// nearest to what is on screen.
    static func nearest(_ tops: [CGFloat], height: CGFloat, visibleTop: CGFloat, visibleBottom: CGFloat) -> Int? {
        let middle = (visibleTop + visibleBottom) / 2
        return tops.indices.min { abs(tops[$0] + height / 2 - middle) < abs(tops[$1] + height / 2 - middle) }
    }
}
