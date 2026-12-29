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
