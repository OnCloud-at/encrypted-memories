import XCTest

/// Creates the app for every UI test. XCTest launches it with `OS_ACTIVITY_DT_MODE` set and stdio on a pseudo
/// terminal, so the system log, including XCTest's own per-attribute automation log inside the app, is mirrored to
/// stderr. Every accessibility query then writes thousands of lines from the app's main thread; on a loaded host
/// those writes block and the query times out. The system log keeps every entry for `log stream` and Console.
enum UITestApplication {
    static func make() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["OS_ACTIVITY_DT_MODE"] = "NO"
        return app
    }
}

/// The failure net of a UI test wait for a state that must come: the app finished its launch, the library grid shows a
/// photo, a sheet has opened. A wait ends as soon as its state holds, so a free runner never reaches the net; it only ends
/// a wait whose state never comes. A hosted runner is much slower than a Mac (16 UI tests failed at a fixed wait of 60 s on
/// the first launch), so a wait that must succeed uses this limit and not a short one. A short window that proves that
/// something does not appear keeps its own short timeout. The hosted unit tests use the same idea with `hostedWaitLimit`.
let hostedUIWaitLimit: TimeInterval = 300

extension XCUIElement {
    /// `waitForExistence(timeout:)` with `hostedUIWaitLimit`. Returns as soon as the element exists.
    @discardableResult
    func waitForHostedExistence() -> Bool { waitForExistence(timeout: hostedUIWaitLimit) }
}

extension XCUIApplication {
    /// The button of the library bar that opens the account and settings. The query uses the identifier, not the label:
    /// the label is a localized text that changes with the language and with the copy.
    var settingsButton: XCUIElement { buttons["library.settings"] }

    /// Opens the backup problem list from the Backup screen (#1706): from the action of a warning, from the waiting
    /// line, or from the info beside the count and its line `infoLine`. Returns whether a way in was found.
    @discardableResult
    func openBackupProblemList(infoLine: String = "deletedInProton", timeout: TimeInterval = 10) -> Bool {
        let review = buttons["backup.failedItems"]
        let waiting = buttons["backup.waitingItems"]
        let info = buttons["backup.info"]
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if review.exists {
                review.tap()
                return true
            }
            if waiting.exists {
                waiting.tap()
                return true
            }
            if info.exists {
                info.tap()
                let line = buttons["backup.info.\(infoLine)"]
                guard line.waitForExistence(timeout: 5) else { return false }
                line.tap()
                return true
            }
            _ = info.waitForExistence(timeout: 1)
        } while Date() < deadline
        return false
    }

    /// Opens `link` through the system, like another app does, so this running app receives it. (`open(_:)` launches
    /// the app anew and would lose its state.) The system may ask once whether to open the app.
    func openThroughTheSystem(_ link: String) throws {
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: link)))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let confirm = springboard.buttons["Open"]
        if confirm.waitForExistence(timeout: 2) { confirm.tap() }
        XCTAssertTrue(wait(for: .runningForeground, timeout: 10))
    }

    /// Turns the device and waits up to `timeout` seconds until the window has the shape of `orientation`: wider than
    /// tall for a landscape orientation, otherwise taller. The window decides, not the device: a display that keeps
    /// its portrait window has no landscape layout. Returns whether the window turned.
    func turnWindow(to orientation: UIDeviceOrientation, timeout: TimeInterval = 5) -> Bool {
        XCUIDevice.shared.orientation = orientation
        let window = windows.firstMatch
        let landscape = orientation.isLandscape
        let turned = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in (window.frame.width > window.frame.height) == landscape }, object: nil)
        return XCTWaiter.wait(for: [turned], timeout: timeout) == .completed
    }

    /// Swipes at most `swipes` times until `element` exists. A lazy list creates a row only near the visible area, so a
    /// row below a small display or below large text appears only after a scroll. The caller checks the result.
    func reveal(_ element: XCUIElement, swipingUp: Bool = true, swipes: Int = 4) {
        for _ in 0..<swipes where !element.waitForExistence(timeout: 1) {
            if swipingUp { swipeUp() } else { swipeDown() }
        }
    }
}

extension XCUIElement {
    /// Waits up to `timeout` seconds until `format`, an `NSPredicate` format, holds for this element.
    func wait(until format: String, timeout: TimeInterval) -> XCTWaiter.Result {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format), object: self)
        return XCTWaiter.wait(for: [expectation], timeout: timeout)
    }

    /// Waits up to `timeout` seconds until this element no longer exists.
    func waitUntilGone(timeout: TimeInterval) -> XCTWaiter.Result {
        wait(until: "exists == false", timeout: timeout)
    }
}
