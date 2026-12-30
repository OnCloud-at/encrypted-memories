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

    private func openReason(_ name: String, title: String? = nil) {
        let button = app.buttons["backup.issueSection.\(name)"]
        if button.waitForExistence(timeout: 4) {
            if let title { XCTAssertTrue(button.label.contains(title)) }
            button.tap()
        }
    }

    private func back() {
        if !app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'backup.issueSection.'")).firstMatch.exists
        {
            app.backButton(to: "Photos not backed up").tap()
        }
    }

    private func row(_ filename: String) -> XCUIElement {
        app.buttons["backup.failedItem.\(filename)"]
    }

    func testThreeSectionsShowReasonsAndPermanentDismissal() {
        openSheet()
        openReason("actionNeeded", title: "Action needed")
        XCTAssertTrue(row("accountStorage fixture.heic").waitForHostedExistence())
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
        back()
        openReason("deletedInProton")
        XCTAssertTrue(row("deletedElsewhere fixture.heic").waitForHostedExistence())
        XCTAssertFalse(app.buttons["backup.bulk.backUpAgain"].exists)
        back()
        openReason("waiting", title: "Waiting")
        let network = row("network fixture.heic")
        XCTAssertTrue(network.waitForHostedExistence())
        XCTAssertTrue(network.label.contains("Connection interrupted."))
        back()
        openReason("other", title: "No further attempts")
        let permanent = row("remoteService fixture.heic")
        XCTAssertTrue(permanent.waitForHostedExistence())
        XCTAssertTrue(permanent.label.contains("Proton did not accept this photo."))
        permanent.tap()
        app.buttons["backup.bulk.hide"].tap()
        XCTAssertTrue(app.buttons["backup.issueSection.hidden"].waitForHostedExistence())
        openReason("hidden", title: "Hidden notices")
        XCTAssertTrue(permanent.waitForHostedExistence())
        app.buttons["backup.bulk.show"].tap()
        XCTAssertTrue(app.buttons["backup.issueSection.other"].waitForHostedExistence())
        openReason("other")
        XCTAssertTrue(permanent.waitForHostedExistence())
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Fixture technical detail'"))
                .firstMatch.exists)
    }

    func testGermanSectionsAndReasons() {
        openSheet(language: "de")
        openReason("actionNeeded", title: "Handlung erforderlich")
        XCTAssertTrue(row("accountStorage fixture.heic").waitForHostedExistence())
        XCTAssertTrue(row("accountStorage fixture.heic").label.contains("Dein Proton-Speicher ist voll."))
        back()
        openReason("waiting", title: "Wartet")
        XCTAssertTrue(row("network fixture.heic").waitForHostedExistence())
        back()
        openReason("other", title: "Keine weiteren Versuche")
        XCTAssertTrue(row("remoteService fixture.heic").waitForHostedExistence())
        XCTAssertTrue(row("remoteService fixture.heic").label.contains("Proton hat dieses Foto nicht angenommen."))
    }

    /// A photo that Proton refused over three days gets no further attempt and no Try again; a photo without access
    /// keeps asking the person.
    func testAStoppedRefusalIsFinalWhileAMissingAccessAsksThePerson() {
        openSheet(mode: "-EncryptedMemoriesStoppedRefusalBackupFixture")
        openReason("actionNeeded", title: "Action needed")
        XCTAssertTrue(row("permission fixture.heic").waitForHostedExistence())
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
        back()
        openReason("waiting")
        let failed = row("remoteService failed fixture.heic")
        app.reveal(failed)
        XCTAssertTrue(failed.waitForHostedExistence())
        XCTAssertTrue(failed.label.contains("Not backed up after several tries."))
        back()
        openReason("other", title: "No further attempts")
        let refused = row("remoteService fixture.heic")
        app.reveal(refused)
        XCTAssertTrue(refused.waitForHostedExistence())
        XCTAssertTrue(refused.label.contains("Proton did not accept this photo."))
    }

    /// Nothing the person can fix: the status shows no warning, the info opens the list, and the list has no Try again.
    func testOnlyCalmRowsOpenFromTheInfoWithoutTryAgain() {
        openSheet(mode: "-EncryptedMemoriesCalmOnlyBackupFixture", calmOnly: true)
        XCTAssertTrue(row("remoteService fixture.heic").waitForHostedExistence())
        XCTAssertTrue(row("remoteService fixture.heic").label.contains("Proton did not accept this photo."))
        XCTAssertFalse(app.buttons["backup.issueSection.actionNeeded"].exists)
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
    }

    func testAutomaticWaitHasNoTryAgain() {
        openSheet(mode: "-EncryptedMemoriesNetworkOnlyBackupFixture")
        XCTAssertTrue(row("network fixture.heic").waitForHostedExistence())
        XCTAssertFalse(app.buttons["backup.issueSection.actionNeeded"].exists)
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
    }

    func testDecisionAndPermanentRowsDoNotExposeTryAgain() {
        openSheet(mode: "-EncryptedMemoriesNoUserResolvableBackupFixture")
        openReason("deletedInProton")
        XCTAssertTrue(row("deletedElsewhere fixture.heic").waitForHostedExistence())
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
    }

    func testAccountStorageShowsTheCauseWithoutAnIneffectiveRetry() {
        openSheet(mode: "-EncryptedMemoriesAccountStorageOnlyBackupFixture")
        let item = row("accountStorage fixture.heic")
        XCTAssertTrue(item.waitForHostedExistence())
        XCTAssertTrue(item.label.contains("Proton storage"))
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
        XCTAssertFalse(app.buttons["backup.bulk.backUpAgain"].exists)
    }
}
