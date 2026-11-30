import XCTest

/// On This Day at the largest accessibility text size in landscape: the area caps its height and scrolls, so the
/// pager and Show in Library stay reachable and the library stays visible below it.
final class MobileOnThisDayLargeTextUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesOnThisDayFixture",
            "-EncryptedMemoriesFixtureToday", "2026-11-28", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForExistence(timeout: 60), "the fixture library did not load")
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
    }

    func testAtTheLargestTextSizeInLandscapeShowInLibraryStaysReachable() {
        XCUIDevice.shared.orientation = .landscapeLeft
        openOnThisDayArea(in: app)
        let card = app.onThisDayCard(yearsAgo: 1)

        let show = app.buttons["onThisDay.reveal.1"].firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        // The area keeps at most 60 % of the library's height, so the library stays visible below it.
        XCTAssertTrue(app.firstPhoto.exists, "the library is not visible below the area")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "on-this-day-ax5-landscape"
        attachment.lifetime = .keepAlways
        add(attachment)

        // The button sits below the card in the area's own scroll view. Drags beside the card (a flick on the card
        // changes the card) scroll the area up; the point is fixed on screen, taken from where the card starts.
        let cardFrame = card.frame
        let start = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: cardFrame.maxX + 30, dy: cardFrame.maxY))
        for _ in 0..<5 {
            start.press(
                forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -110)), withVelocity: .slow,
                thenHoldForDuration: 0.2)
        }
        var resting = show.frame
        for _ in 0..<20 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            if show.frame == resting { break }
            resting = show.frame
        }
        let scrolled = XCTAttachment(screenshot: app.screenshot())
        scrolled.name = "on-this-day-ax5-landscape-scrolled"
        scrolled.lifetime = .keepAlways
        add(scrolled)
        let window = app.windows.firstMatch.frame
        XCTAssertTrue(window.contains(show.frame), "Show in Library is out of reach: \(show.frame)")
        // XCTest calls a button inside a scrolled SwiftUI scroll view not hittable although it shows; the touch goes
        // to its visible centre, and the closing area proves that the button took it.
        show.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertEqual(card.waitUntilGone(timeout: 10), .completed, "the area did not close")
    }

    /// A drag about 40 degrees off the horizontal on a card changes its photo by its horizontal direction, whether the
    /// area is capped (iPhone 17) or shows all of its content (iPhone Duo); neither the area nor the year row scrolls.
    func testADiagonalDragOnACardChangesItsPhoto() {
        XCUIDevice.shared.orientation = .landscapeLeft
        openOnThisDayArea(in: app)
        let card = app.onThisDayCard(yearsAgo: 1)
        let show = app.buttons["onThisDay.reveal.1"].firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        let areaTop = show.frame.minY
        let cardLeft = card.frame.minX

        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: card.frame.midX, dy: card.frame.midY))
        start.press(
            forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -100, dy: 84)), withVelocity: .slow,
            thenHoldForDuration: 0)

        XCTAssertTrue(waitForValue("2 of 4", of: card), "the diagonal drag did not change the photo")
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(show.frame.minY, areaTop, accuracy: 2, "the diagonal drag scrolled the area")
        XCTAssertEqual(card.frame.minX, cardLeft, accuracy: 2, "the diagonal drag scrolled the year row")
    }

    /// A vertical drag on a card follows the area's cap. While the capped area scrolls, the drag scrolls the area and
    /// keeps the card; the pager still changes it. While the area shows all of its content, a vertical flick changes
    /// the card, as at every text size. Each device of the local UI gate shows one case at this text size, measured:
    /// iPhone 17 caps the area; the outer display of iPhone Duo, since the year title replaced the Show in Library row,
    /// shows all of it.
    func testAVerticalDragOnACardFollowsTheCapOfTheArea() {
        // The simulator's model, not its name, which a person can change: iPhone18,3 is iPhone 17, iPhone19,4 is iPhone
        // Duo.
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "an unknown model"
        let measured = ["iPhone18,3": true, "iPhone19,4": false]
        guard let expectsCap = measured[model] else {
            return XCTFail("no measured cap for \(model); measure it and add it to this test")
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        openOnThisDayArea(in: app)
        let card = app.onThisDayCard(yearsAgo: 1)
        let show = app.buttons["onThisDay.reveal.1"].firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        let scrolls = app.descendants(matching: .any)["onThisDay.area.scrolls"]
        let fits = app.descendants(matching: .any)["onThisDay.area"]
        XCTAssertTrue(waitUntil { scrolls.exists || fits.exists }, "the area shows neither of its states")
        let capped = scrolls.exists
        XCTAssertEqual(capped, expectsCap, "the area on \(model) is \(capped ? "" : "not ")capped")
        let before = show.frame.minY

        let middle = card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(
            forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow,
            thenHoldForDuration: 0.2)
        RunLoop.current.run(until: Date().addingTimeInterval(1))

        if capped {
            XCTAssertEqual(card.value as? String, "1 of 4", "the drag changed the card instead of scrolling the area")
            XCTAssertLessThan(show.frame.minY, before - 20, "the drag did not scroll the area")
        } else {
            XCTAssertEqual(card.value as? String, "2 of 4", "a vertical flick on the card of the uncapped area kept it")
        }
    }
}
