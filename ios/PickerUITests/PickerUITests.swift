import XCTest

final class PickerUITests: XCTestCase {
    @MainActor
    private func openMore(_ app: XCUIApplication) {
        let more = app.buttons["shelf.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        XCTAssertTrue(app.buttons["import.file"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testOpenCancelAndReopenPicker() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        for (index, entry) in ["import.file","import.folder","import.file"].enumerated() {
            if index == 2 {
                openMore(app)
                let diagnostics = app.buttons["import.diagnostics"]
                XCTAssertTrue(diagnostics.waitForExistence(timeout: 10))
                diagnostics.tap()
                let copy = app.switches["import.copy"]
                XCTAssertTrue(copy.waitForExistence(timeout: 10))
                XCTAssertEqual(copy.value as? String, "1")
                copy.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
                XCTAssertEqual(copy.value as? String, "0")
                XCTAssertTrue(app.buttons["import.shareLog"].waitForExistence(timeout: 10))
                app.buttons["import.closeLog"].tap()
            }
            openMore(app)
            let button = app.buttons[entry]
            XCTAssertTrue(button.waitForExistence(timeout: 20))
            button.tap()
            let kind = entry == "import.file" ? "file" : "folder"
            XCTAssertTrue(app.staticTexts["picker." + kind].waitForExistence(timeout: 15))
            if index == 2 { XCTAssertTrue(app.staticTexts["原地读取"].waitForExistence(timeout: 10)) }
            // Verify the system sheet actually appeared, not just a state change.
            // iOS exposes the folder picker's close control as Other, not Button.
            let cancel = app.descendants(matching: .any).matching(
                NSPredicate(format: "label IN %@", ["Cancel","Close","取消","关闭"])).firstMatch
            guard cancel.waitForExistence(timeout: 25) else {
                XCTFail("System picker did not appear for \(entry): \(app.debugDescription)")
                return
            }
            if cancel.elementType == .other {
                cancel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            } else { cancel.tap() }
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: cancel)
            XCTAssertEqual(XCTWaiter.wait(for:[gone],timeout:10), .completed)
            let status = app.staticTexts["import.status"]
            let notice = XCTNSPredicateExpectation(predicate: NSPredicate(
                format: "exists == true AND label CONTAINS %@", kind == "file" ? "未选中可导入的文件" : "未选中图片文件夹"), object: status)
            XCTAssertEqual(XCTWaiter.wait(for: [notice], timeout: 10), .completed)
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
        let titles = ["PJTestCBZ", "PJTestZIP", "PJTestPDF", "PJLargeZIP"]
        // Files exposes both a Cell ("PJExports, Folder") and a separate
        // StaticText for its editable name. Never use the latter as a tap target.
        let files = app.collectionViews["File View"].cells
        func entry(_ stem: String) -> XCUIElement {
            files.matching(NSPredicate(format:"identifier BEGINSWITH[c] %@ OR label BEGINSWITH[c] %@",stem,stem)).firstMatch
        }
        func tappable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
            let ready = XCTNSPredicateExpectation(
                predicate:NSPredicate(format:"exists == true AND hittable == true AND enabled == true"),object:element)
            return XCTWaiter.wait(for:[ready],timeout:timeout) == .completed
        }
        func tapCell(_ cell: XCUIElement) {
            // In icon mode the middle of the full cell overlaps the filename.
            // Target the icon inside that cell, using no absolute screen coordinates.
            let frame = cell.frame
            if frame.height > frame.width {
                cell.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.25)).tap()
            } else {
                cell.tap()
            }
        }
        func report(_ message: String) {
            let shot = XCTAttachment(screenshot:XCUIScreen.main.screenshot())
            shot.name = "System picker failure"
            shot.lifetime = .keepAlways
            add(shot)
            let hierarchy = app.debugDescription
            let tree = XCTAttachment(string:hierarchy)
            tree.name = "Picker accessibility hierarchy"
            tree.lifetime = .keepAlways
            add(tree)
            XCTFail("\(message): \(hierarchy)")
        }
        func openExports(for title: String) -> Bool {
            let folder = entry("PJExports")
            let row = entry(title)
            func inside(_ timeout: TimeInterval) -> Bool {
                guard tappable(row,timeout:timeout) else { return false }
                // Do not confuse one recently used file with the fixture directory.
                let heading = app.navigationBars.descendants(matching:.any).matching(
                    NSPredicate(format:"label BEGINSWITH 'PJExports' OR identifier == 'PJExports'")).firstMatch
                return heading.exists || titles.allSatisfy { entry($0).exists }
            }
            // A picker can open in the exact directory, its parent, or Recents.
            if inside(3) { return true }
            if !folder.waitForExistence(timeout:3) {
                let browse = app.tabBars.buttons.matching(NSPredicate(format:"label IN %@",["Browse","浏览"])).firstMatch
                if browse.waitForExistence(timeout:3), !browse.isSelected, browse.isHittable { browse.tap() }
                if inside(3) { return true }
                if !folder.waitForExistence(timeout:3) {
                    let local = app.cells.matching(NSPredicate(format:"label IN %@ OR identifier IN %@",
                        ["On My iPhone","我的 iPhone","On My iPad"],["On My iPhone","我的 iPhone","On My iPad"])).firstMatch
                    if tappable(local,timeout:3) { tapCell(local) }
                    let root = files.matching(NSPredicate(format:"label BEGINSWITH 'Pocket JM' OR label BEGINSWITH 'PocketJM'")).firstMatch
                    if tappable(root,timeout:3) { tapCell(root) }
                }
            }
            for attempt in 1...2 {
                if inside(1) { return true }
                // Requery after each navigation; never tap a stale cell from the parent.
                let current = entry("PJExports")
                if tappable(current,timeout:5) {
                    print("Opening PJExports folder cell, attempt \(attempt) for \(title)")
                    tapCell(current)
                }
                if inside(10) { return true }
            }
            return false
        }
        for title in titles {
            XCTAssertFalse(app.staticTexts["book."+title].exists)
            openMore(app)
            let button = app.buttons["import.file"]
            XCTAssertTrue(button.waitForExistence(timeout:30))
            button.tap()
            XCTAssertTrue(app.staticTexts["picker.file"].waitForExistence(timeout: 15))
            guard openExports(for:title) else {
                report("Cannot confirm PJExports after two attempts for \(title)")
                return
            }
            let row = entry(title)
            guard row.waitForExistence(timeout:10), row.isHittable else {
                report("Export not selectable \(title) in system picker")
                return
            }
            print("PJExports verified; selecting file cell \(title)")
            tapCell(row)
            let confirm = app.buttons.matching(NSPredicate(format:"label IN %@",["Open","打开","Done","完成"])).firstMatch
            if confirm.waitForExistence(timeout:2), confirm.isEnabled, confirm.isHittable { confirm.tap() }
            let status = app.staticTexts["import.status"]
            let done = XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == true AND label CONTAINS %@ AND label CONTAINS '12 页'",title),object:status)
            guard XCTWaiter.wait(for:[done],timeout:30) == .completed else {
                report("Import did not commit \(title)")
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
        openMore(app)
        if !app.buttons["import.diagnostics"].isHittable { app.swipeDown() }
        app.buttons["import.diagnostics"].tap()
        XCTAssertTrue(app.buttons["import.shareLog"].waitForExistence(timeout: 15))
        let result = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '导入成功' AND label CONTAINS '12 页'")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
    }
}
