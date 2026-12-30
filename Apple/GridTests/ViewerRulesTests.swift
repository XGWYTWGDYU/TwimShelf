import XCTest

final class ViewerRulesTests: XCTestCase {
    func testNothingTurnsWhileTheTagsAreOpen() {
        XCTAssertTrue(ViewerRules.canTurnPages(tagsOpen: false))
        XCTAssertFalse(ViewerRules.canTurnPages(tagsOpen: true))
    }

    func testEscClosesTheTagsBeforeTheViewer() {
        XCTAssertEqual(ViewerRules.escape(tagsOpen: true), .closeTags)
        XCTAssertEqual(ViewerRules.escape(tagsOpen: false), .closeViewer)
    }

    func testSquaresForAFewPhotosAndDotsForTheRest() {
        XCTAssertEqual(ViewerRules.strip(videos: [false]), .none)
        XCTAssertEqual(ViewerRules.strip(videos: [true]), .none)
        XCTAssertEqual(ViewerRules.strip(videos: [false, false]), .squares)
        XCTAssertEqual(ViewerRules.strip(videos: Array(repeating: false, count: 7)), .squares)
        XCTAssertEqual(ViewerRules.strip(videos: Array(repeating: false, count: 8)), .dots)
        XCTAssertEqual(ViewerRules.strip(videos: [false, true]), .dots)
    }

    func testTheControlsGoOnlyOverAPlayingVideoWithNothingOpen() {
        XCTAssertFalse(ViewerRules.controlsStay(videoPlaying: true, scrubbing: false, tagsOpen: false, textOpen: false))
        XCTAssertTrue(ViewerRules.controlsStay(videoPlaying: false, scrubbing: false, tagsOpen: false, textOpen: false))
        XCTAssertTrue(ViewerRules.controlsStay(videoPlaying: true, scrubbing: true, tagsOpen: false, textOpen: false))
        XCTAssertTrue(ViewerRules.controlsStay(videoPlaying: true, scrubbing: false, tagsOpen: true, textOpen: false))
        XCTAssertTrue(ViewerRules.controlsStay(videoPlaying: true, scrubbing: false, tagsOpen: false, textOpen: true))
    }

    func testTheTagsAreBesideTheMediaOnlyOnAnIPadHeldSideways() {
        XCTAssertTrue(ViewerRules.tagsBeside(size: CGSize(width: 1194, height: 834), isPad: true))
        XCTAssertFalse(ViewerRules.tagsBeside(size: CGSize(width: 834, height: 1194), isPad: true))
        XCTAssertFalse(ViewerRules.tagsBeside(size: CGSize(width: 600, height: 500), isPad: true))
        XCTAssertFalse(ViewerRules.tagsBeside(size: CGSize(width: 956, height: 440), isPad: false))
    }

    /// At every width, the text is above the bar or ends before it.
    func testTheTextNeverRunsUnderTheBar() {
        for media in stride(from: CGFloat(200), through: 3000, by: 7) {
            let bar = ViewerRules.barWidth(media: media)
            XCTAssertLessThanOrEqual(bar, media)
            let text = ViewerRules.text(media: media, bar: bar)
            if !text.aboveBar { XCTAssertLessThan(20 + text.width, (media - bar) / 2) }
        }
        XCTAssertFalse(ViewerRules.text(media: 400, bar: nil).aboveBar)
    }

    func testTheTagsLeaveRoomForTheMedia() {
        for available in stride(from: CGFloat(500), through: 3000, by: 7) {
            let tags = ViewerRules.tagsWidth(available: available)
            XCTAssertLessThanOrEqual(tags, 300)
            XCTAssertGreaterThanOrEqual(available - tags, available / 2)
        }
    }

    /// The card a viewer closes into is on screen afterwards, and nothing scrolls when it is already.
    func testTheCardIsBroughtOnScreen() {
        func check(_ top: CGFloat, _ height: CGFloat) {
            let visible: ClosedRange<CGFloat> = 1000...1700
            guard let y = FeedReturn.scroll(top: top, height: height, visibleTop: visible.lowerBound, visibleBottom: visible.upperBound) else {
                return XCTAssertTrue(top >= 1000 && top + height <= 1700, "\(top)")
            }
            XCTAssertGreaterThanOrEqual(top, y)
            XCTAssertLessThanOrEqual(top + height, y + 700)
        }
        for top in stride(from: CGFloat(0), through: 4000, by: 13) { check(top, 300) }
        // taller than the page: from its top
        XCTAssertEqual(FeedReturn.scroll(top: 5000, height: 900, visibleTop: 1000, visibleBottom: 1700), 4988)
        XCTAssertNil(FeedReturn.scroll(top: 900, height: 900, visibleTop: 1000, visibleBottom: 1700))
    }
}
