import XCTest

final class MobileDeletedBackupUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments = [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesDeletedBackupFixture",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
    }

    override func tearDown() { app.terminate() }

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
        let settings = app.settingsButton
        XCTAssertTrue(settings.waitForHostedExistence())
        settings.tap()
        let backup = app.buttons["backup.settings"]
        XCTAssertTrue(backup.waitForExistence(timeout: 10))
        backup.tap()
        // A deletion decision is calm (#1706): the list opens from the info beside the count.
        XCTAssertFalse(app.buttons["backup.failedItems"].exists, "a deletion decision is no warning")
        XCTAssertTrue(app.openBackupProblemList(timeout: 10))
        let row = decisionRow
        let rowAppeared = row.waitForHostedExistence()
        if !rowAppeared { attachDiagnostics(named: "Backup list without the decision row") }
        XCTAssertTrue(rowAppeared)
        row.tap()
        XCTAssertTrue(app.buttons["backup.backUpAgain.dialog"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["backup.keepDeleted.dialog"].firstMatch.exists, offersKeepDeleted)
    }

    func testDialogActionCannotResolveBeforeTheDecisionIsPresented() throws {
        XCTAssertTrue(app.settingsButton.waitForHostedExistence())
        XCTAssertThrowsError(try app.hittableDialogButton("backup.backUpAgain.dialog"))
    }

    func testKeepDeletedCountsThePhotoInTheDeletedInProtonGroup() throws {
        openDecision()
        try app.tapDialogButton("backup.keepDeleted.dialog")
        app.buttons["Done"].tap()
        // The kept photo is counted once, calmly, in the group of the photos deleted in Proton, and the info opens its list.
        let info = app.buttons["backup.info"]
        XCTAssertTrue(info.waitForExistence(timeout: 20))
        info.tap()
        let deleted = app.buttons["backup.info.deletedInProton"]
        XCTAssertTrue(deleted.waitForExistence(timeout: 5))
        XCTAssertTrue(deleted.label.contains("1"))
        XCTAssertFalse(app.staticTexts["backup.info.other"].exists)
    }

    /// A photo that ended deleted in Proton is in the group with its reason, and Back Up Again is its one action.
    func testAPhotoThatEndedDeletedInProtonOffersOnlyBackUpAgain() throws {
        app.terminate()
        app.launchArguments.append("-EncryptedMemoriesEndedDeletedBackupFixture")
        app.launch()
        openDecision(offersKeepDeleted: false)
        try app.tapDialogButton("backup.backUpAgain.dialog")
        assertBackUpAgainResolved()
    }

    func testBackUpAgainRetriesAnUnacknowledgedTap() throws {
        var taps = 0
        try backUpAgain { button in
            taps += 1
            if taps > 1 { button.tap() }
        }
        XCTAssertEqual(taps, 2, "Only an unacknowledged tap may be repeated")
    }

    func testBackUpAgainRemovesPermanentDecisionRow() throws {
        try backUpAgain()
    }

    func testAcknowledgedBackUpAgainTapIsNotRepeated() throws {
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
        }
        XCTAssertEqual(taps, 1, "An acknowledged tap must not be repeated")
    }

    private func backUpAgain(tap: (XCUIElement) -> Void = { $0.tap() }) throws {
        openDecision()
        try app.tapDialogButton("backup.backUpAgain.dialog", tap: tap)
        assertBackUpAgainResolved()
    }

    private var decisionRow: XCUIElement {
        app.buttons["backup.failedItem.Deleted fixture.heic"].firstMatch
    }

    func testRowRemovalWaitRejectsAnUnresolvedDecision() {
        openDecision()
        XCTAssertEqual(waitForDecisionRowRemoval(), .timedOut, "An unresolved decision must remain in the list")
        XCTAssertTrue(decisionRow.exists)
    }

    private func waitForDecisionRowRemoval() -> XCTWaiter.Result {
        // One fulfilled poll ends the wait, but a stalled accessibility snapshot can miss the row for exactly
        // that poll (a hosted existence query was on retry 2 when the wait completed, run 41282702084).
        // Confirm a removal with a second check after a settle, so only a lasting disappearance completes.
        var remaining: TimeInterval = 60
        while remaining > 0 {
            let slice = min(5, remaining)
            let start = Date()
            if decisionRow.waitUntilGone(timeout: slice) == .completed {
                Thread.sleep(forTimeInterval: 2)
                if !decisionRow.exists { return .completed }
            }
            remaining -= Date().timeIntervalSince(start)
        }
        return .timedOut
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
