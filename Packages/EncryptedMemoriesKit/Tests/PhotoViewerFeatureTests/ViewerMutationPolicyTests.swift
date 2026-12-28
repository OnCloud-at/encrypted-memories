import PhotoViewerCore
import PhotosCore
import XCTest

final class ViewerMutationPolicyTests: XCTestCase {
    func testLibraryItemsMoveToTrash() {
        XCTAssertEqual(ViewerMutationPolicy.action(for: .library), .moveToTrash)
        let uid = PhotoUID(volumeID: "v", nodeID: "page")
        let page = PhotoItem(uid: uid, captureTime: .distantPast, mediaType: "image/jpeg", tags: [.bursts])
        let previousBurst = BurstSelectionModel(loadFailed: true)
        let policy = ViewerMutationPolicy(page: page, burst: previousBurst, belongsToPage: false)
        XCTAssertFalse(policy.canRequestMoveToTrash, "The new page must read its own series")
        XCTAssertNil(policy.moveToTrashItem)
        XCTAssertEqual(policy.trashItem, page, "Restore uses the page independently of the burst read")

        let visible = PhotoItem(
            uid: PhotoUID(volumeID: "volume", nodeID: "visible"), captureTime: .distantPast, mediaType: "image/jpeg")
        let target = ViewerMutationPolicy(page: visible, burst: BurstSelectionModel()).moveToTrashItem?.uid
        XCTAssertTrue(PhotoDeletionPolicy.allows([visible.uid], shown: { target == $0 }))
        let previous = PhotoUID(volumeID: "volume", nodeID: "previous")
        XCTAssertFalse(PhotoDeletionPolicy.allows([previous], shown: { target == $0 }))
    }

    func testTrashItemsRestore() {
        XCTAssertEqual(ViewerMutationPolicy.action(for: .trash), .restore)
    }

    func testPhotoFilterMapsToOneSharedViewerContext() {
        XCTAssertEqual(ViewerCollectionContext(filter: .all), .library)
        XCTAssertEqual(ViewerCollectionContext(filter: .tag(.favorites)), .library)
        XCTAssertEqual(ViewerCollectionContext(filter: .album(id: "a", title: "Album")), .library)
        XCTAssertEqual(ViewerCollectionContext(filter: .map), .library)
        XCTAssertFalse(ViewerCollectionContext.library.allowsSimilarPhotos(inGroup: true, showingOriginal: false))
        XCTAssertFalse(ViewerCollectionContext.trash.allowsSimilarPhotos(inGroup: false, showingOriginal: false))
        XCTAssertFalse(ViewerCollectionContext.sharedAlbum.allowsSimilarPhotos(inGroup: false, showingOriginal: false))
        XCTAssertEqual(ViewerCollectionContext(filter: .trash), .trash)
        XCTAssertEqual(
            ViewerCollectionContext(filter: .sharedAlbum(volumeID: "v", nodeID: "n", title: "Shared")), .sharedAlbum)
    }

    func testSharedAlbumItemsSaveToTheLibraryAndNeverFavorite() {
        XCTAssertEqual(ViewerMutationPolicy.action(for: .sharedAlbum), .saveToLibrary)
        XCTAssertFalse(ViewerCollectionContext.sharedAlbum.allowsFavorites)
        XCTAssertTrue(ViewerCollectionContext.library.allowsFavorites)
        XCTAssertTrue(ViewerCollectionContext.trash.allowsFavorites)
    }
}
