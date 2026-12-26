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

    /// Select the offline scenario before launch. The test owns its arguments, independent of its name or order.
    static func launchEnglishFixture(_ arguments: [String]) -> XCUIApplication {
        let app = make()
        app.launchArguments += ["-EncryptedMemoriesUITestFixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchArguments += arguments
        app.launch()
        return app
    }
}

extension XCTestCase {
    func keepScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// The failure net of a UI test wait for a state that must come: the app finished its launch, the library grid shows a
/// photo, a sheet has opened. A wait ends as soon as its state holds, so a free runner never reaches the net; it only ends
/// a wait whose state never comes. A hosted runner is much slower than a Mac (16 UI tests failed at a fixed wait of 60 s on
/// the first launch), so a wait that must succeed uses this limit and not a short one. A short window that proves that
/// something does not appear keeps its own short timeout. The hosted unit tests use the same idea with `hostedWaitLimit`.
let hostedUIWaitLimit: TimeInterval = 300

extension XCUIElementSnapshot {
    /// Read all matching elements from the same accessibility snapshot, in tree order.
    func matchingSubtree(_ matches: (any XCUIElementSnapshot) -> Bool) -> [any XCUIElementSnapshot] {
        var result: [any XCUIElementSnapshot] = []
        func visit(_ node: any XCUIElementSnapshot) {
            if matches(node) { result.append(node) }
            for child in node.children { visit(child) }
        }
        visit(self)
        return result
    }
}

extension XCUIElement {
    /// The grid offers both a context menu and drag-out. A 1.2 s hold left XCTest waiting
    /// for animation completion twice. The caller still checks the menu and its result.
    func pressForGridPhotoMenu() {
        press(forDuration: 0.65)
    }

    /// XCTest can wait a second before it first checks a positive expectation.
    /// Check once now. A missing element still gets the full wait, even on a busy runner.
    @discardableResult
    func waitForHostedExistence(timeout: TimeInterval = hostedUIWaitLimit) -> Bool {
        exists || waitForExistence(timeout: timeout)
    }

    private var textValue: String? { value as? String }

    /// A busy runner can report a prefix while the remaining keys are still arriving.
    /// Wait for the full text before clearing and retrying an incomplete entry once.
    func typeHostedText(_ text: String) -> Bool {
        func hasExactText(timeout: TimeInterval = hostedUIWaitLimit) -> Bool {
            textValue == text || wait(for: \.textValue, toEqual: text, timeout: timeout)
        }

        typeText(text)
        if hasExactText(timeout: 5) { return true }
        if let typed = textValue, !typed.isEmpty, typed != text, text.hasPrefix(typed) {
            typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: text.count))
            typeText(text)
        }
        return hasExactText()
    }

    /// Use after an action closes a visible control. Also check the destination.
    /// A single missing snapshot cannot confirm a dialog decision.
    func waitForHostedDisappearance() -> Bool {
        !exists || waitForNonExistence(timeout: hostedUIWaitLimit)
    }
}

extension XCUIApplication {
    /// The button of the library bar that opens the account and settings. The query uses the identifier, not the label:
    /// the label is a localized text that changes with the language and with the copy.
    var settingsButton: XCUIElement { buttons["library.settings"] }

    /// Wait for each destination before using it. Never send a second tap to dismiss a slow sheet.
    func openBackupScreen(file: StaticString = #filePath, line: UInt = #line) {
        let settings = settingsButton
        guard settings.waitForHostedExistence() else {
            XCTFail("The library did not show Settings", file: file, line: line)
            return
        }
        settings.tap()
        let backup = buttons["backup.settings"]
        guard backup.waitForHostedExistence() else {
            XCTFail("Settings did not show Backup", file: file, line: line)
            return
        }
        backup.tap()
    }

    /// Wait for any entry point in one query. Prefer the action, then the waiting line, then the info sheet.
    func openBackupProblemList(infoLine: String = "deletedInProton") -> Bool {
        let entries = ["backup.failedItems", "backup.waitingItems", "backup.info"]
        let available = buttons.matching(NSPredicate(format: "identifier IN %@", entries))
        guard available.firstMatch.waitForHostedExistence() else { return false }
        for identifier in entries {
            let entry = buttons[identifier]
            guard entry.exists else { continue }
            entry.tap()
            if identifier == "backup.info" {
                let line = buttons["backup.info.\(infoLine)"]
                guard line.waitForHostedExistence() else { return false }
                line.tap()
            }
            return true
        }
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

    /// Waits for the requested window shape and, when supplied, confirmation from the app's window scene.
    func turnWindow(
        to orientation: UIDeviceOrientation, confirming scene: XCUIElement? = nil, timeout: TimeInterval = 5
    )
        -> Bool
    {
        XCUIDevice.shared.orientation = orientation
        let window = windows.firstMatch
        let landscape = orientation.isLandscape
        let turned = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                let frame = window.frame
                guard (frame.width > frame.height) == landscape else { return false }
                guard let scene else { return true }
                // UIKit assigns matching raw values to the device orientation and the resulting interface orientation.
                let value = scene.value as? String
                return value?.hasPrefix("\(orientation.rawValue) ") == true
            }, object: nil)
        return XCTWaiter.wait(for: [turned], timeout: timeout) == .completed
    }

    /// Swipes at most `swipes` times until `element` exists. A lazy list creates a row only near the visible area, so a
    /// row below a small display or below large text appears only after a scroll. The caller checks the result.
    func reveal(_ element: XCUIElement, swipingUp: Bool = true, swipes: Int = 4) {
        for _ in 0..<swipes {
            if element.waitForHostedExistence(timeout: 1) { return }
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
