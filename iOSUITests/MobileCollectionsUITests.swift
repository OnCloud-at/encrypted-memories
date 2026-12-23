import XCTest

/// The way from Collections to an album that the section does not show.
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

        app.navigationBars["Cats & Dogs"].buttons.firstMatch.tap()
        app.openCollectionsRow(app.buttons["smartcollections.documents"], in: "Collections")
        XCTAssertTrue(app.staticTexts["library.empty.title"].waitForHostedExistence())
    }
}
