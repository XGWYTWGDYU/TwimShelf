import XCTest

/// The search has a tab of its own (the system's search tab: the round button at the end of the
/// tab bar, or the top row of the sidebar); 浏览 has two tabs of its own at the top (随机排序,
/// 按时间排序) and no search.
extension XCUIApplication {
    /// The search tab's button, in the tab bar or the sidebar.
    var searchTab: XCUIElement {
        let label = NSPredicate(format: "label IN {'搜索', 'Search', '搜尋', '検索'}")
        let bar = tabBars.buttons.matching(label).firstMatch
        return bar.exists ? bar : descendants(matching: .button).matching(label).firstMatch
    }

    /// Goes to the search tab (its field ready).
    func openSearchTab() {
        let field = descendants(matching: .any).matching(identifier: "search").firstMatch
        if field.exists && field.isHittable { return }
        let tab = searchTab
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "the search tab")
        tab.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the search tab's field")
    }

    /// Back to 浏览.
    func openBrowseTab() {
        let label = NSPredicate(format: "label IN {'浏览', 'Browse', '瀏覽', 'ブラウズ'}")
        let bar = tabBars.buttons.matching(label).firstMatch
        (bar.exists ? bar : descendants(matching: .button).matching(label).firstMatch).tap()
    }

    /// The search field's own clear button (the search tab's page has no ×): empties the search.
    func clearSearchField() {
        let field = descendants(matching: .any).matching(identifier: "search").firstMatch
        guard field.exists else { return }
        let clear = field.buttons.firstMatch
        if clear.exists { clear.tap() }
    }

    /// What the search is (the export button, shown while one is in effect, says it).
    func searchDescription() -> String? {
        let export = descendants(matching: .any).matching(identifier: "searchExport").firstMatch
        return export.exists ? export.value as? String : nil
    }
}
