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
        // Collections creates covers lazily, below the first ones on a short display.
        for _ in 0..<4 where !createdAlbum.exists { app.swipeUp() }
        XCTAssertTrue(createdAlbum.waitForHostedExistence(), "Create did not add the album")
    }

    func testTheViewerShowsThePhotoBehindAVerticalBar() throws {
        let column = try requireVerticalTabColumn()
        try app.visiblePhoto(beside: column).tap()
        XCTAssertTrue(app.barButton(titled: "Close").waitForHostedExistence())
        let still = app.scrollViews.scrollViews.images.firstMatch
        XCTAssertTrue(still.waitForHostedExistence(), "The viewer shows no photo")
        keepGeometryEvidence(named: "Viewer photo behind the vertical bar")
        let window = app.windows.firstMatch.frame
        let edge = column.midX > window.midX ? window.maxX - 2 : window.minX + 2
        XCTAssertTrue(
            still.frame.contains(CGPoint(x: edge, y: still.frame.midY)),
            "The photo stops before the vertical edge of the viewer")
    }

    private var photos: XCUIElementQuery { app.photos }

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
