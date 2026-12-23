import Foundation
import MediaByteCache
import MediaCache
import PhotoViewerFeature
import PhotosCore
import XCTest

@MainActor
final class PhotoViewerModelSimilarPhotosTests: XCTestCase {
    private func item(_ id: String) -> PhotoItem { item(id, series: []) }

    private func item(_ id: String, series: [String]) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "own", nodeID: id), captureTime: Date(timeIntervalSince1970: 1),
            mediaType: "image/jpeg", burstMemberIDs: series)
    }

    private func makeModel(_ items: [PhotoItem], index: Int) -> PhotoViewerModel {
        PhotoViewerModel(
            items: items, index: index,
            feed: ThumbnailFeed(
                cache: ThumbnailCache(
                    namespace: "similar-\(UUID().uuidString)", rootDirectory: FileManager.default.temporaryDirectory),
                loader: MetadataEmptyThumbnailLoader()),
            media: MetadataFailingMediaProvider())
    }

    /// A similar photo opens among all matches. Back shows the photo that the person left in its own collection, also
    /// after the backup replaced it in the meantime.
    func testBackReturnsToTheCollectionThatThePersonLeft() {
        let model = makeModel(["a", "b", "c"].map(item), index: 1)
        defer { model.stop() }

        model.openSimilarPhoto(item("y"), in: ["x", "y"].map(item))
        XCTAssertEqual(model.items.map(\.uid.nodeID), ["x", "y"])
        XCTAssertEqual(model.baseCurrent, item("y"))

        model.followReplacements(
            [item("b").uid: item("edited").uid], in: TimelineSnapshot(orderedItems: ["a", "edited", "c"].map(item)))
        XCTAssertTrue(model.goBack())
        XCTAssertEqual(model.items.map(\.uid.nodeID), ["a", "edited", "c"])
        XCTAssertEqual(model.baseCurrent, item("edited"))
        XCTAssertFalse(model.goBack(), "the first photo has nothing before it")
    }

    /// Move to Trash acts on the shown frame, so Back must show the frame that the person left.
    func testBackShowsTheFrameOfTheSeriesThatThePersonLeft() {
        let frame = item("frame", series: ["main", "frame"])
        let model = makeModel([item("main", series: ["main", "frame"]), frame], index: 0)
        defer { model.stop() }
        model.start()
        model.selectBurstIndex(1)

        model.openSimilarPhoto(item("x"), in: [item("x")])
        XCTAssertEqual(model.current, item("x"))
        XCTAssertTrue(model.goBack())
        XCTAssertEqual(model.current, frame)
        XCTAssertEqual(model.index, 0)
    }
}
