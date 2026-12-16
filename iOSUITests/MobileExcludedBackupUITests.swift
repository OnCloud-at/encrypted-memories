import XCTest

final class MobileExcludedBackupUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        // A prior grant must not hide a lookup of a synthetic photo in the real library.
        app.resetAuthorizationStatus(for: .photos)
        addUIInterruptionMonitor(withDescription: "Unexpected system UI in the offline backup fixture") { element in
            if TransientBanner.cleared(element) { return true }
            XCTFail("A system prompt or persistent notification blocked the offline backup")
            return false
        }
        app.launchArguments = [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesPausedBackupFixture",
            "-EncryptedMemoriesExcludedBackupFixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
    }

    override func tearDown() {
        defer { app.terminate() }
        let alert = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        guard alert.exists else { return }
        // SpringBoard can keep the prompt after the app exits. Decline only our own Photos request
        // on the English and German test devices. The unexpected prompt must still fail this test.
        let title = alert.label
        let asksForPhotos = title.localizedCaseInsensitiveContains("photo") || title.contains("Fotomediathek")
        if title.contains("Memories") && asksForPhotos {
            let labels = ["Don’t Allow", "Don't Allow", "Nicht erlauben"]
            let deny = alert.buttons.matching(NSPredicate(format: "label IN %@", labels)).firstMatch
            if deny.exists {
                deny.tap()
                app.resetAuthorizationStatus(for: .photos)
            }
        }
        XCTFail("The offline backup left a system alert over the next test")
    }

    /// The excluded photos live one level below the Backup settings. After the last one went back into the backup,
    /// the list stays open with its empty state, and the entry stays on the Backup settings.
    func testTheLastPhotoThatGoesBackIntoTheBackupLeavesTheListOpenAndEmpty() {
        app.openBackupScreen()

        let entry = app.buttons["backup.excludedPhotos"]
        XCTAssertTrue(entry.waitForHostedExistence(), "the Backup settings offer no excluded photos")
        XCTAssertTrue(entry.label.contains("1"), "one photo is excluded: \(entry.label)")
        XCTAssertFalse(app.buttons["Back Up Again"].exists, "the list is no longer on the Backup settings")
        entry.tap()

        let include = app.buttons["Back Up Again"]
        XCTAssertTrue(include.waitForHostedExistence(), "the list shows no excluded photo")
        // A missing Photos prompt alone cannot prove that the offline preview came from the fixture.
        let preview = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier IN %@", ["backup.excluded.preview", "backup.excluded.missing"])
        ).firstMatch
        XCTAssertTrue(preview.waitForHostedExistence(), "the excluded photo did not finish loading")
        XCTAssertEqual(preview.identifier, "backup.excluded.preview", "the offline photo has no preview")
        include.tap()
        XCTAssertTrue(
            app.staticTexts["No excluded photos"].waitForHostedExistence(), "the list shows no empty state")
        XCTAssertTrue(app.navigationBars["Excluded from Backup"].exists, "the list closed after the last photo")

        app.backButton(to: "Backup").tap()
        XCTAssertTrue(entry.waitForHostedExistence(), "the entry left the open Backup settings")
        XCTAssertEqual(entry.label, "Excluded from Backup", "zero must not appear as a count")
    }
}
