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
}
