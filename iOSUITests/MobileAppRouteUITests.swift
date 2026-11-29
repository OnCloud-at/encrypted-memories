import XCTest

/// Links with the app's own scheme open places in the app on the offline fixture account. A link only navigates;
/// an unknown or malformed link changes nothing and shows no message.
final class MobileAppRouteUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += ["-EncryptedMemoriesUITestFixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForExistence(timeout: 60), "the fixture library did not load")
    }

    override func tearDown() { app.terminate() }

    func testACollectionLinkOpensTheCollection() throws {
        try app.openThroughTheSystem("encryptedmemories://collection/favorites")
        XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 20), "Favorites did not open")
    }

    func testALibraryLinkReturnsToTheLibrary() throws {
        openCollectionsTab()
        try app.openThroughTheSystem("encryptedmemories://library")
        XCTAssertEqual(
            app.navigationBars["Collections"].waitUntilGone(timeout: 20), .completed, "the library did not open")
        XCTAssertTrue(app.firstPhoto.waitForExistence(timeout: 10))
    }

    func testACollectionLinkReplacesAScreenOpenedInCollections() throws {
        openCollectionsTab()
        app.openRecentlyDeleted()
        XCTAssertTrue(app.navigationBars["Recently Deleted"].waitForExistence(timeout: 10))

        try app.openThroughTheSystem("encryptedmemories://collection/videos")
        XCTAssertTrue(app.navigationBars["Videos"].waitForExistence(timeout: 20), "Videos did not open")
    }

    func testUnknownAndMalformedLinksChangeNothing() throws {
        openCollectionsTab()
        for link in [
            "encryptedmemories://settings", "encryptedmemories://album/x", "encryptedmemories://collection/Favorites",
            "encryptedmemories://collection/favorites?x=1", "encryptedmemories:library",
        ] {
            try app.openThroughTheSystem(link)
            XCTAssertTrue(app.navigationBars["Collections"].waitForExistence(timeout: 5), link)
            XCTAssertFalse(app.navigationBars["Favorites"].exists, link)
            XCTAssertEqual(app.alerts.count, 0, link)
        }
    }

    func testALinkWaitsWhileSettingsIsOpen() throws {
        let settings = app.buttons["Proton Account and Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10))

        try app.openThroughTheSystem("encryptedmemories://collection/favorites")
        XCTAssertTrue(done.waitForExistence(timeout: 5), "the link must not close Settings")
        XCTAssertFalse(app.navigationBars["Favorites"].exists, "the link opened behind Settings")

        done.tap()
        XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 20), "Favorites did not open after")
    }

    func testALinkWaitsWhileThePhotoViewerIsOpen() throws {
        // The first grid photo can sit under the bars of the iPhone Duo outer display; tap one that is visible.
        try app.visiblePhoto(beside: app.verticalTabColumn()).tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the viewer did not open")

        try app.openThroughTheSystem("encryptedmemories://collection/favorites")
        XCTAssertTrue(close.waitForExistence(timeout: 5), "the link must not close the viewer")
        XCTAssertFalse(app.navigationBars["Favorites"].exists, "the link opened behind the viewer")

        close.tap()
        XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 20), "Favorites did not open after")
    }

    /// The link of a widget that is off opens Settings on its privacy page with the Widgets switch. Settings that
    /// close on the privacy page open on their first page again.
    func testTheWidgetOffLinkOpensThePrivacySettings() throws {
        try app.openThroughTheSystem("encryptedmemories://settings/privacy")
        assertThePrivacySettingsShowTheWidgetsSwitch()

        closeSettingsFromThePrivacyPage()
        let settings = app.buttons["Proton Account and Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        XCTAssertTrue(app.buttons["Privacy"].waitForExistence(timeout: 10), "Settings opens on its first page")
        XCTAssertFalse(app.switches["settings.privacy.widgets"].exists)
    }

    /// The link opens the privacy page inside Settings that are open on another page; after Settings close, they do
    /// not come back for the same link.
    func testTheWidgetOffLinkOpensThePrivacyPageInOpenSettings() throws {
        let settings = app.buttons["Proton Account and Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let labs = app.buttons["Labs"]
        XCTAssertTrue(labs.waitForExistence(timeout: 10))
        labs.tap()
        XCTAssertTrue(app.navigationBars["Labs"].waitForExistence(timeout: 10), "Labs did not open")

        try app.openThroughTheSystem("encryptedmemories://settings/privacy")
        assertThePrivacySettingsShowTheWidgetsSwitch()
        closeSettingsFromThePrivacyPage()
        XCTAssertFalse(app.navigationBars["Privacy"].waitForExistence(timeout: 3), "Settings came back")
        XCTAssertFalse(app.buttons["Done"].exists, "Settings came back")
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10), "the library shows again")
    }

    /// The same link starts the app when it is not running and still opens the privacy settings once the saved
    /// session is restored.
    func testTheWidgetOffLinkOpensThePrivacySettingsAtAColdStart() throws {
        app.terminate()
        app.open(try XCTUnwrap(URL(string: "encryptedmemories://settings/privacy")))
        assertThePrivacySettingsShowTheWidgetsSwitch()
    }

    /// Closes the Settings sheet from the privacy page, which has no Done button: drags it down by its navigation bar.
    private func closeSettingsFromThePrivacyPage() {
        let bar = app.navigationBars["Privacy"]
        bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        XCTAssertEqual(bar.waitUntilGone(timeout: 10), .completed, "Settings did not close")
    }

    private func assertThePrivacySettingsShowTheWidgetsSwitch() {
        XCTAssertTrue(app.navigationBars["Privacy"].waitForExistence(timeout: 60), "the privacy settings did not open")
        XCTAssertTrue(app.switches["settings.privacy.widgets"].waitForExistence(timeout: 10), "no Widgets switch")
    }

    private func openCollectionsTab() {
        let collections = app.tab(titled: "Collections")
        XCTAssertTrue(collections.waitForExistence(timeout: 20))
        collections.tap()
        XCTAssertTrue(app.navigationBars["Collections"].waitForExistence(timeout: 10))
    }
}
