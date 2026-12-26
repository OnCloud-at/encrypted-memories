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

    private func makeModel(_ items: [PhotoItem]) -> PhotoViewerModel {
        PhotoViewerModel(
            items: items, index: 0,
            feed: ThumbnailFeed(
                cache: ThumbnailCache(
                    namespace: "similar-\(UUID().uuidString)", rootDirectory: FileManager.default.temporaryDirectory),
                loader: MetadataEmptyThumbnailLoader()),
            media: MetadataFailingMediaProvider())
    }

    func testCoveringTheViewerKeepsItsFrameAndDefersLoadingAReplacement() {
        let frame = item("frame", series: ["main", "frame"])
        let model = makeModel([item("main", series: ["main", "frame"]), frame])
        defer { model.stop() }
        model.start()
        model.selectBurstIndex(1)
        model.stop()
        model.start()
        XCTAssertEqual(model.current, frame, "uncovering the viewer keeps the chosen frame")
        XCTAssertEqual(model.searchedPhoto(in: TimelineSnapshot(orderedItems: [frame])), frame.uid)
        XCTAssertEqual(model.searchedPhoto(in: TimelineSnapshot()), item("main").uid, "an unknown frame has no vector")

        model.stop()
        let started = model.startedLoadCount
        let edit = item("edit")
        model.followReplacements([model.baseCurrent.uid: edit.uid], in: TimelineSnapshot(orderedItems: [edit]))
        XCTAssertEqual(model.startedLoadCount, started, "no load for a covered page")
        model.start()
        XCTAssertEqual(model.current, edit)
        XCTAssertEqual(model.startedLoadCount, started + 1)
    }
}
