import XCTest

final class PickerUITests: XCTestCase {
    @MainActor
    func testOpenCancelAndReopenPicker() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        for entry in ["import.file","import.folder","import.file"] {
            let button = app.buttons[entry]
            XCTAssertTrue(button.waitForExistence(timeout: 20))
            button.tap()
            // Verify the system sheet actually appeared, not just a state change.
            let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel","Close","取消","关闭"])).firstMatch
            guard cancel.waitForExistence(timeout: 25) else {
                XCTFail("System picker did not appear for \(entry): \(app.debugDescription)")
                return
            }
            cancel.tap()
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: cancel)
            XCTAssertEqual(XCTWaiter.wait(for:[gone],timeout:10), .completed)
        }
    }
}

extension PickerUITests {
    @MainActor
    func testSelectExportedBooksAndReopenShelf() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "--picker-fixtures"]
        app.launch()
        let titles = ["PJTestCBZ", "PJTestZIP", "PJTestPDF"]
        let picker = app.descendants(matching:.any)
        func item(_ title: String) -> XCUIElement {
            picker.matching(NSPredicate(format:"label BEGINSWITH[c] %@ OR identifier == %@",title,title)).firstMatch
        }
        func enter(_ choices: [String], timeout: TimeInterval = 3) -> Bool {
            let node = picker.matching(NSPredicate(format:"label IN %@",choices)).firstMatch
            guard node.waitForExistence(timeout:timeout), node.isHittable else { return false }
            node.tap()
            return true
        }
        for title in titles {
            let button = app.buttons["import.file"]
            XCTAssertTrue(button.waitForExistence(timeout:30))
            XCTAssertFalse(app.staticTexts["book."+title].exists)
            button.tap()
            let row = item(title)
            if !row.waitForExistence(timeout:12) {
                // A provider may open Recents despite directoryURL on first use.
                _ = enter(["Browse","浏览"])
                if !row.exists && !item("On My iPhone").exists { _ = enter(["Browse","浏览","Locations","位置"]) }
                if !row.exists { _ = enter(["On My iPhone","我的 iPhone","On My iPad"]) }
                if !row.exists { _ = enter(["Pocket JM","PocketJM"]) }
                if !row.exists { _ = enter(["PJExports"]) }
            }
            guard row.waitForExistence(timeout:10), row.isHittable else {
                XCTFail("Export not selectable \(title) in system picker: \(app.debugDescription)")
                return
            }
            row.tap()
            if row.exists { _ = enter(["Open","打开","Done","完成"],timeout:2) }
            let status = app.staticTexts["import.status"]
            let done = XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == true AND label CONTAINS %@ AND label CONTAINS '12 页'",title),object:status)
            guard XCTWaiter.wait(for:[done],timeout:30) == .completed else {
                XCTFail("Import did not commit \(title): \(app.debugDescription)")
                return
            }
            print("System picker selected and committed \(title) 12 pages")
        }
        app.terminate()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale","en_US"]
        app.launch()
        for title in titles {
            let row = app.staticTexts["book."+title]
            if !row.waitForExistence(timeout:8) { app.swipeUp() }
            XCTAssertTrue(row.waitForExistence(timeout:10),"Missing after restart \(title) \(app.debugDescription)")
            print("Relaunched shelf contains \(title)")
        }
    }
}
