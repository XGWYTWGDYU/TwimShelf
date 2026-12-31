import XCTest

/// The layouts of the grids that keep posts together (关于 → 网格布局). Run with TEST_RUNNER_TL_LIBRARY_DIR:
/// a synthetic library with posts of 9, 4 and 2 photos, among others.
final class PostGridUITests: XCTestCase {
    var app: XCUIApplication!

    private func launch(_ layout: String?, closeSlow: Int? = nil) {
        continueAfterFailure = false
        app = XCUIApplication()
        for k in ["TL_LIBRARY_DIR", "TL_CLOSE_SLOW"] { if let v = ProcessInfo.processInfo.environment[k] { app.launchEnvironment[k] = v } }
        if let closeSlow { app.launchEnvironment["TL_CLOSE_SLOW"] = "\(closeSlow)" }
        app.launchEnvironment["TL_RESET_UI_STATE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if let layout { app.launchArguments += ["-grid.layout", layout] }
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
    private func nextPhoto() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.3)).press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.3)), withVelocity: .fast, thenHoldForDuration: 0)
        usleep(900_000)
    }

    /// The plain grid at first; what is chosen in 关于 changes the page that is already open.
    func testChoosingALayout() {
        launch(nil)
        openPhotos()
        XCTAssertTrue(el("mediaGrid").exists)
        for (name, id) in [("便当拼贴", "postGrid"), ("帖子小标题", "postGrid"), ("正常网格", "mediaGrid")] {
            tab("设置")
            let about = app.staticTexts["关于"].firstMatch
            if !el("aboutVersion").exists {
                for _ in 0..<4 where !about.isHittable { app.swipeUp() }
                about.tap()
            }
            let menu = app.buttons["网格布局"].firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 5))
            menu.tap()
            app.buttons[name].firstMatch.tap()
            sleep(1)
            snap("about-" + name)
            tab("资料库", "文件夹")
            XCTAssertTrue(el(id).waitForExistence(timeout: 5))
            sleep(1)
            snap("grid-" + name)
            XCTAssertEqual(el("postTitle").exists, name == "帖子小标题")
            app.swipeUp(velocity: .slow)
            sleep(1)
            snap("scrolled-" + name)
            app.swipeDown(); app.swipeDown()
        }
    }

    /// No picture behind the name; scrolled, the top grows dark little by little and is not black, and the scroll
    /// bar runs up to the bar of the page.
    private func top(_ layout: String) throws {
        XCUIDevice.shared.appearance = .light
        launch(layout)
        openPhotos()
        let at = tile(1, of: 4).frame.minY
        XCTAssertLessThan(at, app.frame.height * 0.45, "no cover above the tiles")
        app.swipeUp(velocity: .slow)
        let bar = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH '垂直滚动条'")).firstMatch
        XCTAssertLessThan(bar.frame.minY, 130)
        sleep(2)
        try XCTSkipIf(tile(1, of: 4).exists && abs(tile(1, of: 4).frame.minY - at) < 1, "everything fits on the screen")
        snap("top")
        // down the left margin, where only the page's own white lies
        let shot = XCUIScreen.main.screenshot().image, n = 260
        var px = [UInt8](repeating: 0, count: n)
        let ctx = CGContext(data: &px, width: 1, height: n, bitsPerComponent: 8, bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        ctx.draw(shot.cgImage!, in: CGRect(x: -2, y: CGFloat(n) - shot.size.height, width: shot.size.width, height: shot.size.height))
        let light = px.map { Double($0) / 255 }
        XCTAssertGreaterThan(light[2], 0.35, "dark, not black")
        XCTAssertLessThan(light[2], 0.75)
        XCTAssertGreaterThan(light[n - 1], 0.95)
        XCTAssertLessThan(zip(light, light.dropFirst()).map { abs($0 - $1) }.max()!, 0.05, "no edge")
    }
    func testTheTopOfBento() throws { try top("bento") }
    func testTheTopOfTitled() throws { try top("titled") }

    /// Opened on the first photo of a post, turned to the third, closed: it goes to the third's own place.
    private func closing(_ layout: String) {
        launch(layout)
        openPhotos()
        snap("rest")
        tile(1, of: 4).tap()
        XCTAssertTrue(el("photoViewer").waitForExistence(timeout: 5))
        sleep(1)
        nextPhoto(); nextPhoto()
        el("photoClose").tap()
        XCTAssertTrue(el("photoViewer").waitForNonExistence(timeout: 12))
        XCTAssertTrue(tile(3, of: 4).isHittable)
        app.swipeUp(); app.swipeUp()
        sleep(1)
        snap("scrolled")
    }
    /// Closed while enlarged, the photo first goes back to its whole size: the way back does not start with the
    /// picture squeezed into the screen.
    func testClosingAnEnlargedPhoto() {
        launch("grid", closeSlow: 40)
        openPhotos()
        el("grid-photo").tap()
        XCTAssertTrue(el("photoViewer").waitForExistence(timeout: 5))
        sleep(1)
        // two places just above the wide photo when it is not enlarged
        let places = [0.1, 0.9].map { CGPoint(x: $0, y: 0.33) }
        let whole = places.map { light(XCUIScreen.main.screenshot().image, $0) }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        sleep(1)
        snap("enlarged")
        let enlarged = places.map { light(XCUIScreen.main.screenshot().image, $0) }
        XCTAssertGreaterThan(zip(whole, enlarged).map { abs($0 - $1) }.max()!, 0.15, "it covers them when enlarged")
        // (a tap returns only when the way back is over: the pictures are taken meanwhile)
        var shots: [UIImage] = []
        let done = expectation(description: "pictures")
        DispatchQueue.global().async {
            for _ in 0..<24 { shots.append(XCUIScreen.main.screenshot().image); usleep(150_000) }
            done.fulfill()
        }
        el("photoClose").tap()
        wait(for: [done], timeout: 30)
        for (i, shot) in shots.enumerated() where i % 3 == 0 { let a = XCTAttachment(image: shot); a.name = String(format: "closing-%02d", i); a.lifetime = .keepAlways; add(a) }
        XCTAssertTrue(shots.contains { shot in zip(places, whole).allSatisfy { abs(light(shot, $0) - $1) < 0.08 } }, "whole again before it goes back")
        XCTAssertTrue(el("photoViewer").waitForNonExistence(timeout: 30))
        snap("closed")
    }
    private func light(_ shot: UIImage, _ p: CGPoint) -> Double {
        var px: UInt8 = 0
        let c = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        c.draw(shot.cgImage!, in: CGRect(x: -shot.size.width * p.x, y: -shot.size.height * (1 - p.y), width: shot.size.width, height: shot.size.height))
        return Double(px) / 255
    }

    func testClosingInBento() { closing("bento") }
    func testClosingInTitled() { closing("titled") }

    func testChoosingAndDeletingInTitled() {
        launch("titled")
        openPhotos()
        el("gridSelect").tap()
        tile(1, of: 4).tap()
        tile(2, of: 4).tap()
        XCTAssertTrue(app.staticTexts["已选择 2 个媒体"].waitForExistence(timeout: 3))
        XCTAssertTrue(tile(1, of: 4).isSelected)
        snap("selected")
        el("gridTrash").tap()
        let sure = app.buttons["移到回收站"].firstMatch
        XCTAssertTrue(sure.waitForExistence(timeout: 4))
        sure.tap()
        XCTAssertTrue(tile(1, of: 4).waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'grid-photo' AND label ENDSWITH '，共 2 张'")).count, 4, "the other two stay, beside the post that had two")
        sleep(1)
        snap("two-gone")
    }

    /// The last tile of a long post stands for the media not shown, too.
    func testTheTileOfTheRestInBento() {
        launch("bento")
        openPhotos()
        for _ in 0..<4 where !tile(3, of: 9).isHittable { app.swipeUp(velocity: .slow) }
        el("gridSelect").tap()
        sleep(1)
        tile(3, of: 9).tap()
        XCTAssertTrue(app.staticTexts["已选择 7 个媒体"].waitForExistence(timeout: 3))
        snap("rest-selected")
        el("gridSelectDone").tap()
        sleep(1)
        tile(1, of: 9).press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["分享"].firstMatch.waitForExistence(timeout: 4))
        snap("menu")
    }
}
