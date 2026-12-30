import XCTest

/// The tags of the media on screen: a sheet on iPhone and an upright iPad, beside the media on an
/// iPad held sideways. Nothing turns while they are open.
/// Run with TEST_RUNNER_TL_LIBRARY_DIR: a synthetic library with a post of a few photos and a
/// video (it is written to).
final class ViewerTagsUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        for k in ["TL_IMPORT_DIR", "TL_LIBRARY_DIR"] { if let v = ProcessInfo.processInfo.environment[k] { app.launchEnvironment[k] = v } }
        app.launchEnvironment["TL_RESET_UI_STATE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
    }
    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    /// The one that can be touched (the pages either side have the same buttons).
    private func shown(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).allElementsBoundByIndex.first { $0.isHittable } ?? el(id)
    }
    private func snap(_ name: String) { let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a) }
    private func gone(_ e: XCUIElement) -> Bool { e.waitForNonExistence(timeout: 4) }
    private var counter: String { el("photoCounter").label }

    private func openGrid(_ kind: String, _ tile: String, _ index: Int = 0) {
        let label = NSPredicate(format: "label IN {'资料库', '文件夹'}")
        let bar = app.tabBars.buttons.matching(label).firstMatch
        let tab = bar.waitForExistence(timeout: 6) ? bar : app.descendants(matching: .button).matching(label).firstMatch
        if tab.exists { tab.tap() }
        XCTAssertTrue(el(kind).waitForExistence(timeout: 6), kind)
        el(kind).tap()
        let t = app.descendants(matching: .any).matching(identifier: tile).element(boundBy: index)
        XCTAssertTrue(t.waitForExistence(timeout: 6))
        t.tap()
        XCTAssertTrue(el("photoViewer").waitForExistence(timeout: 5))
    }

    /// Sweeps over the media, in the part the tags leave free.
    private func sweep(_ from: CGFloat, _ to: CGFloat) {
        let y: CGFloat = 0.3
        app.coordinate(withNormalizedOffset: CGVector(dx: from, dy: y)).press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: to, dy: y)), withVelocity: .fast, thenHoldForDuration: 0)
        usleep(900_000)
    }

    func testPhotoTagsInASheet() {
        openGrid("kind-photo", "grid-photo", 1)
        XCTAssertTrue(el("photoCounter").waitForExistence(timeout: 4), "a post of several photos")
        let first = counter
        snap("photo")
        let tags = el("photoGlassTags")
        let before = Int(tags.value as? String ?? "") ?? -1
        XCTAssertGreaterThanOrEqual(before, 0)
        tags.tap()
        let field = el("viewerTagField")
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        sleep(1)
        snap("photo-tags")
        XCTAssertFalse(el("photoCounter").exists, "the strip goes while the tags are open")
        sweep(0.6, 0.1)
        snap("photo-tags-swept")

        field.tap()
        let name = "t\(Int(Date().timeIntervalSince1970) % 100000)"
        field.typeText(name + "\n")
        XCTAssertTrue(el("viewerTagDelete-" + name).waitForExistence(timeout: 4))
        XCTAssertEqual(tags.value as? String, "\(before + 1)")
        snap("photo-tags-added")
        el("viewerTagDelete-" + name).tap()
        XCTAssertTrue(gone(el("viewerTagDelete-" + name)))
        el("viewerTagsUndo").tap()
        XCTAssertTrue(el("viewerTagDelete-" + name).waitForExistence(timeout: 4))
        el("viewerTagDelete-" + name).tap()
        XCTAssertTrue(gone(el("viewerTagDelete-" + name)))
        XCTAssertEqual(tags.value as? String, "\(before)")

        el("viewerTagsClose").tap()
        XCTAssertTrue(gone(field))
        XCTAssertTrue(el("photoCounter").waitForExistence(timeout: 4))
        XCTAssertEqual(counter, first, "nothing was turned while the tags were open")
        sweep(0.85, 0.15)
        XCTAssertNotEqual(counter, first, "and pages turn again")
        snap("photo-after")

        // swept down
        tags.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        sleep(1)
        let h = el("viewerTagsClose").frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: h.minY)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        XCTAssertTrue(gone(field))
        XCTAssertTrue(el("photoCounter").waitForExistence(timeout: 4))
        snap("photo-swept-closed")

        // the way back works with the tags open too
        tags.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        sleep(1)
        el("photoClose").tap()
        XCTAssertTrue(gone(el("photoViewer")))
        snap("photo-closed")
    }

    func testVideoTagsAndPlayback() {
        openGrid("kind-video", "grid-video")
        XCTAssertTrue(el("playerTags").waitForExistence(timeout: 5))
        sleep(1)
        snap("video")
        shown("playerTags").tap()
        XCTAssertTrue(el("viewerTagField").waitForExistence(timeout: 4))
        sleep(1)
        snap("video-tags")
        let time = shown("time").label
        sleep(2)
        XCTAssertNotEqual(shown("time").label, time, "it plays on")
        // its controls are above the sheet, and answer (XCTest calls nothing behind a sheet hittable)
        let play = shown("playPause").frame
        XCTAssertLessThan(play.maxY, el("viewerTagsClose").frame.minY)
        let press = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: play.midX, dy: play.midY))
        press.tap()
        usleep(500_000)
        let paused = shown("time").label
        sleep(2)
        XCTAssertEqual(shown("time").label, paused, "paused")
        press.tap()
        sweep(0.6, 0.1)
        snap("video-tags-swept")
        el("viewerTagsClose").tap()
        XCTAssertTrue(gone(el("viewerTagField")))
        sleep(1)
        snap("video-after")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        snap("video-landscape")
        shown("playerTags").tap()
        XCTAssertTrue(el("viewerTagField").waitForExistence(timeout: 4))
        sleep(1)
        snap("video-landscape-tags")
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        snap("video-turned-back")
        XCTAssertTrue(el("viewerTagField").waitForExistence(timeout: 4), "the same tags, after turning")
        el("viewerTagsClose").tap()
        XCTAssertTrue(gone(el("viewerTagField")))
        shown("playerClose").tap()
        XCTAssertTrue(gone(el("photoViewer")))
    }

    /// An iPad held sideways: beside the media; upright: under it.
    func testTurningAnIPad() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "an iPad's")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(1)
        openGrid("kind-photo", "grid-photo", 1)
        XCTAssertTrue(el("photoCounter").waitForExistence(timeout: 4))
        el("photoGlassTags").tap()
        let field = el("viewerTagField")
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        sleep(1)
        snap("pad-beside")
        XCTAssertGreaterThan(field.frame.minX, el("photoGlassTags").frame.maxX, "beside the media")
        XCUIDevice.shared.orientation = .portrait
        sleep(2)
        snap("pad-upright")
        XCTAssertGreaterThan(field.frame.minY, el("photoGlassTags").frame.maxY, "under the media")
        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        XCTAssertGreaterThan(field.frame.minX, el("photoGlassTags").frame.maxX, "and beside it again")
        el("viewerTagsClose").tap()
        XCTAssertTrue(gone(field))
        XCTAssertTrue(el("photoCounter").waitForExistence(timeout: 4))
        snap("pad-closed")
        el("photoClose").tap()
        XCTAssertTrue(gone(el("photoViewer")))
    }

    /// From a card of 浏览, turned to the next one and closed there.
    func testFromBrowse() {
        let media = el("media-photo")
        XCTAssertTrue(media.waitForExistence(timeout: 6))
        media.tap()
        XCTAssertTrue(el("photoGlassTags").waitForExistence(timeout: 5))
        sleep(1)
        snap("browse-open")
        el("photoGlassTags").tap()
        XCTAssertTrue(el("viewerTagField").waitForExistence(timeout: 4))
        sleep(1)
        snap("browse-tags")
        el("viewerTagsClose").tap()
        XCTAssertTrue(gone(el("viewerTagField")))
        sweep(0.85, 0.15)
        snap("browse-turned")
        (el("photoClose").isHittable ? el("photoClose") : shown("playerClose")).tap()
        XCTAssertTrue(gone(el("photoViewer")))
        sleep(1)
        snap("browse-closed")
    }
}
