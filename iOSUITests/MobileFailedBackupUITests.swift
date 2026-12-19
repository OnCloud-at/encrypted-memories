import XCTest

final class MobileFailedBackupUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
    }

    override func tearDown() { app.terminate() }

    /// `calmOnly` checks that the status offers no warning and opens the list from the info's "Other" line.
    private func openSheet(
        mode: String? = nil, language: String = "en", missingPreview: Bool = false, calmOnly: Bool = false
    ) {
        launchBackup(mode: mode, language: language, missingPreview: missingPreview)
        if calmOnly {
            XCTAssertTrue(app.buttons["backup.info"].waitForHostedExistence(), "the info offers the list")
            XCTAssertFalse(app.buttons["backup.failedItems"].exists, "nothing asks the person")
        }
        XCTAssertTrue(app.openBackupProblemList(infoLine: calmOnly ? "other" : "deletedInProton"))
        let sections = ["continuesByItself", "actionNeeded", "notPossible"].map { "backup.issueSection.\($0)" }
        let section = app.staticTexts.matching(NSPredicate(format: "identifier IN %@", sections)).firstMatch
        XCTAssertTrue(section.waitForHostedExistence(), "The backup problem list showed no section")
    }

    /// Launches the app on the failed-backup fixture and opens its Backup screen.
    private func launchBackup(mode: String? = nil, language: String = "en", missingPreview: Bool = false) {
        app.launchArguments = [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesFailedBackupFixture",
            "-AppleLanguages", "(\(language))", "-AppleLocale", language == "de" ? "de_DE" : "en_US",
        ]
        if let mode { app.launchArguments.append(mode) }
        if missingPreview { app.launchArguments.append("-EncryptedMemoriesMissingProblemPreview") }
        app.launch()
        app.openBackupScreen()
    }

    private func section(_ name: String) -> XCUIElement {
        app.staticTexts["backup.issueSection.\(name)"]
    }

    private func row(_ filename: String) -> XCUIElement {
        app.staticTexts["backup.failedItem.\(filename)"]
    }

    /// A row that offers a decision carries the button trait.
    private func decisionRow(_ filename: String) -> XCUIElement {
        app.buttons["backup.failedItem.\(filename)"]
    }

    func testThreeSectionsShowReasonsAndPermanentDismissal() {
        openSheet()
        XCTAssertEqual(section("actionNeeded").label, "Action needed")
        XCTAssertTrue(row("accountStorage fixture.heic").exists)
        XCTAssertTrue(decisionRow("deletedElsewhere fixture.heic").exists)
        XCTAssertTrue(app.buttons["backup.retryUserResolvable.sheet"].exists)
        app.swipeUp()
        XCTAssertTrue(section("continuesByItself").waitForHostedExistence())
        XCTAssertEqual(section("continuesByItself").label, "Continues by itself")
        XCTAssertTrue(row("network fixture.heic").label.contains("Connection interrupted."))
        app.swipeUp()
        XCTAssertTrue(section("notPossible").waitForHostedExistence())
        XCTAssertEqual(section("notPossible").label, "No further attempts")
        let permanent = row("remoteService fixture.heic")
        XCTAssertTrue(permanent.waitForHostedExistence())
        XCTAssertTrue(permanent.label.contains("Proton did not accept this photo."))
        let dismiss = app.buttons["backup.dismissFailedItem.swipe.remoteService fixture.heic"]
        func rowLeaves(within timeout: TimeInterval) -> Bool {
            permanent.waitUntilGone(timeout: timeout) == .completed
        }
        // On a slow simulator XCUITest can drop the tap on a swipe action while the row still slides, and a removal
        // can take longer than the wait. Swipe again only while the row is still there; a dismissal that never
        // removes it fails the test.
        for _ in 0..<2 where permanent.exists {
            permanent.swipeLeft()
            guard dismiss.waitForExistence(timeout: 5) else { continue }
            dismiss.tap()
            if rowLeaves(within: 20) { break }
        }
        XCTAssertTrue(rowLeaves(within: 10), "the dismissed row must leave the list")
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Fixture technical detail'"))
                .firstMatch.exists)
    }

    func testGermanSectionsAndReasons() {
        openSheet(language: "de")
        XCTAssertEqual(section("actionNeeded").label, "Handlung erforderlich")
        XCTAssertTrue(row("accountStorage fixture.heic").label.contains("Dein Proton-Speicher ist voll."))
        app.swipeUp()
        XCTAssertTrue(section("continuesByItself").waitForHostedExistence())
        XCTAssertEqual(section("continuesByItself").label, "Läuft von selbst weiter")
        app.swipeUp()
        XCTAssertTrue(section("notPossible").waitForHostedExistence())
        XCTAssertEqual(section("notPossible").label, "Keine weiteren Versuche")
        XCTAssertTrue(row("remoteService fixture.heic").label.contains("Proton hat dieses Foto nicht angenommen."))
    }

    /// A photo that Proton refused over three days gets no further attempt and no Try again; a photo without access
    /// keeps asking the person.
    func testAStoppedRefusalIsFinalWhileAMissingAccessAsksThePerson() {
        openSheet(mode: "-EncryptedMemoriesStoppedRefusalBackupFixture")
        XCTAssertEqual(section("actionNeeded").label, "Action needed")
        XCTAssertTrue(row("permission fixture.heic").exists)
        XCTAssertTrue(app.buttons["backup.retryUserResolvable.sheet"].exists)
        // A failed row without a cause the person can fix runs again after the next launch. The list is lazy, so the
        // lower rows exist only after a scroll on a small display.
        app.reveal(section("continuesByItself"))
        XCTAssertTrue(section("continuesByItself").waitForHostedExistence())
        let failed = row("remoteService failed fixture.heic")
        app.reveal(failed)
        XCTAssertTrue(failed.waitForHostedExistence())
        XCTAssertTrue(failed.label.contains("Not backed up after several tries."))
        app.reveal(section("notPossible"))
        XCTAssertTrue(section("notPossible").waitForHostedExistence())
        XCTAssertEqual(section("notPossible").label, "No further attempts")
        let refused = row("remoteService fixture.heic")
        app.reveal(refused)
        XCTAssertTrue(refused.waitForHostedExistence())
        XCTAssertTrue(refused.label.contains("Proton did not accept this photo."))
    }

    /// Nothing the person can fix: the status shows no warning, the info opens the list, and the list has no Try again.
    func testOnlyCalmRowsOpenFromTheInfoWithoutTryAgain() {
        openSheet(mode: "-EncryptedMemoriesCalmOnlyBackupFixture", calmOnly: true)
        XCTAssertTrue(section("notPossible").waitForHostedExistence())
        XCTAssertTrue(row("remoteService fixture.heic").label.contains("Proton did not accept this photo."))
        XCTAssertFalse(section("actionNeeded").exists)
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
    }

    func testAutomaticWaitHasNoTryAgain() {
        openSheet(mode: "-EncryptedMemoriesNetworkOnlyBackupFixture")
        XCTAssertTrue(row("network fixture.heic").exists)
        XCTAssertFalse(section("actionNeeded").exists)
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
    }

    func testDecisionAndPermanentRowsDoNotExposeTryAgain() {
        openSheet(mode: "-EncryptedMemoriesNoUserResolvableBackupFixture")
        XCTAssertTrue(decisionRow("deletedElsewhere fixture.heic").exists)
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
    }

    func testAccountStorageExposesTryAgainAndRunsTheSheetAction() {
        openSheet(mode: "-EncryptedMemoriesAccountStorageOnlyBackupFixture")
        let retry = app.buttons["backup.retryUserResolvable.sheet"]
        XCTAssertTrue(retry.waitForHostedExistence())
        retry.tap()
        // While a pass runs, the open list reloads every 5 seconds, so the button can take one reload to go away.
        XCTAssertEqual(retry.waitUntilGone(timeout: 15), .completed)
    }
}
