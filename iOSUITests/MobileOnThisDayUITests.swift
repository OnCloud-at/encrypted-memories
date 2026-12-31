import UIKit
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
        XCTAssertTrue(app.firstPhoto.waitForHostedExistence(), "the fixture library did not load")
    }

    override func tearDown() { app.terminate() }

    /// VoiceOver names each control of a stack with the stack's year.
    func testEveryControlOfAStackNamesItsYear() {
        openOnThisDayArea(in: app)
        XCTAssertEqual(app.buttons["onThisDay.reveal.1"].firstMatch.label, "Show in Library, 1 year ago")
        XCTAssertEqual(app.buttons["onThisDay.next.1"].firstMatch.label, "Next photo, 1 year ago")
        XCTAssertEqual(app.buttons["onThisDay.previous.1"].firstMatch.label, "Previous photo, 1 year ago")
        let next = app.buttons["onThisDay.next.1"].firstMatch
        for _ in 0..<3 { app.tapOnScreen(next) }
        XCTAssertTrue(waitForValue("4 of 4", of: app.onThisDayCard(yearsAgo: 1)), "the video card did not show")
        XCTAssertEqual(app.buttons["onThisDay.play.1"].firstMatch.label, "Play, 1 year ago")
    }

    func testTheCalendarOpensOneStackPerEarlierYearAndClosesAgain() {
        openOnThisDayArea(in: app)

        XCTAssertTrue(app.onThisDayCard(yearsAgo: 1).exists)
        XCTAssertEqual(app.onThisDayCard(yearsAgo: 1).value as? String, "1 of 4")
        let threeYears = app.onThisDayCard(yearsAgo: 3)
        XCTAssertTrue(threeYears.waitForHostedExistence(), "the stack of three years ago is missing")
        XCTAssertEqual(threeYears.value as? String, "1 of 1")
        XCTAssertFalse(app.descendants(matching: .any)["No memories on this day"].exists)

        // The calendar control reads as selected exactly while the area shows.
        XCTAssertTrue(app.onThisDayButton.isSelected, "the calendar control is not selected while the area shows")
        app.onThisDayButton.tap()
        XCTAssertEqual(app.onThisDayCard(yearsAgo: 1).waitUntilGone(timeout: 10), .completed, "the area did not close")
        XCTAssertTrue(waitUntil { !self.app.onThisDayButton.isSelected }, "the calendar control stays selected")
    }

    func testAVerticalFlickBrowsesTheCardsOfOneYear() {
        openOnThisDayArea(in: app)
        let stack = app.onThisDayCard(yearsAgo: 1)

        stack.swipeUp()
        XCTAssertTrue(waitForValue("2 of 4", of: stack), "the next card did not come to the front")
        stack.swipeDown()
        XCTAssertTrue(waitForValue("1 of 4", of: stack), "the previous card did not come back")
    }

    func testSwipingInTheViewerContinuesAcrossMemoryYears() {
        openOnThisDayArea(in: app)
        let older = app.onThisDayCard(yearsAgo: 3)
        XCTAssertTrue(older.waitForHostedExistence(), "the older memory is missing")
        app.tapOnScreen(older)
        XCTAssertTrue(app.buttons["Close"].waitForHostedExistence(), "the viewer did not open")

        let video = app.cells.matching(NSPredicate(format: "label == 'Video' AND selected == true")).firstMatch
        XCTAssertFalse(video.exists, "the older memory opens on its own photo")
        app.swipeRight()
        XCTAssertTrue(
            video.waitForHostedExistence(), "swiping connects the older photo with the newer year's last item")
    }

    func testTheCardMenuSharesTheShownPhoto() {
        openOnThisDayArea(in: app)
        let card = app.onThisDayCard(yearsAgo: 1)
        XCTAssertTrue(card.waitForHostedExistence())
        app.pressOnScreen(card, forDuration: 1.2)
        let share = app.buttons["Share"]
        XCTAssertTrue(share.waitForHostedExistence(), "the card menu must offer Share")
        share.tap()
        let preview = app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", "memory-1y-0")
        ).firstMatch
        XCTAssertTrue(preview.waitForHostedExistence(), "the native share sheet must preview the shown memory")
    }

    func testAVideoMemoryPlaysOnlyAfterPlay() {
        openOnThisDayArea(in: app)
        let stack = app.onThisDayCard(yearsAgo: 1)
        for _ in 0..<3 { stack.swipeUp() }
        XCTAssertTrue(waitForValue("4 of 4", of: stack), "the video card did not come to the front")
        XCTAssertTrue(stack.label.hasPrefix("1 year ago, Video, "), "VoiceOver must say that the card is a video")

        app.tapOnScreen(app.buttons["onThisDay.play.1"].firstMatch)
        // The fixture cannot stream the video: the card stays in the area with its position, and Play never opens
        // the viewer.
        XCTAssertFalse(app.buttons["Close"].waitForExistence(timeout: 3), "Play must not open the viewer")
        XCTAssertTrue(stack.exists)
        XCTAssertEqual(stack.value as? String, "4 of 4")
        // A video that cannot stream does not stay in the playing state, so the card offers Play again, not Pause.
        XCTAssertTrue(waitUntil { stack.identifier == "onThisDay.card" }, "the card stays in the playing state")
    }

    func testThePagerBrowsesTheCardsOfOneYear() {
        openOnThisDayArea(in: app)
        let stack = app.onThisDayCard(yearsAgo: 1)
        let next = app.buttons["onThisDay.next.1"].firstMatch
        let previous = app.buttons["onThisDay.previous.1"].firstMatch
        XCTAssertFalse(previous.isEnabled, "the first card has no previous card")

        app.tapOnScreen(next)
        XCTAssertTrue(waitForValue("2 of 4", of: stack), "Next did not bring the next card")
        app.tapOnScreen(previous)
        XCTAssertTrue(waitForValue("1 of 4", of: stack), "Previous did not bring the card back")
        for _ in 0..<3 { app.tapOnScreen(next) }
        XCTAssertTrue(waitForValue("4 of 4", of: stack))
        XCTAssertFalse(next.isEnabled, "the last card has no next card")
    }

    /// The area's controls respond while the activity pill shows, and no invisible loading cover remains for VoiceOver
    /// once the library has loaded.
    func testNothingInvisibleCoversTheArea() {
        openOnThisDayArea(in: app)
        let stack = app.onThisDayCard(yearsAgo: 1)
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "on-this-day-hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)

        app.tapOnScreen(app.buttons["onThisDay.next.1"].firstMatch)
        XCTAssertTrue(waitForValue("2 of 4", of: stack), "the Next button of the area did not respond")
        XCTAssertFalse(
            app.otherElements["Loading your library…"].exists, "the faded loading cover is still an element")
    }

    /// A link that arrives in selection mode ends it first, so the area shows its memories.
    func testTheOnThisDayLinkEndsSelectionModeFirst() throws {
        let select = app.buttons["Select"]
        XCTAssertTrue(select.waitForHostedExistence())
        select.tap()
        XCTAssertTrue(app.buttons["Done"].waitForHostedExistence(), "selection mode did not start")

        try app.openThroughTheSystem("encryptedmemories://onthisday")

        XCTAssertTrue(app.onThisDayCard(yearsAgo: 1).waitForHostedExistence(), "the link did not show the area")
        XCTAssertTrue(app.buttons["Select"].waitForHostedExistence(), "selection mode did not end")
    }

    func testShowInLibraryClosesTheAreaAndRevealsThePhoto() {
        openOnThisDayArea(in: app)

        app.tapOnScreen(app.buttons["onThisDay.reveal.1"].firstMatch)

        XCTAssertEqual(app.onThisDayCard(yearsAgo: 1).waitUntilGone(timeout: 10), .completed, "the area did not close")
        let revealed = app.descendants(matching: .any)[gridLabel(forYearsAgo: 1, hour: 9)]
        XCTAssertTrue(revealed.waitForHostedExistence(), "the revealed photo is not in the grid")
        XCTAssertTrue(
            waitUntil { self.app.liesOnScreenClearOfBars(revealed.frame) },
            "the revealed photo is clipped or covered by a bar")
        app.tapOnScreen(revealed)
        XCTAssertTrue(app.buttons["Close"].waitForHostedExistence(), "the revealed photo did not open")
    }

    /// Hide Memory takes the shown photo out of its stack, and Undo puts it back on its card. Settings lists the hidden
    /// memories; Show Again and Show All Again bring them back into their stack.
    func testHideMemoryTakesThePhotoOutAndUndoOrSettingsBringItBack() {
        openOnThisDayArea(in: app)
        let card = app.onThisDayCard(yearsAgo: 1)
        XCTAssertTrue(waitForValue("1 of 4", of: card), "the stack of one year ago does not hold four photos")
        let hide = app.buttons["Hide Memory"]

        app.pressOnScreen(card, forDuration: 1.2)
        XCTAssertTrue(hide.waitForHostedExistence(), "the card's menu has no Hide Memory")
        hide.tap()
        XCTAssertTrue(waitForValue("1 of 3", of: card), "the hidden photo stayed in its stack")
        XCTAssertTrue(app.staticTexts["Memory hidden"].waitForExistence(timeout: 5), "no undo notice")
        app.buttons["Undo"].firstMatch.tap()
        XCTAssertTrue(waitForValue("1 of 4", of: card), "Undo did not bring the photo back")

        // Hide the first two photos; the card then shows the third.
        for remaining in ["1 of 3", "1 of 2"] {
            app.pressOnScreen(card, forDuration: 1.2)
            XCTAssertTrue(hide.waitForHostedExistence(), "the card's menu has no Hide Memory")
            hide.tap()
            XCTAssertTrue(waitForValue(remaining, of: card), "the hidden photo stayed in its stack")
        }

        app.settingsButton.tap()
        let row = app.buttons["onThisDay.settings"]
        XCTAssertTrue(row.waitForHostedExistence(), "Settings has no On This Day row")
        row.tap()
        let showAgain = app.buttons.matching(identifier: "onThisDay.hidden.showAgain")
        XCTAssertTrue(showAgain.firstMatch.waitForHostedExistence(), "Settings does not list the hidden memories")
        XCTAssertTrue(waitUntil { showAgain.count == 2 }, "Settings does not list both hidden memories")
        XCTAssertTrue(showAgain.firstMatch.label.hasPrefix("Show Again, "), "Show Again does not name its memory")
        showAgain.firstMatch.tap()
        XCTAssertTrue(waitUntil { showAgain.count == 1 }, "the shown memory stayed in the list")
        app.buttons["onThisDay.hidden.showAllAgain"].tap()
        XCTAssertTrue(
            app.staticTexts["No hidden memories"].waitForHostedExistence(), "Show All Again left a hidden memory")
        app.backButton(to: "Settings").tap()
        app.buttons["Done"].tap()
        // The photos return to their places in front of the photo that the card shows now; only Undo puts a photo on
        // the card.
        XCTAssertTrue(waitForValue("3 of 4", of: card), "Show Again did not bring the photos back")
    }

    func testClosingTheAreaReturnsTheLibraryToItsPlace() throws {
        let photo = try app.visiblePhoto(beside: app.verticalTabColumn())
        let label = photo.label
        let before = photo.frame

        openOnThisDayArea(in: app)
        let moved = app.descendants(matching: .any)[label].firstMatch
        XCTAssertTrue(waitUntil { moved.frame.minY > before.minY + 40 }, "the library did not move down for the area")
        // The area keeps the height of its stacks; the library stays visible below it.
        let window = app.windows.firstMatch.frame
        XCTAssertLessThan(moved.frame.minY - before.minY, window.height / 2, "the area covers the library")
        app.onThisDayButton.tap()
        XCTAssertEqual(app.onThisDayCard(yearsAgo: 1).waitUntilGone(timeout: 10), .completed)

        let after = app.descendants(matching: .any)[label].firstMatch
        XCTAssertTrue(waitUntil { abs(after.frame.minY - before.minY) < 1 }, "the library did not return")
        XCTAssertEqual(after.frame.size, before.size)
    }

    func testTheOnThisDayLinkOpensTheArea() throws {
        try app.openThroughTheSystem("encryptedmemories://onthisday")

        XCTAssertTrue(app.onThisDayCard(yearsAgo: 1).waitForHostedExistence(), "the link did not open On This Day")
    }

    // MARK: Helpers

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
}

