import XCTest

/// An import record's duplicates: shown on a page of their own (the library's copies, opened in
/// Quick Look), never in 浏览 (that the export leaves them out is the core's tests').
/// Run with TEST_RUNNER_TL_IMPORT_DIR (a folder of posts) and TEST_RUNNER_TL_LIBRARY_DIR (empty).
final class ImportRecordUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        for key in ["TL_IMPORT_DIR", "TL_LIBRARY_DIR"] {
            if let v = ProcessInfo.processInfo.environment[key] { app.launchEnvironment[key] = v }
        }
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        // the import on launch, twice: the second finds every file in the library already
        app.launch()
        app.terminate()
        app.launch()
    }

    private func cell(_ label: String) -> XCUIElement {
        app.cells.containing(.staticText, identifier: label).firstMatch
    }

    func testDuplicatesShownOnTheirOwnPage() {
        let settings = app.tabBars.buttons["设置"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let transfer = cell("导入与备份")
        for _ in 0..<4 where !transfer.isHittable { app.swipeUp(velocity: .slow) }
        transfer.tap()
        let records = cell("导入记录")
        XCTAssertTrue(records.waitForExistence(timeout: 5))
        records.tap()
        // newest first: the second import, every file a duplicate
        let newest = app.cells.element(boundBy: 0)
        XCTAssertTrue(newest.waitForExistence(timeout: 5))
        newest.tap()
        XCTAssertTrue(app.navigationBars["导入详情"].waitForExistence(timeout: 5))
        let view = cell("查看媒体库中已存储的相同媒体")
        XCTAssertTrue(view.waitForExistence(timeout: 5), "the duplicates' own page is offered")
        attach("record")
        view.tap()
        let first = app.descendants(matching: .any).matching(identifier: "dup-0").firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5), "a tile per duplicate")
        sleep(2)   // thumbnails
        attach("duplicates")
        first.tap()
        // Quick Look over the page, not 浏览
        let ql = app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS 'QL' OR identifier CONTAINS 'Preview'")).firstMatch
        _ = ql.waitForExistence(timeout: 5)
        sleep(4)
        attach("preview")
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "media-photo").firstMatch.isHittable, "浏览 is not shown")
        XCTAssertEqual(app.state, .runningForeground)
    }

    private func attach(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }
}
