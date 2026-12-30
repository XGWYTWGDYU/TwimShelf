import XCTest

/// The filmstrip layout of the grids (关于 → 试验性功能). Run with TEST_RUNNER_TL_LIBRARY_DIR: a synthetic
/// library in which a post has a few photos.
final class FilmstripUITests: XCTestCase {
    var app: XCUIApplication!

    private func launch(on: Bool) {
        continueAfterFailure = false
        app = XCUIApplication()
        for k in ["TL_LIBRARY_DIR", "TL_CLOSE_SLOW"] { if let v = ProcessInfo.processInfo.environment[k] { app.launchEnvironment[k] = v } }
        app.launchEnvironment["TL_RESET_UI_STATE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if on { app.launchArguments += ["-grid.filmstrips", "YES"] }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    private func snap(_ name: String) { let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a) }
    private func tab(_ names: String...) {
        let label = NSPredicate(format: "label IN %@", names)
        let bar = app.tabBars.buttons.matching(label).firstMatch
        (bar.waitForExistence(timeout: 6) ? bar : app.descendants(matching: .button).matching(label).firstMatch).tap()
    }
    private func tile(_ i: Int, of n: Int) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'grid-photo' AND label ENDSWITH %@", "帖子第 \(i) 张，共 \(n) 张")).firstMatch
    }
    private func openPhotos() {
        tab("资料库", "文件夹")
        XCTAssertTrue(el("kind-photo").waitForExistence(timeout: 6))
        el("kind-photo").tap()
        XCTAssertTrue(el("grid-photo").waitForExistence(timeout: 6))
        sleep(1)
    }
    private func several() throws -> Int {
        try XCTUnwrap((3...9).first { tile(1, of: $0).exists && tile(3, of: $0).exists }, "a post of three photos on the screen")
    }

    /// Off at first; turned on in 关于, the grid that is already open changes.
    func testTheSwitch() throws {
        launch(on: false)
        openPhotos()
        XCTAssertFalse(tile(2, of: 4).exists)
        snap("off")
        tab("设置")
        let about = app.staticTexts["关于"].firstMatch
        for _ in 0..<4 where !about.isHittable { app.swipeUp() }
        about.tap()
        let title = app.staticTexts["胶卷条布局"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let s = app.cells.containing(.staticText, identifier: "胶卷条布局").switches.firstMatch
        XCTAssertEqual(s.value as? String, "0", "off unless turned on")
        snap("about")
        s.tap()
        tab("资料库", "文件夹")
        XCTAssertTrue(tile(2, of: 4).waitForExistence(timeout: 5))
        sleep(1)
        snap("on")
        tab("设置")
        s.tap()
        tab("资料库", "文件夹")
        XCTAssertTrue(tile(2, of: 4).waitForNonExistence(timeout: 5))
    }

    /// Opened on the first photo of a post, turned to the third, closed: it goes to the third's own place.
    func testClosingOnTheThirdPhotoOfAPost() throws {
        launch(on: true)
        openPhotos()
        snap("rest")
        let n = try several(), third = tile(3, of: n).frame
        XCTAssertNotEqual(tile(1, of: n).frame, third)
        tile(1, of: n).tap()
        XCTAssertTrue(el("photoViewer").waitForExistence(timeout: 5))
        sleep(1)
        for _ in 0..<2 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.3)).press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.3)), withVelocity: .fast, thenHoldForDuration: 0)
            usleep(900_000)
        }
        snap("third")
        el("photoClose").tap()
        XCTAssertTrue(el("photoViewer").waitForNonExistence(timeout: 12))
        sleep(1)
        snap("closed")
        XCTAssertEqual(tile(3, of: n).frame.minX, third.minX, accuracy: 1)
    }

    func testChoosingAndTheMenuAreForOneMedia() throws {
        launch(on: true)
        openPhotos()
        let n = try several()
        el("gridSelect").tap()
        tile(1, of: n).tap()
        tile(2, of: n).tap()
        XCTAssertTrue(app.staticTexts["已选择 2 个媒体"].waitForExistence(timeout: 3), "two media, not two posts")
        snap("selected")
        el("gridSelectDone").tap()
        sleep(1)
        tile(2, of: n).press(forDuration: 1.2)
        let trash = app.buttons["将这张媒体移到回收站"].firstMatch
        XCTAssertTrue(trash.waitForExistence(timeout: 4))
        snap("menu")
        let share = app.buttons["分享"].firstMatch
        if trash.frame.maxY > app.frame.maxY - 40 { share.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.2))) }
        trash.tap()
        XCTAssertTrue(tile(1, of: n - 1).waitForExistence(timeout: 5), "only that one went")
        sleep(1)
        snap("one-gone")
    }

    /// Through the levels; the pictures between are in the recording.
    func testPinching() throws {
        launch(on: true)
        openPhotos()
        // (on the photos themselves: at the edges of the page the fingers would be on the tab bar)
        func middle() throws -> XCUIElement {
            let c = CGPoint(x: app.frame.midX, y: app.frame.midY)
            let all = app.descendants(matching: .any).matching(identifier: "grid-photo").allElementsBoundByIndex
            return try XCTUnwrap(all.min { hypot($0.frame.midX - c.x, $0.frame.midY - c.y) < hypot($1.frame.midX - c.x, $1.frame.midY - c.y) })
        }
        func pinch(_ scale: CGFloat, _ name: String) throws -> CGFloat {
            try middle().pinch(withScale: scale, velocity: scale < 1 ? -0.6 : 2)
            sleep(1)
            snap(name)
            return try middle().frame.width
        }
        let start = try middle().frame.width
        let large = try pinch(3, "larger")
        XCTAssertGreaterThan(large, start * 1.3)
        let small = try pinch(0.3, "smaller")
        XCTAssertLessThan(small, large * 0.7)
        let least = try pinch(0.3, "smallest")
        XCTAssertLessThanOrEqual(least, small)
        XCTAssertGreaterThan(try pinch(2.4, "large-again"), least * 1.3)
        app.swipeUp(); app.swipeUp(); app.swipeDown(velocity: .fast)
        sleep(1)
        snap("scrolled")
        XCTAssertTrue(el("grid-photo").exists)
    }
}
