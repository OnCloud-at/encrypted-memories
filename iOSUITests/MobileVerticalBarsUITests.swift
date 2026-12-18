import XCTest

/// Exercises the system's actual bar layout, without identifying a device or changing its pose.
final class MobileVerticalBarsUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = UITestApplication.make()
        app.launchArguments += [
            "-EncryptedMemoriesUITestFixture",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
    }

    override func tearDown() { app.terminate() }

    private func requireVerticalTabColumn() throws -> CGRect {
        waitForPhotos()
        guard let column = try app.verticalTabColumn() else {
            throw XCTSkip("This geometry check requires the system to present the tabs vertically")
        }
        return column
    }

    func testAlbumCreationKeepsCancelAndCreateReachable() {
        waitForPhotos()
        app.tab(titled: "Collections").tap()
        let newAlbum = app.barButton(titled: "Create Album")
        XCTAssertTrue(newAlbum.waitForHostedExistence())
        newAlbum.tap()
        let createEntry = app.collectionViews.buttons["Create Album"].firstMatch
        XCTAssertTrue(createEntry.waitForHostedExistence())
        XCTAssertTrue(createEntry.isEnabled)
        createEntry.tap()
        let name = app.textFields["Album name"]
        XCTAssertTrue(name.waitForHostedExistence())
        let cancel = app.barButton(titled: "Cancel")
        let create = app.barButton(titled: "Create")
        XCTAssertTrue(cancel.isHittable)
        XCTAssertTrue(create.exists)
        XCTAssertFalse(create.isEnabled)
        cancel.tap()
        XCTAssertEqual(name.waitUntilGone(timeout: 10), .completed)
        newAlbum.tap()
        XCTAssertTrue(createEntry.waitForHostedExistence())
        createEntry.tap()
        XCTAssertTrue(name.waitForHostedExistence())
        name.tap()
        XCTAssertTrue(name.typeHostedText("Toolbar Album"), "The name field must hold the album name before Create")
        XCTAssertTrue(create.isEnabled)
        XCTAssertTrue(create.isHittable)
        create.tap()
        XCTAssertEqual(name.waitUntilGone(timeout: 10), .completed)
        let createdAlbum = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Toolbar Album'")).firstMatch
        // Collections creates album rows lazily, below the smart categories on a short display.
        for _ in 0..<4 where !createdAlbum.exists { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(createdAlbum.waitForHostedExistence(), "Create did not add the album")
    }

    /// The viewer keeps the area behind a vertical bar black instead of extending the photo into it (#924).
    func testTheViewerKeepsTheAreaBehindAVerticalBarBlack() throws {
        let column = try requireVerticalTabColumn()
        try app.visiblePhoto(beside: column).tap()
        XCTAssertTrue(app.barButton(titled: "Close").waitForHostedExistence())
        let window = app.windows.firstMatch.frame
        let barIsTrailing = column.midX > window.midX
        let edge = CGPoint(x: barIsTrailing ? window.maxX - 2 : window.minX + 2, y: window.midY)
        let photo = CGPoint(
            x: barIsTrailing ? (window.minX + column.minX) / 2 : (column.maxX + window.maxX) / 2, y: window.midY)
        // Check the edge only after the photo shows, so that a black frame before the photo cannot pass.
        var readError: Error?
        let photoShows = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                do {
                    let pixel = try self.app.screenshotPixel(at: photo, in: window)
                    return pixel.prefix(3).max() ?? 0 > 20
                } catch {
                    readError = error
                    return false
                }
            }, object: nil)
        let result = XCTWaiter.wait(for: [photoShows], timeout: 10)
        keepGeometryEvidence(named: "Viewer area behind the vertical bar")
        if let readError { throw readError }
        XCTAssertEqual(result, .completed, "SETUP: the viewer shows no photo")
        let pixel = try app.screenshotPixel(at: edge, in: window)
        XCTAssertLessThanOrEqual(pixel.prefix(3).max() ?? 255, 20, "The vertical bar shows the photo instead of black")
    }

    private var photos: XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Photo, '"))
    }

    private func waitForPhotos() {
        XCTAssertTrue(photos.firstMatch.waitForHostedExistence(), "The library shows no photo")
    }

    private func keepGeometryEvidence(named name: String) {
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = name + ": hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