/// At a large text size the stacks are wide, so the next year peeks in at the edge of the row, on iPhone 17 and on
/// the wider outer display of iPhone Duo alike. A drag on that thin strip
/// scrolls the years; a drag on a fully visible card changes its photo.
final class MobileOnThisDayPeekUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        // On the 11-inch iPad and the open Duo, accessibility XXXL leaves a strip of the third card.
        // Use the active display size before launch because the Duo can still report its outer window.
        let width = XCUIScreen.main.screenshot().image.size.width
        let textSize: UIContentSizeCategory =
            width > 820 ? .accessibilityExtraExtraExtraLarge : .accessibilityExtraLarge
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesOnThisDayFixture",
            "-EncryptedMemoriesFixtureToday", "2026-11-28", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-EncryptedMemoriesOnThisDayManyYearsFixture",
            "-UIPreferredContentSizeCategoryName", textSize.rawValue,
        ]
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForHostedExistence(), "the fixture library did not load")
    }

    override func tearDown() { app.terminate() }

    func testADragOnAPeekingCardScrollsTheYears() {
        openOnThisDayArea(in: app)
        let first = app.onThisDayCard(yearsAgo: 1)
        let window = app.windows.firstMatch.frame
        // The part of the row that nothing covers ends where the library's grid ends: on the outer display of iPhone
        // Duo a column of bar buttons covers the trailing edge, and the app counts a card only beside it.
        let photos = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo, '"))
        let uncoveredMaxX = min(window.maxX, photos.allElementsBoundByIndex.map(\.frame.maxX).max() ?? window.maxX)
        // The card of a later year that shows less than 60 % of its width beside that edge, the share below which a
        // card belongs to the text zone (OnThisDaySwipe.minimumVisibleShare). Measured at this text size: 0.36 on
        // iPhone 17, 0.22 on iPhone Duo.
        let cards = app.descendants(matching: .any).matching(identifier: "onThisDay.card").allElementsBoundByIndex
        let peeking = cards.first { card in
            let frame = card.frame
            let shown = max(0, min(uncoveredMaxX, frame.maxX) - max(window.minX, frame.minX)) / frame.width
            return frame.minX > window.minX && shown > 0.05 && shown < 0.6
        }
        guard let peeking else {
            return XCTFail("the year row shows no card that peeks in at its edge")
        }
        let card = peeking.frame
        // A drag on the fully visible card changes its photo.
        first.swipeLeft(velocity: .slow)
        XCTAssertTrue(waitUntil { first.value as? String == "2 of 4" }, "a drag on a visible card kept its photo")

        let strip = app.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: (max(card.minX, window.minX) + uncoveredMaxX) / 2, dy: card.midY))
        strip.press(
            forDuration: 0.02, thenDragTo: strip.withOffset(CGVector(dx: -window.width * 0.5, dy: 4)),
            withVelocity: .default, thenHoldForDuration: 0)

        XCTAssertTrue(waitUntil { peeking.frame.minX < card.minX - 40 }, "a drag on the peeking strip did not scroll")
        XCTAssertEqual(first.value as? String, "2 of 4", "a drag on the peeking strip changed a photo")
    }
}

