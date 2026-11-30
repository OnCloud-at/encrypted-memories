import XCTest

/// On This Day with a fixture video that really plays: a video plays inside its card only after Play, and anything
/// that covers the library stops it first, so two players never run at once.
final class MobileOnThisDayPlaybackUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = launchPlaybackFixture()
    }

    override func tearDown() { app.terminate() }

    func testOpeningTheViewerStopsTheVideoThatPlaysInItsCard() {
        let card = playCardVideo(in: app)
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

    /// The playing card keeps the size and place of the still card: the video fills it like the photo, no band.
    func testThePlayingCardHasTheFrameOfTheStillCard() {
        openOnThisDayArea(in: app)
        let card = app.onThisDayCard(yearsAgo: 1)
        let next = app.buttons["onThisDay.next.1"].firstMatch
        for _ in 0..<3 { next.tap() }
        XCTAssertTrue(
            waitUntil(timeout: 15) { card.value as? String == "4 of 4" }, "the video card did not come to the front")
        // The card comes to the front with a short animation; its frame counts once it rests.
        let still = restingFrame(of: card)

        app.buttons["onThisDay.play.1"].firstMatch.tap()
        XCTAssertTrue(
            waitUntil(timeout: 15) { card.identifier == "onThisDay.card.playing" }, "Play did not start the video")

        XCTAssertEqual(restingFrame(of: card), still, "the playing card moved or changed its size")
    }

    func testPauseStopsTheVideoInItsCard() {
        let card = playCardVideo(in: app)

        app.buttons["onThisDay.pause.1"].tap()

        XCTAssertTrue(waitUntil(timeout: 15) { card.identifier == "onThisDay.card" }, "Pause did not stop the video")
        XCTAssertTrue(app.buttons["onThisDay.play.1"].waitForExistence(timeout: 5), "the card does not offer Play")
    }

    /// The viewer opened from a grid tile covers the library as well: the card video stops before it opens.
    func testOpeningAPhotoOfTheGridStopsTheCardVideo() throws {
        let card = playCardVideo(in: app)
        let areaBottom = app.buttons["onThisDay.reveal.1"].firstMatch.frame.maxY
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
        let card = playCardVideo(in: app)

        app.buttons["Proton Account and Settings"].tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10), "Settings did not open")
        // Every presentation over the library covers it; the screen reads them again every 100 ms.
        XCTAssertTrue(
            waitUntil(timeout: 2) { !self.app.descendants(matching: .any)["onThisDay.card.playing"].exists },
            "the card video plays under Settings")
        done.tap()

        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertEqual(card.identifier, "onThisDay.card", "the card video kept playing under Settings")
    }

    /// Another tab hides the library: the card video stops, and the card offers Play when the library returns.
    func testAnotherTabStopsTheCardVideo() {
        let card = playCardVideo(in: app)

        app.tab(titled: "Collections").tap()
        app.tab(titled: "Library").tap()

        XCTAssertTrue(card.waitForExistence(timeout: 10), "the area must stay open after the tab switch")
        XCTAssertTrue(
            waitUntil(timeout: 5) { card.identifier == "onThisDay.card" }, "the card video played in a hidden tab")
    }

    /// The app leaves the foreground: the card video stops, and the card offers Play when the app returns.
    func testLeavingTheAppStopsTheCardVideo() {
        let card = playCardVideo(in: app)

        // Another app comes to the front. The Home button does not leave the app on every simulator, iPhone Duo among
        // them, so the test opens Settings and waits until the app runs in the background.
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "the app did not go to the background")
        app.activate()

        XCTAssertTrue(card.waitForExistence(timeout: 10), "the area must stay open after the return")
        XCTAssertTrue(
            waitUntil(timeout: 5) { card.identifier == "onThisDay.card" }, "the card video played in the background")
    }

    /// The context menu of the playing card covers the library, too: the card's video stops while the menu shows.
    func testTheContextMenuOfThePlayingCardStopsItsVideo() {
        let card = playCardVideo(in: app)

        card.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Show in Library"].waitForExistence(timeout: 10), "the card's menu did not open")
        XCTAssertTrue(
            waitUntil(timeout: 5) { card.identifier == "onThisDay.card" }, "the card video plays under its own menu")

        // Away from the menu: the menu closes, the card stays still, and Play starts it again: the closed menu no
        // longer covers the library.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        XCTAssertTrue(app.buttons["Show in Library"].waitUntilGone(timeout: 10) == .completed, "the menu stayed")
        // Play is off while the closing menu still covers the library, and comes back once it no longer does.
        let play = app.buttons["onThisDay.play.1"].firstMatch
        XCTAssertTrue(waitUntil { play.isEnabled }, "Play stayed off after the menu closed")
        play.tap()
        XCTAssertTrue(
            waitUntil(timeout: 15) { card.identifier == "onThisDay.card.playing" },
            "Play did not start the video after the menu closed")
    }

    /// Play right after a new card came to the front starts its video, and the video keeps playing: the card on its
    /// way out does not report for the new one.
    func testPlayRightAfterACardChangeKeepsPlaying() {
        openOnThisDayArea(in: app)
        let card = app.onThisDayCard(yearsAgo: 1)
        let next = app.buttons["onThisDay.next.1"].firstMatch
        for _ in 0..<2 { next.tap() }
        XCTAssertTrue(waitUntil(timeout: 15) { card.value as? String == "3 of 4" }, "the pager did not move")

        next.tap()
        app.buttons["onThisDay.play.1"].firstMatch.tap()
        XCTAssertTrue(
            waitUntil(timeout: 15) { card.identifier == "onThisDay.card.playing" }, "Play did not start the video")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertEqual(card.identifier, "onThisDay.card.playing", "the new card's video stopped right after it started")
    }

    /// The context menu of a grid photo covers the library as well.
    func testTheContextMenuOfAGridPhotoStopsTheCardVideo() throws {
        let card = playCardVideo(in: app)
        let areaBottom = app.buttons["onThisDay.reveal.1"].firstMatch.frame.maxY
        let window = app.windows.firstMatch.frame
        let photos = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo, '"))
        let tile = try XCTUnwrap(
            photos.allElementsBoundByIndex.first { $0.frame.minY > areaBottom + 24 && window.contains($0.frame) },
            "no grid photo shows below the area")

        tile.press(forDuration: 1.2)

        XCTAssertTrue(
            app.buttons["Add to Album"].firstMatch.waitForExistence(timeout: 10), "the context menu did not open")
        XCTAssertTrue(
            waitUntil(timeout: 2) { card.identifier == "onThisDay.card" }, "the card video plays under the context menu"
        )
    }
}

