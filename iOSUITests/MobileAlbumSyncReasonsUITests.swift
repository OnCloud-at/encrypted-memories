import XCTest

/// An album row with photos outside the Proton album opens the shared problem list with one reason per photo.
final class MobileAlbumSyncReasonsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
    }

    override func tearDown() { app.terminate() }

    private func openAlbumSync(language: String = "en", restoreFixture: Bool = false) {
        app.launchArguments = [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesAlbumSyncReasonsFixture",
            "-AppleLanguages", "(\(language))", "-AppleLocale", language == "de" ? "de_DE" : "en_US",
        ]
        if restoreFixture {
            app.launchArguments += [
                "-EncryptedMemoriesAlbumSyncRestoreFixture", "-EncryptedMemoriesAlbumSyncBulkRestoreFixture",
            ]
        }
        app.launch()
        let settings = app.settingsButton
        XCTAssertTrue(settings.waitForHostedExistence())
        settings.tap()
        let albumSync = app.buttons["albumsync.settings"]
        XCTAssertTrue(albumSync.waitForHostedExistence())
        albumSync.tap()
    }

    private func row(_ filename: String) -> XCUIElement {
        app.descendants(matching: .any)["backup.failedItem.\(filename)"].firstMatch
    }

    func testAlbumRowOpensPhotoReasonsWithoutTryAgain() {
        openAlbumSync()
        let status = app.buttons["albumsync.notInAlbum.fixture-album-sync"]
        XCTAssertTrue(status.waitForHostedExistence())
        XCTAssertTrue(status.label.contains("2 photos not in the album"))
        status.tap()

        XCTAssertTrue(app.navigationBars["Photos not in the album"].waitForHostedExistence())
        let attach = row("attach fixture.heic")
        XCTAssertTrue(attach.waitForHostedExistence())
        XCTAssertTrue(attach.label.contains("Could not be added to the Proton album."))
        XCTAssertTrue(row("network fixture.heic").label.contains("Connection interrupted."))
        // Sync now on the album row is the retry; the sheet offers none.
        XCTAssertFalse(app.buttons["backup.retryUserResolvable.sheet"].exists)
    }

    func testDeletedAlbumPhotoOffersRestoreAndRetainsTheRowWhenUnavailable() throws {
        try assertRestoreAction(language: "en")
    }

    func testGermanDeletedAlbumPhotoOffersRestoreAndRetainsTheRowWhenUnavailable() throws {
        try assertRestoreAction(language: "de")
    }

    private func assertRestoreAction(language: String) throws {
        openAlbumSync(language: language, restoreFixture: true)
        let status = app.buttons["albumsync.notInAlbum.fixture-album-sync"]
        XCTAssertTrue(status.waitForHostedExistence())
        status.tap()
        let photo = row("trashed fixture.heic")
        XCTAssertTrue(photo.waitForHostedExistence())
        let reason = language == "de" ? "Übersprungen: in Proton Drive gelöscht" : "Skipped: deleted in Proton Drive"
        XCTAssertTrue(photo.label.contains(reason))
        photo.tap()
        let restore = app.buttons["albumsync.restore.dialog"].firstMatch
        XCTAssertTrue(restore.waitForHostedExistence(), "The deleted photo must offer the Restore action")
        let action = try app.hittableDialogButton("albumsync.restore.dialog")
        XCTAssertEqual(action.label, language == "de" ? "Wiederherstellen" : "Restore")
        XCTAssertFalse(app.buttons["backup.backUpAgain.dialog"].exists)
        try app.tapDialogButton("albumsync.restore.dialog")
        let error = app.staticTexts["albumsync.restoreError"]
        XCTAssertTrue(error.waitForHostedExistence())
        XCTAssertEqual(
            error.label, language == "de" ? "Wiederherstellen nicht möglich." : "Couldn't restore this photo.")
        XCTAssertTrue(photo.exists, "An unavailable restore must retain the problem row")
        XCTAssertTrue(photo.label.contains(reason))
        XCTAssertFalse(app.buttons["backup.backUpAgain.dialog"].exists)
    }
}
