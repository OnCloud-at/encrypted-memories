import XCTest

/// On This Day on the offline fixture account. The fixture holds three photos and one video of today's month and day
/// one year ago and one photo three years ago, next to its ordinary library.
final class MobileOnThisDayUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesOnThisDayFixture",
            "-EncryptedMemoriesFixtureToday", "2026-11-28", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForExistence(timeout: 60), "the fixture library did not load")
    }

    override func tearDown() { app.terminate() }

    func testTheCalendarOpensOneStackPerEarlierYearAndClosesAgain() {
        openArea()

        XCTAssertTrue(card(yearsAgo: 1).exists)
        XCTAssertEqual(card(yearsAgo: 1).value as? String, "1 of 4")
        let threeYears = card(yearsAgo: 3)
        if !threeYears.exists { card(yearsAgo: 1).swipeLeft() }
        XCTAssertTrue(threeYears.waitForExistence(timeout: 5), "the stack of three years ago is missing")
        XCTAssertEqual(threeYears.value as? String, "1 of 1")
        XCTAssertFalse(app.descendants(matching: .any)["No memories on this day"].exists)

        // The calendar control reads as selected exactly while the area shows.
        XCTAssertTrue(calendarButton.isSelected, "the calendar control is not selected while the area shows")
        calendarButton.tap()
        XCTAssertEqual(card(yearsAgo: 1).waitUntilGone(timeout: 10), .completed, "the area did not close")
        XCTAssertTrue(waitUntil { !self.calendarButton.isSelected }, "the calendar control stays selected")
    }

    func testAVerticalFlickBrowsesTheCardsOfOneYear() {
        openArea()
        let stack = card(yearsAgo: 1)

        stack.swipeUp()
        XCTAssertTrue(waitForValue("2 of 4", of: stack), "the next card did not come to the front")
        stack.swipeDown()
        XCTAssertTrue(waitForValue("1 of 4", of: stack), "the previous card did not come back")
    }

    func testTappingAMemoryOpensTheViewer() {
        openArea()

        card(yearsAgo: 1).tap()

        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 10), "the viewer did not open")
    }

    func testAVideoMemoryPlaysOnlyAfterPlay() {
        openArea()
        let stack = card(yearsAgo: 1)
        for _ in 0..<3 { stack.swipeUp() }
        XCTAssertTrue(waitForValue("4 of 4", of: stack), "the video card did not come to the front")
        XCTAssertTrue(stack.label.hasPrefix("1 year ago, Video, "), "VoiceOver must say that the card is a video")

        app.buttons["onThisDay.play.1"].firstMatch.tap()
        // The fixture cannot stream the video: the card stays in the area with its position, and Play never opens
        // the viewer.
        XCTAssertFalse(app.buttons["Close"].waitForExistence(timeout: 3), "Play must not open the viewer")
        XCTAssertTrue(stack.exists)
        XCTAssertEqual(stack.value as? String, "4 of 4")
        // A video that cannot stream does not stay in the playing state, so the card offers Play again, not Pause.
        XCTAssertTrue(waitUntil { stack.identifier == "onThisDay.card" }, "the card stays in the playing state")
    }

    func testThePagerBrowsesTheCardsOfOneYear() {
        openArea()
        let stack = card(yearsAgo: 1)
        let next = app.buttons["onThisDay.next.1"].firstMatch
        let previous = app.buttons["onThisDay.previous.1"].firstMatch
        XCTAssertFalse(previous.isEnabled, "the first card has no previous card")

        next.tap()
        XCTAssertTrue(waitForValue("2 of 4", of: stack), "Next did not bring the next card")
        previous.tap()
        XCTAssertTrue(waitForValue("1 of 4", of: stack), "Previous did not bring the card back")
        for _ in 0..<3 { next.tap() }
        XCTAssertTrue(waitForValue("4 of 4", of: stack))
        XCTAssertFalse(next.isEnabled, "the last card has no next card")
    }

    /// The area's controls respond while the activity pill shows, and no invisible loading cover remains for VoiceOver
    /// once the library has loaded.
    func testNothingInvisibleCoversTheArea() {
        openArea()
        let stack = card(yearsAgo: 1)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "on-this-day-hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)

        app.buttons["onThisDay.next.1"].firstMatch.tap()
        XCTAssertTrue(waitForValue("2 of 4", of: stack), "the Next button of the area did not respond")
        XCTAssertFalse(
            app.otherElements["Loading your library…"].exists, "the faded loading cover is still an element")
    }

    /// Every horizontal swipe that starts on a card changes its photo, whatever its speed, length or start point on the
    /// card: to the left the next photo, to the right the previous one. The viewer then closes onto the same card.
    func testEveryHorizontalSwipeOnACardChangesItsPhoto() {
        openArea()
        let stack = card(yearsAgo: 1)
        let speeds: [XCUIGestureVelocity] = [
            .slow, .default, .fast, XCUIGestureVelocity(600), XCUIGestureVelocity(3_000),
        ]
        let starts: [CGFloat] = [0.5, 0.2, 0.8, 0.5, 0.35]
        let lengths: [CGFloat] = [40, 90, 160, 260, 60]
        var index = 1
        for attempt in 0..<20 {
            // Up to the last photo and back, so every swipe has a photo to show.
            let toNext = (attempt / 3).isMultiple(of: 2)
            let from = stack.coordinate(withNormalizedOffset: CGVector(dx: starts[attempt % 5], dy: 0.5))
            let length = lengths[attempt % 5]
            from.press(
                forDuration: 0.02, thenDragTo: from.withOffset(CGVector(dx: toNext ? -length : length, dy: 6)),
                withVelocity: speeds[attempt % 5], thenHoldForDuration: 0)
            index = min(max(index + (toNext ? 1 : -1), 1), 4)
            XCTAssertTrue(
                waitForValue("\(index) of 4", of: stack), "swipe \(attempt + 1) on the card did not change the photo")
        }

        stack.tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the viewer did not open")
        close.tap()
        XCTAssertTrue(waitForValue("\(index) of 4", of: stack), "the stack lost its card while the viewer was open")
    }

    /// Every horizontal swipe that starts on a year's text, or in the gap between the stacks, scrolls the year row,
    /// whatever its speed; it never changes a photo.
    func testEveryHorizontalSwipeOnTheTextScrollsTheYears() {
        openArea()
        let first = card(yearsAgo: 1)
        let later = card(yearsAgo: 3)
        let window = app.windows.firstMatch.frame
        let speeds: [XCUIGestureVelocity] = [.slow, .default, .fast, XCUIGestureVelocity(800)]
        for attempt in 0..<20 {
            let toLater = attempt.isMultiple(of: 2)
            let shown = toLater ? first : later
            let start: XCUICoordinate
            switch attempt % 4 {
            case 0:
                start = app.buttons["onThisDay.reveal.\(toLater ? 1 : 3)"].firstMatch.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            case 1: start = shown.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.13))
            case 2: start = shown.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.35))
            default: start = shown.coordinate(withNormalizedOffset: CGVector(dx: 1.12, dy: 0.5))
            }
            start.press(
                forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: toLater ? -220 : 220, dy: 8)),
                withVelocity: speeds[attempt % 4], thenHoldForDuration: 0)
            let target = toLater ? later : first
            XCTAssertTrue(
                waitUntil { target.exists && target.frame.minX >= 0 && target.frame.minX < window.midX },
                "swipe \(attempt + 1) on the text did not scroll the years")
            XCTAssertEqual(first.value as? String, "1 of 4", "swipe \(attempt + 1) on the text changed a photo")
        }
    }

    /// A link that arrives in selection mode ends it first, so the area shows its memories.
    func testTheOnThisDayLinkEndsSelectionModeFirst() throws {
        let select = app.buttons["Select"]
        XCTAssertTrue(select.waitForExistence(timeout: 20))
        select.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 10), "selection mode did not start")

        try openLink("encryptedmemories://onthisday")

        XCTAssertTrue(card(yearsAgo: 1).waitForExistence(timeout: 20), "the link did not show the area")
        XCTAssertTrue(app.buttons["Select"].waitForExistence(timeout: 10), "selection mode did not end")
    }

    func testShowInLibraryClosesTheAreaAndRevealsThePhoto() {
        openArea()

        app.buttons["onThisDay.reveal.1"].firstMatch.tap()

        XCTAssertEqual(card(yearsAgo: 1).waitUntilGone(timeout: 10), .completed, "the area did not close")
        let revealed = app.descendants(matching: .any)[gridLabel(forYearsAgo: 1, hour: 9)]
        XCTAssertTrue(revealed.waitForExistence(timeout: 10), "the revealed photo is not in the grid")
        // The memories are the oldest photos of the fixture, so the jump stops at the oldest edge: the photo is fully
        // visible below the navigation bar, not necessarily in the centre.
        let window = app.windows.firstMatch.frame
        let bar = app.navigationBars.firstMatch.frame
        XCTAssertTrue(window.contains(revealed.frame), "the revealed photo is not fully on screen")
        XCTAssertGreaterThanOrEqual(revealed.frame.minY, bar.maxY - 1, "the revealed photo sits under the bar")
    }

    func testClosingTheAreaReturnsTheLibraryToItsPlace() throws {
        let photo = try app.visiblePhoto(beside: app.verticalTabColumn())
        let label = photo.label
        let before = photo.frame

        openArea()
        let moved = app.descendants(matching: .any)[label].firstMatch
        XCTAssertTrue(waitUntil { moved.frame.minY > before.minY + 40 }, "the library did not move down for the area")
        // The area keeps the height of its stacks; the library stays visible below it.
        let window = app.windows.firstMatch.frame
        XCTAssertLessThan(moved.frame.minY - before.minY, window.height / 2, "the area covers the library")
        calendarButton.tap()
        XCTAssertEqual(card(yearsAgo: 1).waitUntilGone(timeout: 10), .completed)

        let after = app.descendants(matching: .any)[label].firstMatch
        XCTAssertTrue(waitUntil { abs(after.frame.minY - before.minY) < 1 }, "the library did not return")
        XCTAssertEqual(after.frame.size, before.size)
    }

    func testTheOnThisDayLinkOpensTheArea() throws {
        try openLink("encryptedmemories://onthisday")

        XCTAssertTrue(card(yearsAgo: 1).waitForExistence(timeout: 20), "the link did not open On This Day")
    }

    // MARK: Helpers

    private func openLink(_ link: String) throws {
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: link)))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let confirm = springboard.buttons["Open"]
        if confirm.waitForExistence(timeout: 2) { confirm.tap() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }

    private var calendarButton: XCUIElement { app.buttons["library.onThisDay"] }

    private func openArea() {
        XCTAssertTrue(calendarButton.waitForExistence(timeout: 20), "the library has no On This Day button")
        XCTAssertTrue(waitUntil { self.calendarButton.isEnabled }, "the On This Day button stays disabled")
        calendarButton.tap()
        XCTAssertTrue(card(yearsAgo: 1).waitForExistence(timeout: 10), "the area did not open")
    }

    /// The shown card of a year: VoiceOver reads "1 year ago, <day>" and its position as the value.
    private func card(yearsAgo: Int) -> XCUIElement {
        let prefix = yearsAgo == 1 ? "1 year ago, " : "\(yearsAgo) years ago, "
        return app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    /// The grid's VoiceOver label of a fixture memory, written with the same formatter as the grid.
    private func gridLabel(forYearsAgo years: Int, hour: Int) -> String {
        let calendar = Calendar.current
        let today = calendar.date(from: DateComponents(year: 2026, month: 11, day: 28))!
        let day = calendar.date(byAdding: .year, value: -years, to: today)!
        let time = calendar.date(byAdding: .hour, value: hour, to: day)!
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "Photo, \(formatter.string(from: time))"
    }

    private func waitForValue(_ value: String, of element: XCUIElement) -> Bool {
        waitUntil { element.value as? String == value }
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return condition()
    }
}

