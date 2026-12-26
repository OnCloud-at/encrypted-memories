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

    private var live: ViewerLibraryChange = ([:], TimelineSnapshot(), true, [0])

    private func makeModel(
        _ items: [PhotoItem], index: Int, collection: ViewerCollection? = nil
    ) -> PhotoViewerModel {
        live.replacements = [:]
        live.timeline = TimelineSnapshot(trustingOrderOf: items + ["x", "y", "z"].map(item))
        return PhotoViewerModel(
            items: items, index: index,
            feed: ThumbnailFeed(
                cache: ThumbnailCache(
                    namespace: "similar-\(UUID().uuidString)", rootDirectory: FileManager.default.temporaryDirectory),
                loader: MetadataEmptyThumbnailLoader()),
            media: MetadataFailingMediaProvider(), library: { self.live }, follows: collection == nil,
            collection: collection)
    }

    /// A similar photo opens among all matches. Back shows the photo that the person left in its own collection, also
    /// after the backup replaced it in the meantime.
    func testBackReturnsToTheCollectionThatThePersonLeft() async {
        let model = makeModel(["a", "b", "c"].map(item), index: 1)
        defer { model.stop() }

        model.openSimilarPhoto(item("y"), in: ["x", "y"].map(item))
        XCTAssertEqual(model.items.map(\.uid.nodeID), ["x", "y"])
        XCTAssertEqual(model.baseCurrent, item("y"))

        live.timeline = TimelineSnapshot(trustingOrderOf: ["a", "edited", "x", "y"].map(item))
        live.replacements = [item("b").uid: item("edited").uid]
        let back = await model.goBack()
        XCTAssertTrue(back)
        XCTAssertEqual(model.items.map(\.uid.nodeID), ["a", "edited", "x", "y"])
        XCTAssertEqual(model.baseCurrent, item("edited"))
        let again = await model.goBack()
        XCTAssertFalse(again, "the first photo has nothing before it")

        let filtered = makeModel(["a", "d"].map(item), index: 0) { (["a", "d"].map(self.item), 1) }
        defer { filtered.stop() }
        filtered.openSimilarPhoto(item("y"), in: [item("y")])
        live.timeline = TimelineSnapshot(orderedItems: ["a", "p", "y"].map(item))
        live.replacements = [item("d").uid: item("p").uid]
        _ = await filtered.followLibrary()
        let returned = await filtered.goBack()
        XCTAssertTrue(returned)
        XCTAssertEqual(filtered.items, [item("a")], "a replacement outside the filter cannot enter it")
    }

    /// A photo that left the library, for example on another device, never shows again. An unknown library removes none.
    func testASimilarPhotoOrAnOriginThatLeftTheLibraryIsNeverShownAgain() async {
        let model = makeModel(["a", "b"].map(item), index: 0)
        defer { model.stop() }
        model.openSimilarPhoto(item("y"), in: ["x", "y", "z"].map(item))
        func follow(_ library: [String]?) async -> Bool {
            live.authoritative = library != nil
            live.timeline = TimelineSnapshot(orderedItems: (library ?? []).map(item))
            return await model.followLibrary()
        }

        var hasPhoto = await follow(nil)
        XCTAssertTrue(hasPhoto)
        XCTAssertEqual(model.items.map(\.uid.nodeID), ["x", "y", "z"])
        hasPhoto = await follow(["a", "b", "x", "z"])
        XCTAssertTrue(hasPhoto)
        XCTAssertEqual(model.items.map(\.uid.nodeID), ["x", "z"])
        XCTAssertEqual(model.current, item("z"), "the next photo opens")

        model.openSimilarPhoto(item("b"), in: [item("b")])
        hasPhoto = await follow(["a", "z"])
        XCTAssertTrue(hasPhoto)
        XCTAssertEqual(model.current, item("z"), "without a similar photo the viewer goes back")
        live.timeline = TimelineSnapshot(trustingOrderOf: ["a", "z", "x", "y"].map(item))
        model.openSimilarPhoto(item("x"), in: ["x", "y", "a"].map(item))
        live.timeline = TimelineSnapshot(trustingOrderOf: ["a", "x"].map(item))
        model.next()
        XCTAssertEqual(model.current, item("a"), "the swipe cannot land on a removed photo before notification")
        let skipped = await model.goBack()
        XCTAssertTrue(skipped)
        XCTAssertFalse(model.canGoBack, "the previous row lost its origin, so Back skipped it")

        model.openSimilarPhoto(item("x"), in: [item("x")])
        live.authoritative = false
        live.timeline = TimelineSnapshot()
        let waiting = await model.goBack()
        XCTAssertTrue(waiting && model.canGoBack, "unknown inventory is no proof of removal")
        live.authoritative = true
        live.timeline = TimelineSnapshot(orderedItems: [item("x")])
        let back = await model.goBack()
        XCTAssertFalse(back, "Back before the library notification cannot restore a removed origin")
    }

    /// Move to Trash acts on the shown frame, so Back must show the frame that the person left.
    func testBackShowsTheFrameOfTheSeriesThatThePersonLeft() async {
        let frame = item("frame", series: ["main", "frame"])
        let model = makeModel([item("main", series: ["main", "frame"]), frame], index: 0)
        defer { model.stop() }
        model.start()
        model.selectBurstIndex(1)
        XCTAssertEqual(model.searchedPhoto(in: TimelineSnapshot(orderedItems: [frame])), frame.uid)
        XCTAssertEqual(model.searchedPhoto(in: TimelineSnapshot()), item("main").uid, "an unknown frame has no vector")

        model.openSimilarPhoto(item("x"), in: [item("x")])
        XCTAssertEqual(model.current, item("x"))
        let back = await model.goBack()
        XCTAssertTrue(back)
        XCTAssertEqual(model.current, frame)
        XCTAssertEqual(model.index, 0)
        let main = model.baseCurrent
        model.openSimilarPhoto(item("x"), in: [item("x")])
        live.timeline = TimelineSnapshot(orderedItems: [main, item("x")])
        let returned = await model.goBack()
        XCTAssertFalse(returned, "the chosen frame left the library")
    }
}
