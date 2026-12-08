import XCTest

final class MobilePausedBackupUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments = [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesPausedBackupFixture",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
    }

    override func tearDown() { app.terminate() }

    func testCellularDataSwitchIsOffByDefaultAndCanBeTurnedOn() {
        let settings = app.buttons["Proton Account and Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 60))
        settings.tap()
        let backup = app.buttons["backup.settings"]
        XCTAssertTrue(backup.waitForExistence(timeout: 10))
        backup.tap()

        let cellular = app.switches["backup.useMobileData"]
        XCTAssertTrue(cellular.waitForExistence(timeout: 10), "the backup settings offer no cellular data switch")
        XCTAssertTrue(
            app.buttons["backup.excludedPhotos"].exists, "the empty excluded list remains available")
        XCTAssertEqual(cellular.label, "Use Cellular Data")
        XCTAssertEqual(cellular.value as? String, "0", "the backup waits for Wi-Fi by default")
        cellular.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: cellular, "value == '1'"), "the switch does not turn on")
        cellular.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(wait(for: cellular, "value == '0'"))
    }

    private func wait(for element: XCUIElement, _ predicate: String, timeout: TimeInterval = 5) -> Bool {
        element.wait(until: predicate, timeout: timeout) == .completed
    }
}
