import XCTest

final class MobileBulkBackupUITests: XCTestCase {
    /// One short native journey covers new consent, cancellation, unchanged result and acknowledgement actions.
    func testBulkBackUpAgainConfirmsTheFullCountAndKeepsAnUnavailablePhoto() throws {
        continueAfterFailure = false
        let app = UITestApplication.launchEnglishFixture([
            "-EncryptedMemoriesDeletedBackupFixture", "-EncryptedMemoriesDeletedBackupPair",
        ])
        defer { app.terminate() }
        app.openBackupScreen()
        XCTAssertTrue(app.openBackupProblemList())
        let bulk = app.buttons["backup.bulk.backUpAgain"]
        XCTAssertTrue(bulk.waitForHostedExistence())
        XCTAssertTrue(bulk.isEnabled)
        XCTAssertEqual(bulk.label, "Back Up Again (2)")
        bulk.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForHostedExistence(timeout: XCUIApplication.dialogWaitTimeout))
        XCTAssertTrue(app.alerts.staticTexts["Back up 2 photos again?"].exists)
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(bulk.waitForExistence(timeout: XCUIApplication.dialogWaitTimeout))
        bulk.tap()
        let confirm = app.alerts.buttons["backup.bulk.confirm"]
        XCTAssertTrue(confirm.waitForHostedExistence(timeout: XCUIApplication.dialogWaitTimeout))
        try app.tapDialogButton("backup.bulk.confirm")
        let result = app.staticTexts["backup.bulk.result"]
        XCTAssertTrue(result.waitForHostedExistence())
        XCTAssertEqual(result.label, "1 of 2 photos queued for backup. 1 unchanged.")
        XCTAssertTrue(app.buttons["backup.failedItem.Deleted 0002 fixture.heic"].firstMatch.waitForHostedExistence())
        XCTAssertFalse(app.buttons["backup.failedItem.Deleted 0001 fixture.heic"].firstMatch.exists)
        app.buttons["backup.bulk.dismissResult"].tap()
        let deleted = app.buttons["backup.issueSection.deletedInProton"]
        XCTAssertTrue(deleted.waitForHostedExistence())
        deleted.tap()
        XCTAssertTrue(bulk.waitForExistence(timeout: XCUIApplication.dialogWaitTimeout))
        XCTAssertFalse(result.exists)
    }
}