/// The swipe rules of a year stack, 20 swipes for each zone, on the fixture with memories in six years, so the year row
/// scrolls on every iPhone.
final class MobileOnThisDaySwipeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesOnThisDayFixture",
            "-EncryptedMemoriesOnThisDayManyYearsFixture",
            "-EncryptedMemoriesFixtureToday", "2026-11-28", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForHostedExistence(), "the fixture library did not load")
    }

    override func tearDown() { app.terminate() }

    /// Every horizontal swipe that starts on a card changes its photo, whatever its speed, length or start point on the
    /// card: to the left the next photo, to the right the previous one. The viewer then closes onto the same card.
    func testEveryHorizontalSwipeOnACardChangesItsPhoto() {
        openOnThisDayArea(in: app)
        let stack = app.onThisDayCard(yearsAgo: 1)
        let speeds: [XCUIGestureVelocity] = [
            .slow, .default, .fast, XCUIGestureVelocity(600), XCUIGestureVelocity(3_000),
        ]
        // No start close to the leading edge: on iPhone Duo a flick outward from there is the system's Reachability
        // gesture (iOS 27.3), which cancels the touch.
        let starts: [CGFloat] = [0.5, 0.4, 0.8, 0.5, 0.35]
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

        app.tapOnScreen(stack)
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForHostedExistence(), "the viewer did not open")
        close.tap()
        XCTAssertTrue(waitForValue("\(index) of 4", of: stack), "the stack lost its card while the viewer was open")
    }

    /// Every horizontal swipe that starts in the gap between two stacks, at the height of the titles, of the counters
    /// or of the cards, scrolls the year row, whatever its speed; it never changes a photo. The gaps belong to the text
    /// zone (OnThisDaySwipe). A drag that starts on a stack's title or counter is not part of this test: XCUITest does
    /// not scroll the row from there, also when the stack has no gesture, focus or key handler at all, while the same
    /// drag from the gap does. That start stays a manual check on a device.
    func testEveryHorizontalSwipeInTheGapScrollsTheYears() throws {
        openOnThisDayArea(in: app)
        let speeds: [XCUIGestureVelocity] = [.slow, .default, .fast, XCUIGestureVelocity(800)]
        for attempt in 0..<20 {
            let toLater = attempt.isMultiple(of: 2)
            let before = try cardSnapshots()
            guard let leading = leadingYear(in: before) else { return XCTFail("the year row shows no stack") }
            let shown = app.onThisDayCard(yearsAgo: leading).frame
            let title = app.buttons["onThisDay.reveal.\(leading)"].firstMatch.frame
            guard let next = before.map(\.frame.minX).filter({ $0 > shown.maxX }).min() else {
                return XCTFail("no stack follows the stack of \(leading) years ago")
            }
            // Halfway between the cards behind the shown card and the next card: no card and no touch slop there.
            let gapX = (shown.maxX + 14 + next) / 2
            let heights = [title.midY, title.maxY + 22, shown.midY, shown.minY + shown.height * 0.25]
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: gapX, dy: heights[attempt % 4]))
            start.press(
                forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: toLater ? -220 : 220, dy: 8)),
                withVelocity: speeds[attempt % 4], thenHoldForDuration: 0)
            XCTAssertTrue(
                waitUntil {
                    guard let row = try? self.cardSnapshots(), let now = self.leadingYear(in: row) else { return false }
                    return toLater ? now > leading : now < leading
                }, "swipe \(attempt + 1) in the gap did not scroll the years")
            // Every stack still shows its first photo; the stack of one year ago can be off screen.
            let after = try cardSnapshots()
            XCTAssertFalse(after.isEmpty, "the year row lost all its cards")
            for card in after {
                XCTAssertTrue(
                    (card.value as? String)?.hasPrefix("1 of ") == true, "swipe \(attempt + 1) changed a photo")
            }
        }
    }

    private func cardSnapshots() throws -> [any XCUIElementSnapshot] {
        try app.snapshot().matchingSubtree { $0.identifier == "onThisDay.card" }
    }

    /// The year of the first stack whose card shows at least half of its width: where the year row rests.
    private func leadingYear(in cards: [any XCUIElementSnapshot]) -> Int? {
        let window = app.windows.firstMatch.frame
        return cards.filter { $0.frame.midX > window.minX && $0.frame.midX < window.maxX }
            .min { $0.frame.minX < $1.frame.minX }
            .flatMap { Int($0.label.prefix { $0.isNumber }) }
    }
}

