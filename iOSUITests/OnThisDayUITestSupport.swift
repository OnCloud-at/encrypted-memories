import XCTest

/// What the On This Day UI tests share: the area's control, its cards and the waits for them.
extension XCUIApplication {
    /// The calendar control in the library's top bar.
    var onThisDayButton: XCUIElement { buttons["library.onThisDay"] }

    /// The shown card of a year: VoiceOver reads "1 year ago, <day>" and its position as the value.
    func onThisDayCard(yearsAgo: Int) -> XCUIElement {
        let prefix = yearsAgo == 1 ? "1 year ago, " : "\(yearsAgo) years ago, "
        let card = NSPredicate(
            format: "identifier IN %@ AND label BEGINSWITH %@", ["onThisDay.card", "onThisDay.card.playing"], prefix)
        return descendants(matching: .any).matching(card).firstMatch
    }
}

extension XCTestCase {
    /// Opens the On This Day area with its calendar control and waits for the stack of one year ago.
    func openOnThisDayArea(in app: XCUIApplication) {
        var button = app.onThisDayButton
        let more = app.navigationBars.buttons["More"]
        if !button.exists, more.exists {
            more.tap()
            // The system menu exposes the title but drops the toolbar item's identifier.
            button = app.collectionViews.buttons["On This Day"]
        }
        XCTAssertTrue(button.waitForHostedExistence(), "the library has no On This Day button")
        XCTAssertTrue(waitUntil { button.isEnabled }, "the On This Day button stays disabled")
        button.tap()
        XCTAssertTrue(app.onThisDayCard(yearsAgo: 1).waitForHostedExistence(), "the area did not open")
    }

    /// Whether `condition` holds within `timeout` seconds; it is checked every 0.2 seconds.
    func waitUntil(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return condition()
    }

    /// Whether `element` reads `value` within the default wait.
    func waitForValue(_ value: String, of element: XCUIElement) -> Bool {
        waitUntil { element.value as? String == value }
    }
}
