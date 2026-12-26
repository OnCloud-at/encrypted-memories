import XCTest

/// Empty Recently Deleted on the offline fixture account, which has no open duplicate merge.
final class MobileEmptyTrashUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-EncryptedMemoriesUITestFixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
    }

    override func tearDown() { app.terminate() }

    func testEmptyRecentlyDeletedWithoutAnOpenMergeEmptiesTheList() {
        // The iOS 26 and 27 tab bars do not always expose a tab bar element; the tab is a button in both.
        let collections = app.buttons["Collections"].firstMatch
        XCTAssertTrue(collections.waitForHostedExistence())
        collections.tap()
        app.openRecentlyDeleted()
        XCTAssertTrue(app.firstPhoto.waitForHostedExistence(), "Recently Deleted lists the fixture photos")

        let more = app.buttons["More album actions"].firstMatch
        XCTAssertTrue(more.waitForHostedExistence())
        more.tap()
        let empty = app.buttons["Empty Recently Deleted"].firstMatch
        XCTAssertTrue(empty.waitForHostedExistence())
        empty.tap()
        let confirm = app.alerts.buttons["Delete Permanently"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence())
        keepScreenshot("Empty Recently Deleted")
        confirm.tap()

        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation(for: gone, evaluatedWith: app.firstPhoto)], timeout: 20), .completed,
            "Recently Deleted is empty")
        XCTAssertTrue(app.staticTexts["library.empty.title"].waitForHostedExistence())
        keepScreenshot("Recently Deleted after emptying")
        XCTAssertFalse(
            app.alerts["Couldn’t Empty Recently Deleted"].exists, "no merge is open, so emptying succeeds")
    }
}
