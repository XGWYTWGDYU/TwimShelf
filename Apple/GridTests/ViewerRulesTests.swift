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

    /// A card the viewer closes into that shows only in part stays where it is.
    func testAPartlyShownCardStays() {
        func scroll(_ top: CGFloat, _ height: CGFloat) -> CGFloat? { FeedReturn.scroll(top: top, height: height, visibleTop: 1000, visibleBottom: 1700) }
        for height in [CGFloat(300), 900] {
            for shown in stride(from: CGFloat(24), through: 300, by: 12) {
                XCTAssertNil(scroll(1000 - height + shown, height), "\(shown) of \(height) at the top")
                XCTAssertNil(scroll(1700 - shown, height), "\(shown) of \(height) at the bottom")
            }
        }
    }

    /// One out of sight is brought on screen.
    func testACardOutOfSightIsBroughtOnScreen() {
        for top in stride(from: CGFloat(0), through: 4000, by: 13) where top + 300 <= 1000 || top >= 1700 {
            guard let y = FeedReturn.scroll(top: top, height: 300, visibleTop: 1000, visibleBottom: 1700) else { XCTFail("\(top)"); continue }
            XCTAssertGreaterThanOrEqual(top, y)
            XCTAssertLessThanOrEqual(top + 300, y + 700)
        }
        // taller than the page: from its top
        XCTAssertEqual(FeedReturn.scroll(top: 5000, height: 900, visibleTop: 1000, visibleBottom: 1700), 4988)
    }

    /// The cards repeated below: the nearest one, not the first.
    func testTheNearestOfTheRepeatedCards() {
        XCTAssertEqual(FeedReturn.nearest([200, 5200, 10200], height: 300, visibleTop: 5000, visibleBottom: 5700), 1)
        XCTAssertEqual(FeedReturn.nearest([200], height: 300, visibleTop: 5000, visibleBottom: 5700), 0)
        XCTAssertNil(FeedReturn.nearest([], height: 300, visibleTop: 0, visibleBottom: 700))
    }
}
