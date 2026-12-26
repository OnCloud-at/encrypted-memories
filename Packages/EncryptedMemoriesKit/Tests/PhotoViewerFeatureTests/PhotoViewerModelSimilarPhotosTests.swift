import Foundation
import MediaByteCache
import MediaCache
import PhotosCore
import XCTest

@testable import PhotoViewerFeature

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

    func testCoveringTheViewerDuringTheThumbnailSkipsThePreview() async {
        let source = HeldThumbnail()
        let model = PhotoViewerModel(
            items: [item(UUID().uuidString)], index: 0,
            feed: ThumbnailFeed(
                cache: ThumbnailCache(
                    namespace: UUID().uuidString, rootDirectory: FileManager.default.temporaryDirectory),
                loader: source), media: source)
        model.pageDwell = .zero
        model.start()
        for await _ in source.started.stream { break }
        model.stop()
        await source.gate.open()
        for await count in Observations({ model.finishedLoadCount }) where count == 1 { break }
        let previews = await source.previews
        XCTAssertEqual(previews, 0)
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

private actor HeldThumbnail: ThumbnailBatchLoader, FullMediaProvider {
    let started = AsyncStream<Void>.makeStream()
    let gate = Gate()
    private(set) var previews = 0

    func loadThumbnails(
        for uids: [PhotoUID], onLoaded: @escaping @Sendable (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult {
        started.continuation.yield()
        await gate.wait()
        return .delivered
    }

    func preview(for uid: PhotoUID) async throws -> Data {
        previews += 1
        throw MetadataTestError.unavailable
    }

    func originalData(for uid: PhotoUID, onProgress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        throw MetadataTestError.unavailable
    }
}
