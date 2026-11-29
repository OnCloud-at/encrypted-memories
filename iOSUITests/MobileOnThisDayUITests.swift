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

        app.buttons["Show in Library"].firstMatch.tap()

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