/// What the On This Day area says when it has nothing to show, on the offline fixture library: its photos were all
/// taken on the 12th of January to June 2026.
final class MobileOnThisDayEmptyUITests: XCTestCase {
    private var app: XCUIApplication!

    override func tearDown() { app?.terminate() }

    private func launch(today: String) {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesFixtureToday", today,
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
    }

    private func openArea() {
        let button = app.onThisDayButton
        XCTAssertTrue(button.waitForHostedExistence(), "the library has no On This Day button")
        XCTAssertTrue(waitUntil { button.isEnabled }, "the On This Day button stays disabled")
        button.tap()
    }

    /// A day without memories names the next day that has some. It is the 12th of January in the next year, so the
    /// line shows the year. The fixture photos are from 2026, so 2027 is the first year with an earlier photo.
    func testADayWithoutMemoriesNamesTheNextDayWithMemories() {
        launch(today: "2027-11-28")
        openArea()
        XCTAssertTrue(app.staticTexts["No memories on this day"].waitForHostedExistence())
        XCTAssertTrue(app.staticTexts["Next memories on January 12, 2028"].waitForHostedExistence())
    }

    /// A next day later in the same year keeps the short date: the 12th of January, from New Year's Day on.
    func testANextDayLaterInTheYearShowsNoYear() {
        launch(today: "2027-01-01")
        openArea()
        XCTAssertTrue(app.staticTexts["No memories on this day"].waitForHostedExistence())
        XCTAssertTrue(app.staticTexts["Next memories on January 12"].waitForHostedExistence())
    }

    /// Photos from this year are no earlier photos: a library with only 2026 photos says when memories come, and
    /// names no next day.
    func testALibraryWithOnlyPhotosFromThisYearSaysWhenMemoriesAppear() {
        launch(today: "2026-11-28")
        openArea()
        let sentence = app.staticTexts["Memories appear here once your library has photos from an earlier year."]
        XCTAssertTrue(sentence.waitForHostedExistence())
        XCTAssertFalse(app.staticTexts["No memories on this day"].exists)
    }

    /// Before every photo of the library there is no photo from an earlier year: one sentence says when memories come.
    func testALibraryWithoutEarlierPhotosSaysWhenMemoriesAppear() {
        launch(today: "2025-11-28")
        openArea()
        let sentence = app.staticTexts["Memories appear here once your library has photos from an earlier year."]
        XCTAssertTrue(sentence.waitForHostedExistence())
        XCTAssertFalse(app.staticTexts["No memories on this day"].exists)
    }
}
