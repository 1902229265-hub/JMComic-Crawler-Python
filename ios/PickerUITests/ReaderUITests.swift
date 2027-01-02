import XCTest

final class ReaderUITests: XCTestCase {
    private let title = "000_PJ_非常长的书名用来确认两行截断以及宽封面的居中裁切"

    @MainActor private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--reader-ui-fixture", "-readerColor", "NO", "-readerScale", "1"]
        app.launch()
        XCTAssertTrue(app.staticTexts["book." + title].waitForExistence(timeout: 15))
        return app
    }

    @MainActor private func openDetail(_ app: XCUIApplication) {
        let cover = app.buttons["cover." + title]
        XCTAssertTrue(cover.waitForExistence(timeout: 5))
        cover.tap()
        XCTAssertTrue(app.staticTexts["detail.title"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["detail.read"].exists)
    }

    @MainActor func testDiscoveryOptInAndPrefillOnly() {
        let app = XCUIApplication()
        app.launchArguments = ["--reader-ui-fixture", "--discovery-control"]
        app.launch()
        XCTAssertTrue(app.buttons["shelf.search"].waitForExistence(timeout: 15))
        app.buttons["shelf.search"].tap()
        let entry = app.descendants(matching: .any).matching(identifier: "discovery.entry").firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        entry.tap()
        let enter = app.buttons["discovery.enter"]
        XCTAssertTrue(enter.waitForExistence(timeout: 8))
        XCTAssertFalse(enter.isEnabled)
        app.buttons["discovery.control"].tap()
        let card = app.descendants(matching: .any).matching(identifier: "discovery.result").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        card.tap()
        let download = app.buttons["discovery.download"]
        XCTAssertTrue(download.waitForExistence(timeout: 8))
        let ready = XCTNSPredicateExpectation(predicate:NSPredicate(format:"enabled == true"),object:download)
        XCTAssertEqual(XCTWaiter.wait(for:[ready],timeout:8),.completed)
        download.tap()
        let code = app.textFields["输入作品编号"]
        XCTAssertTrue(code.waitForExistence(timeout: 8))
        XCTAssertEqual(code.value as? String,"99128")
        XCTAssertTrue(app.switches["允许后台下载"].exists)
        XCTAssertTrue(app.buttons["下载到书架"].exists)
    }

    @MainActor func testScopedCatalogAndBookChoiceBeforeExport() {
        let app = launch()
        app.buttons["shelf.search"].tap()
        XCTAssertTrue(app.staticTexts["catalog.scope"].waitForExistence(timeout: 5))
        app.buttons["关闭"].tap()
        app.buttons["shelf.more"].tap()
        app.buttons["shelf.export"].tap()
        let book = app.buttons["export." + title]
        XCTAssertTrue(book.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["导出漫画 CBZ"].exists)
        book.tap()
        XCTAssertTrue(app.buttons["导出漫画 CBZ"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["导出原图 ZIP"].exists)
        XCTAssertTrue(app.buttons["导出 PDF"].exists)
    }

    @MainActor func testDetailAndReturnToSameShelf() {
        let app = launch()
        openDetail(app)
        XCTAssertTrue(app.staticTexts["待补页"].exists)
        XCTAssertTrue(app.buttons["detail.export"].exists)
        app.buttons["detail.back"].tap()
        XCTAssertTrue(app.buttons["cover." + title].waitForExistence(timeout: 5))
    }

    @MainActor private func enterReader(_ app: XCUIApplication) {
        openDetail(app)
        let read = app.buttons["detail.read"]
        if !read.isHittable { app.swipeUp() }
        read.tap()
        let pages = app.scrollViews["reader.pages"]
        XCTAssertTrue(pages.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["reader.settings"].exists)
        pages.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["reader.settings"].waitForExistence(timeout: 5))
    }

    @MainActor func testReaderControlsAndDisabledColorMode() {
        let app = launch()
        enterReader(app)
        XCTAssertFalse(app.buttons["书签"].exists)
        XCTAssertTrue(app.sliders["reader.slider"].exists)
        app.buttons["reader.settings"].tap()
        let automatic = app.switches["paint.enabled"]
        let fast = app.buttons["paint.mode.fast"]
        let fine = app.buttons["paint.mode.fine"]
        XCTAssertTrue(automatic.waitForExistence(timeout: 5))
        XCTAssertTrue(fast.waitForExistence(timeout: 5))
        XCTAssertTrue(fine.exists)
        XCTAssertFalse(fast.isEnabled)
        XCTAssertFalse(fine.isEnabled)
        automatic.tap()
        XCTAssertTrue(fast.isEnabled)
        XCTAssertTrue(fine.isEnabled)
        automatic.tap()
        XCTAssertFalse(fast.isEnabled)
        app.buttons["settings.done"].tap()
        XCTAssertTrue(app.buttons["reader.back"].waitForExistence(timeout: 5))
        app.buttons["reader.back"].tap()
        XCTAssertTrue(app.staticTexts["detail.title"].waitForExistence(timeout: 5))
    }

    @MainActor func testDirectoryAndUnreadablePage() {
        let app = launch()
        enterReader(app)
        app.buttons["reader.directory"].tap()
        let target = app.buttons["page.select.4"]
        XCTAssertTrue(target.waitForExistence(timeout: 5))
        target.tap()
        XCTAssertTrue(app.staticTexts["reader.error.4"].waitForExistence(timeout: 8))
        let retry = app.buttons["reader.retry.4"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        retry.tap()
        XCTAssertTrue(app.staticTexts["reader.error.4"].waitForExistence(timeout: 8))
    }

    @MainActor func testReaderVisibilityAndReturn() {
        let app = launch()
        enterReader(app)
        let surface = app.scrollViews["reader.pages"]
        let point = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        point.tap()
        let back = app.buttons["reader.back"]
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: back)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 4), .completed)
        point.tap()
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(app.buttons["detail.back"].waitForExistence(timeout: 5))
        app.buttons["detail.back"].tap()
        XCTAssertTrue(app.buttons["cover." + title].waitForExistence(timeout: 5))
    }
}
