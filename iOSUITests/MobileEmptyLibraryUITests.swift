import XCTest

@MainActor
final class MobileEmptyLibraryUITests: XCTestCase {
    private var app: XCUIApplication!

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    /// The backup sheet of the "empty" scenario reads the real Photos access of the simulator. A denied state that an
    /// earlier run left behind disables the switch, so the test that needs it starts from an unanswered state.
    private func launch(_ scenario: String, resetPhotosAccess: Bool = false) {
        app = UITestApplication.make()
        if resetPhotosAccess { app.resetAuthorizationStatus(for: .photos) }
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesLibraryLoadFixture", scenario,
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-EncryptedMemoriesDarkAppearance",
        ]
        app.launch()
    }

    func testCompletelyEmptyLibraryOpensBackupSettings() {
        launch("empty", resetPhotosAccess: true)
        XCTAssertTrue(app.staticTexts["No photos yet"].waitForHostedExistence())
        let backup = app.buttons["library.empty.backup"]
        XCTAssertTrue(backup.waitForHostedExistence())
        attachScreen("Empty library")
        backup.tap()
        let photosBackup = app.switches["backup.photos.toggle"]
        XCTAssertTrue(photosBackup.waitForHostedExistence())
        XCTAssertTrue(photosBackup.isEnabled)
        XCTAssertEqual(photosBackup.value as? String, "0", "Opening Settings must not start backup")
        XCTAssertTrue(app.buttons["Done"].waitForHostedExistence())
        attachScreen("Backup settings from the empty library")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["No photos yet"].waitForExistence(timeout: 20))
    }

    func testFirstSignInShowsLoadingUntilPhotosArrive() {
        launch("later")
        assertLoadingWithoutEmpty()
        XCTAssertTrue(app.firstPhoto.waitForHostedExistence())
        XCTAssertFalse(app.staticTexts["No photos yet"].exists)
        attachScreen("First sign-in after known photos arrive")
    }

    private func assertLoadingWithoutEmpty() {
        // The shared loading cover exposes its localized label, rather than a container identifier.
        XCTAssertTrue(
            app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Loading your library…'")).firstMatch
                .waitForHostedExistence()
        )
        XCTAssertFalse(app.staticTexts["No photos yet"].exists)
        XCTAssertFalse(app.buttons["library.empty.backup"].exists)
    }

    private func attachScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