/// The fixture video lasts 8 seconds here: long enough to be seen playing on a loaded machine, short enough to end.
final class MobileOnThisDayVideoEndUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = launchPlaybackFixture(extraArguments: ["-EncryptedMemoriesShortPlayableVideoFixture"])
    }

    override func tearDown() { app.terminate() }

    /// A video that plays to its end returns its card to the photo with Play, instead of a still last frame with
    /// Pause.
    func testAVideoThatEndsReturnsItsCardToPlay() {
        let card = playCardVideo(in: app)

        XCTAssertTrue(
            waitUntil(timeout: 45) { card.identifier == "onThisDay.card" },
            "the card kept playing after the video ended")
        XCTAssertTrue(app.buttons["onThisDay.play.1"].waitForExistence(timeout: 5), "the card does not offer Play")
        XCTAssertFalse(app.buttons["onThisDay.pause.1"].exists, "the card still offers Pause")
    }
}

extension XCTestCase {
    /// Launches the offline fixture with On This Day memories and a video that really plays.
    fileprivate func launchPlaybackFixture(extraArguments: [String] = []) -> XCUIApplication {
        let app = UITestApplication.make()
        app.launchArguments +=
            [
                "-EncryptedMemoriesUITestFixture", "-EncryptedMemoriesOnThisDayFixture",
                "-EncryptedMemoriesPlayableVideoFixture", "-EncryptedMemoriesFixtureToday", "2026-11-28",
                "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            ] + extraArguments
        app.launch()
        XCTAssertTrue(app.firstPhoto.waitForExistence(timeout: 60), "the fixture library did not load")
        return app
    }

    /// Opens the area, brings the video card of one year ago to the front with the pager and taps Play.
    fileprivate func playCardVideo(in app: XCUIApplication) -> XCUIElement {
        openOnThisDayArea(in: app)
        let card = app.onThisDayCard(yearsAgo: 1)
        let next = app.buttons["onThisDay.next.1"].firstMatch
        for _ in 0..<3 { next.tap() }
        XCTAssertTrue(
            waitUntil(timeout: 15) { card.value as? String == "4 of 4" }, "the video card did not come to the front")

        app.buttons["onThisDay.play.1"].firstMatch.tap()
        XCTAssertTrue(
            waitUntil(timeout: 15) { card.identifier == "onThisDay.card.playing" }, "Play did not start the video")
        return card
    }

    /// The element's frame once two reads 0.3 seconds apart agree.
    fileprivate func restingFrame(of element: XCUIElement) -> CGRect {
        var last = element.frame
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            let now = element.frame
            if now == last { return now }
            last = now
        }
        return last
    }
}
