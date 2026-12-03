import XCTest

final class MobileAppLockUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
    }

    override func tearDown() {
        app.terminate()
    }

    func testPrivacySwitchEnablesAppLock() {
        launch(result: "success")
        waitForLibrary()
        app.buttons["Proton Account and Settings"].tap()
        let privacy = app.buttons["Privacy"]
        XCTAssertTrue(privacy.waitForExistence(timeout: 10))
        privacy.tap()
        XCTAssertTrue(app.switches["Blur App Preview"].waitForExistence(timeout: 5))
        let protection = app.switches["Require Face ID"]
        XCTAssertTrue(protection.waitForExistence(timeout: 5), "Privacy must offer the optional app lock")
        // The labeled AX row is not the native thumb; tap the thumb inside its measured row.
        let thumb = protection.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        thumb.tap()
        XCTAssertEqual(protection.wait(until: "value == '1'", timeout: 5), .completed)
        let delay = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Lock After")).firstMatch
        // On a small display the row lies below the visible part of the list.
        app.scrollIntoView(delay)
        XCTAssertTrue(delay.waitForExistence(timeout: 5))
        delay.tap()
        let immediately = app.buttons["Immediately"]
        XCTAssertTrue(immediately.waitForExistence(timeout: 5))
        immediately.tap()
        let privacyBack = app.navigationBars.buttons["Privacy"]
        if privacyBack.exists { privacyBack.tap() }
        XCTAssertTrue(protection.waitForExistence(timeout: 5))
        thumb.tap()
        XCTAssertEqual(protection.wait(until: "value == '0'", timeout: 5), .completed)
        XCTAssertFalse(delay.exists)
        attachScreenshot("Privacy app lock")
    }

    /// The Widgets switch is off by default and says what it stores; while App Lock is on, it also says that widgets
    /// keep showing their photos.
    func testWidgetsSwitchShowsTheAppLockWarning() {
        launch(result: "success")
        waitForLibrary()
        app.buttons["Proton Account and Settings"].tap()
        let privacy = app.buttons["Privacy"]
        XCTAssertTrue(privacy.waitForExistence(timeout: 10))
        privacy.tap()
        let widget = app.switches["settings.privacy.widgets"]
        XCTAssertTrue(widget.waitForExistence(timeout: 5), "Privacy must offer the Widgets switch")
        XCTAssertEqual(widget.label, "Widgets")
        XCTAssertEqual(widget.value as? String, "0", "widgets stay off until the person turns them on")
        // XCUITest refuses identifiers longer than 128 characters, so the long footer is matched by its label.
        let footerText =
            "Widgets show photos from your library, also while the app is locked. For this, small copies of these "
            + "photos are stored on this device outside the end-to-end encryption of your library. They are deleted "
            + "when you turn this off."
        let footer = app.staticTexts.matching(NSPredicate(format: "label == %@", footerText)).firstMatch
        // On a small display the widget footer and the App Lock rows lie below the visible part of the list.
        app.scrollIntoView(footer)
        XCTAssertTrue(footer.exists)
        let warning = app.staticTexts["Widgets show their photos even while the app is locked."]
        XCTAssertFalse(warning.exists, "the App Lock warning shows only while App Lock is on")

        app.scrollIntoView(widget)
        let widgetThumb = widget.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        widgetThumb.tap()
        XCTAssertEqual(widget.wait(until: "value == '1'", timeout: 5), .completed)

        let protection = app.switches["Require Face ID"]
        app.scrollIntoView(protection)
        XCTAssertTrue(protection.waitForExistence(timeout: 5))
        let protectionThumb = protection.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        protectionThumb.tap()
        XCTAssertEqual(protection.wait(until: "value == '1'", timeout: 5), .completed)
        for _ in 0..<3 where !warning.exists { app.swipeDown() }
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        attachScreenshot("Privacy Widgets with App Lock")

        app.scrollIntoView(protection)
        protectionThumb.tap()
        XCTAssertEqual(protection.wait(until: "value == '0'", timeout: 5), .completed)
        for _ in 0..<3 where !footer.exists { app.swipeDown() }
        XCTAssertTrue(footer.exists)
        XCTAssertFalse(warning.exists, "the App Lock warning goes when App Lock goes off")
    }

    func testSuccessfulLaunchAuthenticationRevealsTheLibrary() {
        launch(result: "success", enabled: true)
        waitForLibrary()
        XCTAssertFalse(app.buttons["Unlock with Face ID"].exists)
    }

    func testCancelledAuthenticationKeepsTheCoverAndManualUnlockButton() {
        assertCovered(result: "cancelled")
    }

    func testFailedAuthenticationKeepsTheCoverAndManualUnlockButton() {
        assertCovered(result: "failed")
    }

    func testWithoutADevicePasscodeTheSwitchIsDisabled() {
        launch(result: "noDeviceLock")
        waitForLibrary()
        app.buttons["Proton Account and Settings"].tap()
        app.buttons["Privacy"].tap()
        let protection = app.switches["Require Passcode"]
        XCTAssertTrue(protection.waitForExistence(timeout: 5))
        XCTAssertFalse(protection.isEnabled)
    }

    private func launch(result: String, enabled: Bool = false) {
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture",
            "-EncryptedMemoriesAppLockFixture", result,
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
        if enabled { app.launchArguments.append("-EncryptedMemoriesAppLockInitiallyEnabled") }
        app.launch()
    }

    private func waitForLibrary() {
        XCTAssertTrue(photo.waitForExistence(timeout: 60), "The offline library must be ready")
    }

    private var photo: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Photo, ")).firstMatch
    }

    private func assertCovered(result: String) {
        launch(result: result, enabled: true)
        let unlock = app.buttons["Unlock with Face ID"]
        XCTAssertTrue(unlock.waitForExistence(timeout: 30))
        XCTAssertEqual(unlock.wait(until: "enabled == true", timeout: 5), .completed)
        XCTAssertFalse(photo.exists, "Covered library controls must not be exposed")
        unlock.tap()
        XCTAssertEqual(unlock.wait(until: "enabled == true", timeout: 5), .completed)
        XCTAssertTrue(unlock.exists)
        XCTAssertFalse(photo.exists)
        attachScreenshot("Locked after " + result)
    }

    private func attachScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
