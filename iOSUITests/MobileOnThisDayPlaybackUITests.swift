import XCTest

/// On This Day with a fixture video that really plays: a video plays inside its card only after Play, and opening the
/// viewer stops it first, so two players never run at once.
final class MobileOnThisDayPlaybackUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesOnThisDayFixture",
            "-EncryptedMemoriesPlayableVideoFixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForExistence(timeout: 60), "the fixture library did not load")
    }

    override func tearDown() { app.terminate() }

    func testOpeningTheViewerStopsTheVideoThatPlaysInItsCard() {
        let calendar = app.buttons["library.onThisDay"]
        XCTAssertTrue(calendar.waitForExistence(timeout: 20))
        calendar.tap()
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH '1 year ago, '"))
            .firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "the area did not open")
        for _ in 0..<3 { card.swipeUp() }
        XCTAssertTrue(waitUntil { card.value as? String == "4 of 4" }, "the video card did not come to the front")

        card.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.86)).tap()
        XCTAssertTrue(waitUntil { card.identifier == "onThisDay.card.playing" }, "Play did not start the video")
        let playing = XCTAttachment(screenshot: app.screenshot())
        playing.name = "on-this-day-card-playing"
        playing.lifetime = .keepAlways
        add(playing)

        // A tap on the card opens the viewer; the card's video stops before the viewer starts its own player.
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.4)).tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the viewer did not open")
        let viewer = XCTAttachment(screenshot: app.screenshot())
        viewer.name = "on-this-day-viewer-open"
        viewer.lifetime = .keepAlways
        add(viewer)
        close.tap()

        XCTAssertTrue(card.waitForExistence(timeout: 10), "the area must stay open after the viewer")
        XCTAssertEqual(card.identifier, "onThisDay.card", "the card video kept playing under the viewer")
    }

    private func waitUntil(timeout: TimeInterval = 15, _ condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return condition()
    }
}
