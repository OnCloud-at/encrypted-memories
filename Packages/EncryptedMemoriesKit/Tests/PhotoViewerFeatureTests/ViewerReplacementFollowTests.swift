import PhotosCore
import XCTest

@testable import PhotoViewerCore

final class ViewerReplacementFollowTests: XCTestCase {
    func testOpenPhotoFollowsItsEditAtTheSamePage() throws {
        let items = [item("a"), item("u0"), item("b")]
        let followed = try XCTUnwrap(
            follow(items, current: 1, replacements: ["u0": "t"], timeline: ["a", "t", "b"]))

        XCTAssertEqual(followed.items.map(\.uid.nodeID), ["a", "t", "b"])
        XCTAssertEqual(followed.pages.index(of: uid("t")), 1)
        XCTAssertNil(followed.pages.index(of: uid("u0")))
        XCTAssertEqual(followed.current, 1)
        XCTAssertEqual(followed.arrived, [uid("t")])
    }

    func testFollowsTheWholeChainToTheUploadedEdit() throws {
        let items = [item("a"), item("u0"), item("b")]
        let followed = try XCTUnwrap(
            follow(items, current: 1, replacements: ["u0": "t", "t": "u1"], timeline: ["a", "u1", "b"]))

        XCTAssertEqual(followed.items.map(\.uid.nodeID), ["a", "u1", "b"])
    }

    func testDeletedPhotoWithoutReplacementStays() {
        let items = [item("a"), item("u0"), item("b")]

        XCTAssertNil(follow(items, current: 1, replacements: ["x": "t"], timeline: ["a", "t", "b"]))
    }

    func testPhotoThatStillShowsIsNotSwapped() {
        let items = [item("a"), item("u0"), item("b")]

        XCTAssertNil(follow(items, current: 1, replacements: ["u0": "t"], timeline: ["a", "u0", "t", "b"]))
    }

    func testOpenPhotoMovesToItsReplacementThatAlreadyHasAPage() throws {
        let items = [item("a"), item("u0"), item("t")]
        let followed = try XCTUnwrap(follow(items, current: 1, replacements: ["u0": "t"], timeline: ["a", "t"]))

        XCTAssertEqual(followed.items.map(\.uid.nodeID), ["a", "t"])
        XCTAssertEqual(followed.current, 1)
        XCTAssertEqual(followed.pages.index(of: uid("t")), 1)
        XCTAssertNil(followed.pages.index(of: uid("u0")))
        XCTAssertEqual(followed.arrived, [])
    }

    func testOpenPageKeepsItsPhotoWhenAnEarlierPageLeaves() throws {
        let items = [item("u0"), item("a"), item("t")]
        let followed = try XCTUnwrap(follow(items, current: 1, replacements: ["u0": "t"], timeline: ["a", "t"]))

        XCTAssertEqual(followed.items.map(\.uid.nodeID), ["a", "t"])
        XCTAssertEqual(followed.current, 0, "the open page still shows a")
        XCTAssertEqual(followed.pages.index(of: uid("a")), 0)
    }

    func testOpenPageWinsASharedReplacement() throws {
        let items = [item("u0"), item("a"), item("v0")]
        let followed = try XCTUnwrap(
            follow(items, current: 2, replacements: ["u0": "t", "v0": "t"], timeline: ["a", "t"]))

        XCTAssertEqual(followed.items.map(\.uid.nodeID), ["a", "t"])
        XCTAssertEqual(followed.current, 1)
        XCTAssertEqual(followed.arrived, [uid("t")])
    }

    func testAReturningTileArrivesSoTheViewerDropsItsOldImage() throws {
        // A second edit reuses the tile UID: u0 -> t -> u1 -> t.
        let items = [item("a"), item("u1")]
        let followed = try XCTUnwrap(
            follow(items, current: 1, replacements: ["u1": "t", "t": "u1"], timeline: ["a", "t"]))

        XCTAssertEqual(followed.items.map(\.uid.nodeID), ["a", "t"])
        XCTAssertEqual(followed.current, 1)
        XCTAssertEqual(followed.arrived, [uid("t")])
    }

    /// The tile shows a second edit after the person left. Back must name it, also when another photo changed last.
    @MainActor
    func testBackNamesEveryPhotoThatArrivedSinceThePersonLeft() async throws {
        let left = [item("u1"), item("x")]
        let similar = [item("s")]
        var trail = ViewerReturnTrail()
        _ = trail.open(
            similar[0], in: similar, leaving: left, pages: ViewerPageIndex(orderedUIDs: left.map(\.uid)), current: 1)
        for (earlier, replacing, shown) in [("u1", "t", ["t", "x"]), ("x", "y", ["t", "y"])] {
            let change: ViewerLibraryChange = (
                [uid(earlier): uid(replacing)], TimelineSnapshot(trustingOrderOf: shown.map { item($0) }), nil
            )
            let pages = ViewerPageIndex(orderedUIDs: similar.map(\.uid))
            let followed = await ViewerReturnTrail.follow(change, viewer: { (similar, pages, 0, trail, 0) })
            trail = try XCTUnwrap(followed).trail
        }
        XCTAssertEqual(trail.goBack()?.pages.arrived, [uid("t"), uid("y")])
    }

    private func follow(
        _ items: [PhotoItem], current: Int, replacements: [String: String], timeline: [String]
    ) -> ViewerReplacementFollow.Followed? {
        ViewerReplacementFollow.follow(
            items,
            pages: ViewerPageIndex(orderedUIDs: items.map(\.uid)),
            current: current,
            replacements: Dictionary(uniqueKeysWithValues: replacements.map { (uid($0.key), uid($0.value)) }),
            timeline: TimelineSnapshot(trustingOrderOf: timeline.map { item($0) }))
    }

    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

    private func item(_ id: String) -> PhotoItem {
        PhotoItem(uid: uid(id), captureTime: Date(timeIntervalSince1970: 0), mediaType: "image/jpeg")
    }
}
