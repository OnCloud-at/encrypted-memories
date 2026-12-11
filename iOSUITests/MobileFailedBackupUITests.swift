import CoreGraphics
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
            XCTAssertTrue(app.buttons["backup.info"].waitForExistence(timeout: 10), "the info offers the list")
            XCTAssertFalse(app.buttons["backup.failedItems"].exists, "nothing asks the person")
        }
        XCTAssertTrue(app.openBackupProblemList(infoLine: calmOnly ? "other" : "deletedInProton", timeout: 10))
        XCTAssertTrue(
            section("continuesByItself").waitForExistence(timeout: 5)
                || section("actionNeeded").waitForExistence(timeout: 5)
                || section("notPossible").waitForExistence(timeout: 5))
    }

    /// Launches the app on the failed-backup fixture and opens its Backup screen. `contentSize` is a UIKit size category.
    private func launchBackup(
        mode: String? = nil, language: String = "en", missingPreview: Bool = false, contentSize: String? = nil
    ) {
        app.launchArguments = [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesFailedBackupFixture",
            "-AppleLanguages", "(\(language))", "-AppleLocale", language == "de" ? "de_DE" : "en_US",
        ]
        if let mode { app.launchArguments.append(mode) }
        if missingPreview { app.launchArguments.append("-EncryptedMemoriesMissingProblemPreview") }
        if let contentSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize] }
        app.launch()
        openBackupScreen()
    }

    /// From the library to the Backup screen of the fixture account.
    private func openBackupScreen() {
        let settings = app.settingsButton
        XCTAssertTrue(settings.waitForHostedExistence())
        settings.tap()
        let backup = app.buttons["backup.settings"]
        XCTAssertTrue(backup.waitForExistence(timeout: 10))
        backup.tap()
    }

    /// Opens the info of the Backup screen and returns the sheet around `lastLine` after checking that it fits its
    /// content (#1783). The sheet has no accessibility element of its own, so it is the tallest element around the line
    /// that is narrower than the window: the layers around it are as wide as the window. The check fails closed. It
    /// fails when no such element exists, and when the element does not reach the bottom of the window, which holds
    /// for a sheet and not for a view inside a sheet that fills the window, such as the sheet in a landscape iPhone.
    /// The sheet adds the padding of 16 points above and below to the content, from its heading to the last line, and
    /// `slack` allows for the rest. The measured overhead is 28 to 29 points at the default text size, so 40 leaves
    /// slack. At an accessibility text size it is 63 points, so that test passes 80.
    @discardableResult
    private func openInfoAndCheckItFitsItsContent(lastLine: String, slack: CGFloat = 40) throws -> XCUIElement {
        let info = app.buttons["backup.info"]
        XCTAssertTrue(info.waitForExistence(timeout: 10), "the info offers the skipped groups")
        info.tap()
        let line = app.buttons["backup.info.\(lastLine)"]
        XCTAssertTrue(line.waitForExistence(timeout: 10), "the sheet lists \(lastLine)")
        let window = app.windows.firstMatch.frame
        let around = app.descendants(matching: .other).containing(.button, identifier: "backup.info.\(lastLine)")
            .allElementsBoundByIndex
            .filter { $0.frame.width < window.width && $0.frame.contains(line.frame) }
        let sheet = try XCTUnwrap(
            around.max { $0.frame.height < $1.frame.height },
            "no sheet narrower than the window surrounds \(lastLine); the info did not open as a sheet")
        XCTAssertGreaterThanOrEqual(
            sheet.frame.maxY, window.maxY - 48,
            "the element around the line is not the sheet, it does not reach the window bottom: \(sheet.frame)")
        let headingTop = sheet.staticTexts.allElementsBoundByIndex.map(\.frame.minY).min() ?? line.frame.minY
        let content = line.frame.maxY - headingTop
        XCTAssertGreaterThanOrEqual(
            sheet.frame.height, content, "the sheet is smaller than its content: \(sheet.frame)")
        XCTAssertLessThanOrEqual(
            sheet.frame.height, content + slack,
            "the sheet must fit its content: sheet \(sheet.frame), the content is \(content) high")
        return sheet
    }

    /// One skipped group opens a short sheet, not a fixed medium one (#1783). On iPad the info is a popover.
    func testInfoSheetIsNotTallerThanItsContent() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "On iPad the info is a popover")
        launchBackup(mode: "-EncryptedMemoriesCalmOnlyBackupFixture")
        try openInfoAndCheckItFitsItsContent(lastLine: "other")
    }

    /// At an accessibility text size the sheet opens fitted too, and a drag lifts it to the large detent (#1783).
    func testInfoSheetAtAccessibilityTextSizeOpensFittedAndGrowsToLarge() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "On iPad the info is a popover")
        launchBackup(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
        let sheet = try openInfoAndCheckItFitsItsContent(lastLine: "other", slack: 80)
        let first = app.buttons["backup.info.deletedInProton"]
        XCTAssertTrue(first.exists, "the fixture lists two skipped groups")
        let window = app.windows.firstMatch.frame
        let before = first.frame.minY
        XCTAssertGreaterThan(before, window.midY, "the fitted sheet opens below the middle of the window")
        sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.03))
            .press(forDuration: 0.1, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: .zero))
        XCTAssertLessThan(first.frame.minY, window.midY, "a drag up lifts the sheet to the large detent")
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
        XCTAssertTrue(section("continuesByItself").waitForExistence(timeout: 5))
        XCTAssertEqual(section("continuesByItself").label, "Continues by itself")
        XCTAssertTrue(row("network fixture.heic").label.contains("Connection interrupted."))
        app.swipeUp()
        XCTAssertTrue(section("notPossible").waitForExistence(timeout: 5))
        XCTAssertEqual(section("notPossible").label, "No further attempts")
        let permanent = row("remoteService fixture.heic")
        XCTAssertTrue(permanent.waitForExistence(timeout: 5))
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
        XCTAssertTrue(section("continuesByItself").waitForExistence(timeout: 5))
        XCTAssertEqual(section("continuesByItself").label, "Läuft von selbst weiter")
        app.swipeUp()
        XCTAssertTrue(section("notPossible").waitForExistence(timeout: 5))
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
        XCTAssertTrue(section("continuesByItself").waitForExistence(timeout: 5))
        let failed = row("remoteService failed fixture.heic")
        app.reveal(failed)
        XCTAssertTrue(failed.waitForExistence(timeout: 5))
        XCTAssertTrue(failed.label.contains("Not backed up after several tries."))
        app.reveal(section("notPossible"))
        XCTAssertTrue(section("notPossible").waitForExistence(timeout: 5))
        XCTAssertEqual(section("notPossible").label, "No further attempts")
        let refused = row("remoteService fixture.heic")
        app.reveal(refused)
        XCTAssertTrue(refused.waitForExistence(timeout: 5))
        XCTAssertTrue(refused.label.contains("Proton did not accept this photo."))
    }

    /// Nothing the person can fix: the status shows no warning, the info opens the list, and the list has no Try again.
    func testOnlyCalmRowsOpenFromTheInfoWithoutTryAgain() {
        openSheet(mode: "-EncryptedMemoriesCalmOnlyBackupFixture", calmOnly: true)
        XCTAssertTrue(section("notPossible").waitForExistence(timeout: 5))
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
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        retry.tap()
        // While a pass runs, the open list reloads every 5 seconds, so the button can take one reload to go away.
        XCTAssertEqual(retry.waitUntilGone(timeout: 15), .completed)
    }
}
