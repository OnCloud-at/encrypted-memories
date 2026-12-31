import XCTest

/// "Revert to Original" in the viewer's More menu, on the offline fixture account: every fixture photo is an edit with
/// an original, and the fixture backend reverts at once or, with `-EncryptedMemoriesRevertFixtureFails`, refuses.
final class MobileRevertToOriginalUITests: XCTestCase {
    private var app: XCUIApplication!
    /// The accessibility label of the photo that the test opened in the viewer, so a test can follow that photo.
    private var openedPhotoLabel = ""

    /// The texts that the owner froze, as a person reads them in each language.
    private struct Copy {
        let language: String
        let showOriginal: String
        let command: String
        let title: String
        let message: String
        let confirm: String
        let cancel: String
        let failure: String
        let ok: String
        let close: String

        static let english = Copy(
            language: "en", showOriginal: "Show Original", command: "Revert to Original\u{2026}",
            title: "Revert to Original",
            message: "The original becomes a new photo. The edited version moves to Recently Deleted.",
            confirm: "Revert", cancel: "Cancel", failure: "The original couldn\u{2019}t be restored.", ok: "OK",
            close: "Close")
        static let german = Copy(
            language: "de", showOriginal: "Original zeigen",
            command: "Zum Original zur\u{FC}ckkehren \u{2026}", title: "Zum Original zur\u{FC}ckkehren",
            message: "Das Original wird ein neues Foto. Die bearbeitete Version kommt in „Zuletzt gelöscht“.",
            confirm: "Zur\u{FC}ckkehren", cancel: "Abbrechen",
            failure: "Das Original konnte nicht wiederhergestellt werden.", ok: "OK", close: "Schlie\u{DF}en")
    }

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
    }

    override func tearDown() { app.terminate() }

    /// `gateFile` holds every revert until the test creates that file; the revert then fails.
    private func launch(_ copy: Copy, refusing: Bool = false, gateFile: URL? = nil) {
        app.launchArguments = [
            "-EncryptedMemoriesUITestFixture",
            "-AppleLanguages", "(\(copy.language))",
            "-AppleLocale", copy.language == "de" ? "de_DE" : "en_US",
        ]
        if refusing { app.launchArguments.append("-EncryptedMemoriesRevertFixtureFails") }
        if let gateFile { app.launchArguments += ["-EncryptedMemoriesRevertFixtureFailsAfterFile", gateFile.path] }
        app.launch()
    }

    /// Opens the first visible photo and waits for its original before opening the menu.
    @discardableResult
    private func openViewerMenu(_ copy: Copy) throws -> (more: XCUIElement, command: XCUIElement) {
        let column = copy.language == "en" ? try app.verticalTabColumn() : nil
        let photo = try app.visiblePhoto(beside: column)
        openedPhotoLabel = photo.label
        photo.tap()
        let more = app.openEditedPhotoMenu()
        let showOriginal = app.buttons[copy.showOriginal]
        let command = app.buttons[copy.command]
        XCTAssertTrue(showOriginal.waitForHostedExistence(), "the More menu offers no \(copy.showOriginal)")
        XCTAssertTrue(command.waitForHostedExistence(), "the More menu offers no \(copy.command)")
        XCTAssertGreaterThan(command.frame.minY, showOriginal.frame.minY, "the command sits below Show Original")
        return (more, command)
    }

    /// The distinct buttons of an alert, counted by label and frame: the accessibility tree can list one drawn button
    /// twice.
    private func distinctButtons(of alert: XCUIElement) -> [String] {
        var seen = Set<String>()
        return alert.buttons.allElementsBoundByIndex.compactMap { button in
            let key = "\(button.label)|\(button.frame)"
            return seen.insert(key).inserted ? button.label : nil
        }
    }

    private func isGone(_ element: XCUIElement, timeout: TimeInterval = 30) -> Bool {
        element.waitUntilGone(timeout: timeout) == .completed
    }

    private func presentConfirmation(_ copy: Copy) throws -> (more: XCUIElement, alert: XCUIElement) {
        let (more, command) = try openViewerMenu(copy)
        command.tap()
        let alert = app.alerts[copy.title]
        XCTAssertTrue(alert.waitForHostedExistence(), "the confirmation did not appear")
        XCTAssertTrue(
            alert.staticTexts.allElementsBoundByIndex.contains { $0.label == copy.message },
            "the confirmation shows the frozen message")
        XCTAssertEqual(
            Set(distinctButtons(of: alert)), [copy.confirm, copy.cancel], "the confirmation has these two buttons")
        return (more, alert)
    }

    // MARK: - English

    func testCancelLeavesThePhotoAndTheViewerAsTheyWere() throws {
        launch(.english)
        let (more, alert) = try presentConfirmation(.english)

        try app.tapDialogButton(Copy.english.cancel)

        XCTAssertTrue(isGone(alert, timeout: 10), "Cancel closes the confirmation")
        XCTAssertTrue(more.exists, "the viewer is still open")
        more.tap()
        XCTAssertTrue(
            app.buttons[Copy.english.command].waitForHostedExistence(),
            "the command is available again after Cancel")
    }

    func testRevertClosesTheViewerAndRemovesTheEditedPhoto() throws {
        launch(.english)
        let (more, alert) = try presentConfirmation(.english)
        let editedPhotoLabel = openedPhotoLabel
        XCTAssertFalse(editedPhotoLabel.isEmpty, "the test did not record the opened photo")

        try app.tapDialogButton(Copy.english.confirm)

        XCTAssertTrue(isGone(alert, timeout: 10), "the confirmation closes")
        XCTAssertTrue(isGone(more), "the viewer closes after the revert")
        XCTAssertFalse(app.alerts.firstMatch.exists, "a successful revert shows no failure")
        let editedPhoto = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", editedPhotoLabel)
        ).firstMatch
        XCTAssertTrue(isGone(editedPhoto), "the edited photo left the grid: \(editedPhotoLabel)")
    }

    // MARK: - German

    func testGermanConfirmationShowsTheFrozenTextAndCancelChangesNothing() throws {
        launch(.german)
        let (more, alert) = try presentConfirmation(.german)
        keepScreenshot("Revert to original")

        try app.tapDialogButton(Copy.german.cancel)

        XCTAssertTrue(isGone(alert, timeout: 10), "Abbrechen schlie\u{DF}t die R\u{FC}ckfrage")
        XCTAssertTrue(more.exists, "die Ansicht bleibt offen")
    }

    // MARK: - A failure after the viewer closed
}
