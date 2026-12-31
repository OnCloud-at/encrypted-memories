import XCTest

/// The ways from Collections to an album, a shared album and a smart collection.
final class MobileCollectionsUITests: XCTestCase {
    func testSeeAllShowsEveryAlbumAndACoverOpensItsAlbum() {
        continueAfterFailure = false
        let app = UITestApplication.launchEnglishFixture(["-EncryptedMemoriesManyAlbumsFixture"])
        defer { app.terminate() }
        let collections = app.tab(titled: "Collections")
        XCTAssertTrue(collections.waitForHostedExistence())
        collections.tap()
        // The fixture album and eight trips: more covers than Collections shows at any width.
        let lastAlbum = app.buttons["collections.album.fixture-covered-album-8"]
        let seeAll = app.buttons["collections.seeAllAlbums"]
        XCTAssertTrue(seeAll.waitForHostedExistence())
        XCTAssertFalse(lastAlbum.exists)

        app.tapOnScreen(seeAll)
        XCTAssertTrue(app.navigationBars["Albums"].waitForHostedExistence())
        app.openCollectionsRow(lastAlbum, in: "Albums")
        XCTAssertTrue(app.navigationBars["Trip 8"].waitForHostedExistence(), "a cover opens only its own album")
    }

    func testEverySharedAlbumIsReachableAndALongPressLeavesOne() throws {
        continueAfterFailure = false
        let app = UITestApplication.launchEnglishFixture(["-EncryptedMemoriesManyAlbumsFixture"])
        defer { app.terminate() }
        let collections = app.tab(titled: "Collections")
        XCTAssertTrue(collections.waitForHostedExistence())
        collections.tap()
        app.openCollectionsRow(app.buttons["collections.seeAllSharedAlbums"], in: "Collections")
        XCTAssertTrue(app.navigationBars["Shared with Me"].waitForHostedExistence())

        let album = app.buttons["collections.sharedAlbum.2"]
        XCTAssertTrue(album.waitForHostedExistence())
        app.pressOnScreen(album, forDuration: 1)
        let leave = app.buttons["Leave Album"].firstMatch
        XCTAssertTrue(leave.waitForHostedExistence())
        leave.tap()
        XCTAssertTrue(app.staticTexts["Leave shared album?"].waitForHostedExistence())
        try app.tapDialogButton("Leave Album")
        XCTAssertTrue(album.waitForHostedDisappearance())

        app.openCollectionsRow(app.buttons["collections.sharedAlbum.19"], in: "Shared with Me")
        XCTAssertTrue(app.navigationBars["Family 19"].waitForHostedExistence())
    }

    func testAnEmptyMediaTypeShowsItsNameAndLeavesTheLibraryReachable() {
        continueAfterFailure = false
        let app = UITestApplication.launchEnglishFixture([])
        defer { app.terminate() }
        let collections = app.tab(titled: "Collections")
        XCTAssertTrue(collections.waitForHostedExistence())
        collections.tap()
        app.openCollectionsRow(app.buttons["RAW"].firstMatch, in: "Collections")

        let title = app.staticTexts["library.empty.title"]
        XCTAssertTrue(title.waitForHostedExistence())
        XCTAssertEqual(title.label, "RAW")
        XCTAssertTrue(app.staticTexts["No matching photos yet."].exists)

        app.tab(titled: "Library").tap()
        XCTAssertTrue(app.firstPhoto.waitForHostedExistence())
    }

    func testASmartCollectionShowsItsPhotosAndSaysWhenThereAreNone() {
        continueAfterFailure = false
        let app = UITestApplication.launchEnglishFixture(["-EncryptedMemoriesSmartCollectionsFixture"])
        defer { app.terminate() }
        let collections = app.tab(titled: "Collections")
        XCTAssertTrue(collections.waitForHostedExistence())
        collections.tap()
        app.openCollectionsRow(app.buttons["smartcollections.pets"], in: "Collections")
        XCTAssertTrue(app.navigationBars["Cats & Dogs"].waitForHostedExistence())
        XCTAssertTrue(app.firstPhoto.waitForHostedExistence())
        XCTAssertEqual(app.photos.count, 3, "only the photos of the collection")

        let photo = app.photos.matching(NSPredicate(format: "label == %@", app.firstPhoto.label)).firstMatch
        photo.pressForGridPhotoMenu()
        let delete = app.buttons["Delete"].firstMatch
        XCTAssertTrue(delete.waitForHostedExistence(), "the collection photo offers Delete in its menu")
        delete.tap()
        let confirm = app.alerts.buttons["trash.confirmDelete"].firstMatch
        XCTAssertTrue(confirm.waitForHostedExistence(timeout: XCUIApplication.dialogWaitTimeout))
        confirm.tap()
        XCTAssertTrue(photo.waitForHostedDisappearance(), "the confirmed photo leaves the collection")
        XCTAssertEqual(app.photos.count, 2)

        app.backButton(to: "Collections").tap()
        app.openCollectionsRow(app.buttons["smartcollections.documents"], in: "Collections")
        XCTAssertTrue(app.staticTexts["library.empty.title"].waitForHostedExistence())
    }
}