/// At a large text size the stacks are wide, so the next year peeks in at the edge of the row. A drag on that thin strip
/// scrolls the years; a drag on a fully visible card changes its photo.
final class MobileOnThisDayPeekUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesOnThisDayFixture",
            "-EncryptedMemoriesFixtureToday", "2026-11-28", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM",
        ]
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForExistence(timeout: 60), "the fixture library did not load")
    }

    override func tearDown() { app.terminate() }

    func testADragOnAPeekingCardScrollsTheYears() throws {
        let calendar = app.buttons["library.onThisDay"]
        XCTAssertTrue(calendar.waitForExistence(timeout: 20))
        calendar.tap()
        let first = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH '1 year ago, '"))
            .firstMatch
        let peeking = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH '3 years ago, '"))
            .firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10), "the area did not open")
        let window = app.windows.firstMatch.frame
        let card = peeking.frame
        let shown = max(0, min(window.maxX, card.maxX) - max(window.minX, card.minX)) / card.width
        try XCTSkipUnless(peeking.exists && shown > 0.05 && shown < 0.55, "this layout shows no peeking card")
        // A drag on the fully visible card changes its photo.
        first.swipeLeft(velocity: .slow)
        XCTAssertTrue(waitUntil { first.value as? String == "2 of 4" }, "a drag on a visible card kept its photo")

        let strip = app.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: (max(card.minX, window.minX) + window.maxX) / 2, dy: card.midY))
        strip.press(
            forDuration: 0.02, thenDragTo: strip.withOffset(CGVector(dx: -window.width * 0.5, dy: 4)),
            withVelocity: .default, thenHoldForDuration: 0)

        XCTAssertTrue(waitUntil { peeking.frame.minX < card.minX - 40 }, "a drag on the peeking strip did not scroll")
        XCTAssertEqual(first.value as? String, "2 of 4", "a drag on the peeking strip changed a photo")
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return condition()
    }
}
