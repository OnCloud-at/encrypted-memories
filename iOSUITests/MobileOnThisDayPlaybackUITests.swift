import XCTest

/// On This Day with a fixture video that really plays: a video plays inside its card only after Play, and anything
/// that covers the library stops it first, so two players never run at once.
final class MobileOnThisDayPlaybackUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesOnThisDayFixture",
            "-EncryptedMemoriesPlayableVideoFixture", "-EncryptedMemoriesFixtureToday", "2026-11-28",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForExistence(timeout: 60), "the fixture library did not load")
    }

    override func tearDown() { app.terminate() }

    func testOpeningTheViewerStopsTheVideoThatPlaysInItsCard() {
        let card = playCardVideo()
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

    func testPauseStopsTheVideoInItsCard() {
        let card = playCardVideo()

        app.buttons["onThisDay.pause.1"].tap()

        XCTAssertTrue(waitUntil { card.identifier == "onThisDay.card" }, "Pause did not stop the video")
        XCTAssertTrue(app.buttons["onThisDay.play.1"].waitForExistence(timeout: 5), "the card does not offer Play")
    }

    /// The viewer opened from a grid tile covers the library as well: the card video stops before it opens.
    func testOpeningAPhotoOfTheGridStopsTheCardVideo() throws {
        let card = playCardVideo()
        let areaBottom = app.buttons["Show in Library"].firstMatch.frame.maxY
        let window = app.windows.firstMatch.frame
        let photos = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo, '"))
        let tile = try XCTUnwrap(
            photos.allElementsBoundByIndex.first { $0.frame.minY > areaBottom + 24 && window.contains($0.frame) },
            "no grid photo shows below the area")

        tile.tap()
        let close = app.buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10), "the viewer did not open from the grid")
        XCTAssertFalse(
            app.descendants(matching: .any)["onThisDay.card.playing"].exists, "the card video plays under the viewer")
        close.tap()

        XCTAssertTrue(card.waitForExistence(timeout: 10), "the area must stay open after the viewer")
        XCTAssertEqual(card.identifier, "onThisDay.card", "the card video kept playing under the viewer")
    }

    func testSettingsStopTheCardVideo() {
        let card = playCardVideo()

        app.buttons["Proton Account and Settings"].tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10), "Settings did not open")
        XCTAssertFalse(
            app.descendants(matching: .any)["onThisDay.card.playing"].exists, "the card video plays under Settings")
        done.tap()

        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertEqual(card.identifier, "onThisDay.card", "the card video kept playing under Settings")
    }

    // MARK: Helpers

    /// Opens the area, brings the video card of one year ago to the front with the pager and taps Play.
    private func playCardVideo() -> XCUIElement {
        let calendar = app.buttons["library.onThisDay"]
        XCTAssertTrue(calendar.waitForExistence(timeout: 20))
        calendar.tap()
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH '1 year ago, '"))
            .firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "the area did not open")
        let next = app.buttons["onThisDay.next.1"].firstMatch
        for _ in 0..<3 { next.tap() }
        XCTAssertTrue(waitUntil { card.value as? String == "4 of 4" }, "the video card did not come to the front")

        app.buttons["onThisDay.play.1"].firstMatch.tap()
        XCTAssertTrue(waitUntil { card.identifier == "onThisDay.card.playing" }, "Play did not start the video")
        return card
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
