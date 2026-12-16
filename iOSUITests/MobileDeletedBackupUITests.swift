import XCTest

final class MobileDeletedBackupUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ arguments: String...) {
        app = UITestApplication.launchEnglishFixture(["-EncryptedMemoriesDeletedBackupFixture"] + arguments)
    }

    override func tearDown() { app?.terminate() }

    /// Keeps what the app shows when a wait fails: the whole hierarchy as text (the summary on the Backup screen and
    /// the rows or the empty, loading or unavailable state of the open sheet) and a screenshot. A failure of the
    /// list then names its cause.
    private func attachDiagnostics(named name: String) {
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(name): hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "\(name): screenshot"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func openDecision(offersKeepDeleted: Bool = true) {
        app.openBackupScreen()
        // A deletion decision is calm (#1706): the list opens from the info beside the count.
        XCTAssertFalse(app.buttons["backup.failedItems"].exists, "a deletion decision is no warning")
        XCTAssertTrue(app.openBackupProblemList())
        let row = decisionRow
        let rowAppeared = row.waitForHostedExistence()
        if !rowAppeared { attachDiagnostics(named: "Backup list without the decision row") }
        XCTAssertTrue(rowAppeared)
        row.tap()
        XCTAssertTrue(app.buttons["backup.backUpAgain.dialog"].firstMatch.waitForHostedExistence())
        XCTAssertEqual(app.buttons["backup.keepDeleted.dialog"].firstMatch.exists, offersKeepDeleted)
    }

    func testDialogActionCannotResolveBeforeTheDecisionIsPresented() throws {
        launch()
        XCTAssertTrue(app.settingsButton.waitForHostedExistence())
        let action = "backup.backUpAgain.dialog"
        XCTAssertFalse(app.buttons[action].firstMatch.exists)
        XCTAssertThrowsError(try app.hittableDialogButton(action, waitForPresentation: false)) { error in
            XCTAssertEqual(error as? ConfirmationDialogTestError, .notHittable(action))
        }
        openDecision()
        XCTAssertTrue(try app.hittableDialogButton(action).isHittable)
    }

    func testKeepDeletedCountsThePhotoInTheDeletedInProtonGroup() throws {
        launch()
        openDecision()
        try app.tapDialogButton("backup.keepDeleted.dialog")
        app.buttons["Done"].tap()
        // The kept photo is counted once, calmly, in the group of the photos deleted in Proton, and the info opens its list.
        let info = app.buttons["backup.info"]
        XCTAssertTrue(info.waitForHostedExistence())
        info.tap()
        let deleted = app.buttons["backup.info.deletedInProton"]
        XCTAssertTrue(deleted.waitForHostedExistence())
        XCTAssertTrue(deleted.label.contains("1"))
        XCTAssertFalse(app.staticTexts["backup.info.other"].exists)
    }

    /// A photo that ended deleted in Proton is in the group with its reason, and Back Up Again is its one action.
    func testAPhotoThatEndedDeletedInProtonOffersOnlyBackUpAgain() throws {
        launch("-EncryptedMemoriesEndedDeletedBackupFixture")
        openDecision(offersKeepDeleted: false)
        try app.tapDialogButton("backup.backUpAgain.dialog")
        assertBackUpAgainResolved()
    }

    func testBackUpAgainRetriesAnUnacknowledgedTap() throws {
        launch()
        var taps = 0
        try backUpAgain { button in
            taps += 1
            return taps == 1 ? 0 : XCUIApplication.sendDialogTap(button)
        }
        XCTAssertEqual(taps, 2, "Only an unacknowledged tap may be repeated")
    }

    func testBackUpAgainRemovesPermanentDecisionRow() throws {
        launch()
        try backUpAgain()
    }

    func testAcknowledgedBackUpAgainTapIsNotRepeated() throws {
        launch()
        var taps = 0
        try backUpAgain { _ in
            taps += 1
            // Confirm native input before returning, so the outer helper sees acknowledgement on its first callback.
            do {
                try app.tapDialogButton("backup.backUpAgain.dialog")
            } catch {
                XCTFail("The input callback must acknowledge the action: \(error)")
            }
            XCTAssertFalse(app.buttons["backup.backUpAgain.dialog"].firstMatch.exists)
            return XCUIApplication.dialogWaitTimeout
        }
        XCTAssertEqual(taps, 1, "An acknowledged tap must not be repeated")
    }

    private func backUpAgain(tap: (XCUIElement) -> TimeInterval = XCUIApplication.sendDialogTap) throws {
        openDecision()
        try app.tapDialogButton("backup.backUpAgain.dialog", tap: tap)
        assertBackUpAgainResolved()
    }

    private var decisionRow: XCUIElement {
        app.buttons["backup.failedItem.Deleted fixture.heic"].firstMatch
    }

    func testTwoDroppedTapsLeaveThePhotoUnresolved() throws {
        launch()
        openDecision()
        let action = "backup.backUpAgain.dialog"
        XCTAssertTrue(decisionRow.waitForHostedExistence())
        var dropped = 0
        XCTAssertThrowsError(
            try app.tapDialogButton(action) { _ in
                dropped += 1
                return 0
            }
        ) { error in
            XCTAssertEqual(error as? ConfirmationDialogTestError, .notAcknowledged(action))
        }
        XCTAssertEqual(dropped, 2, "Two unacknowledged taps must end the attempt")
        // The list and the same two choices must survive when neither input reached the app.
        XCTAssertTrue(decisionRow.waitForHostedExistence(), "An unresolved decision must remain in the list")
        XCTAssertTrue(try app.hittableDialogButton(action).isHittable)
        XCTAssertTrue(try app.hittableDialogButton("backup.keepDeleted.dialog").isHittable)
        XCTAssertTrue(decisionRow.exists)
    }

    private func assertBackUpAgainResolved() {
        // The empty state replaces the list, so the row is gone as soon as the text shows; one check proves it.
        XCTAssertTrue(app.staticTexts["Nothing needs attention."].waitForHostedExistence())
        XCTAssertFalse(decisionRow.exists)
        XCTAssertFalse(app.buttons["backup.keepDeleted.dialog"].firstMatch.exists)
        XCTAssertFalse(app.buttons["backup.backUpAgain.dialog"].firstMatch.exists)
        app.buttons["Done"].tap()
    }
}
