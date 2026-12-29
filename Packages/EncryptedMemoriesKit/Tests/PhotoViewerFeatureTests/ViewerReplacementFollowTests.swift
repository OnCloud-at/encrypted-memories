import PhotosCore
import XCTest

@testable import PhotoViewerCore

final class ViewerReplacementFollowTests: XCTestCase {
    func testOpenPhotoFollowsItsEditAtTheSamePage() throws {
        let items = [item("a"), item("u0"), item("b")]
        let followed = try XCTUnwrap(
            follow(items, current: 1, replacements: ["u0": "t"], timeline: ["a", "t", "b"]))

        XCTAssertEqual(followed.pages.items.map(\.uid.nodeID), ["a", "t", "b"])
        XCTAssertEqual(followed.pages.index(of: uid("t")), 1)
        XCTAssertNil(followed.pages.index(of: uid("u0")))
        XCTAssertEqual(followed.current, 1)
        XCTAssertEqual(followed.arrived, [uid("t")])
    }

    func testFollowsTheWholeChainToTheUploadedEdit() throws {
        let items = [item("a"), item("u0"), item("b")]
        let followed = try XCTUnwrap(
            follow(items, current: 1, replacements: ["u0": "t", "t": "u1"], timeline: ["a", "u1", "b"]))

        XCTAssertEqual(followed.pages.items.map(\.uid.nodeID), ["a", "u1", "b"])
    }

    func testMissingPhotoStaysUntilRemovalIsConfirmed() throws {
        let items = [item("a"), item("u0"), item("b")]

        XCTAssertNil(follow(items, current: 1, replacements: ["x": "t"], timeline: ["a", "t", "b"]))

        let pages = TimelineSnapshot(trustingOrderOf: items)
        let earlier = try XCTUnwrap(ViewerReplacementFollow.removing(uid("a"), from: pages, current: 1))
        XCTAssertEqual(earlier.pages.items[earlier.current].uid, uid("u0"))
        let last = try XCTUnwrap(ViewerReplacementFollow.removing(uid("b"), from: earlier.pages, current: 1))
        XCTAssertEqual(last.pages.items[last.current].uid, uid("u0"))
        let current = try XCTUnwrap(ViewerReplacementFollow.removing(uid("u0"), from: earlier.pages, current: 0))
        XCTAssertEqual(current.pages.items[current.current].uid, uid("b"))
        XCTAssertNil(ViewerReplacementFollow.removing(uid("b"), from: current.pages, current: 0))
    }

    func testPhotoThatStillShowsIsNotSwapped() {
        let items = [item("a"), item("u0"), item("b")]

        XCTAssertNil(follow(items, current: 1, replacements: ["u0": "t"], timeline: ["a", "u0", "t", "b"]))
    }

    func testAnEditHiddenFromTheViewerDoesNotReplaceTheOpenPage() {
        let visible = item("before-edit")
        let hidden = item("hidden-edit")
        let followed = ViewerReplacementFollow.follow(
            TimelineSnapshot(trustingOrderOf: [visible]), current: 0,
            replacements: [visible.uid: hidden.uid], timeline: TimelineSnapshot(trustingOrderOf: [hidden]),
            canShowReplacement: { $0.uid != hidden.uid })
        XCTAssertNil(followed)
    }

    func testOpenPhotoMovesToItsReplacementThatAlreadyHasAPage() throws {
        let items = [item("a"), item("u0"), item("t")]
        let followed = try XCTUnwrap(follow(items, current: 1, replacements: ["u0": "t"], timeline: ["a", "t"]))

        XCTAssertEqual(followed.pages.items.map(\.uid.nodeID), ["a", "t"])
        XCTAssertEqual(followed.current, 1)
        XCTAssertEqual(followed.pages.index(of: uid("t")), 1)
        XCTAssertNil(followed.pages.index(of: uid("u0")))
        XCTAssertEqual(followed.arrived, [])
    }

    func testOpenPageKeepsItsPhotoWhenAnEarlierPageLeaves() throws {
        let items = [item("u0"), item("a"), item("t")]
        let followed = try XCTUnwrap(follow(items, current: 1, replacements: ["u0": "t"], timeline: ["a", "t"]))

        XCTAssertEqual(followed.pages.items.map(\.uid.nodeID), ["a", "t"])
        XCTAssertEqual(followed.current, 0, "the open page still shows a")
        XCTAssertEqual(followed.pages.index(of: uid("a")), 0)
    }

    func testOpenPageWinsASharedReplacement() throws {
        let items = [item("u0"), item("a"), item("v0")]
        let followed = try XCTUnwrap(
            follow(items, current: 2, replacements: ["u0": "t", "v0": "t"], timeline: ["a", "t"]))

        XCTAssertEqual(followed.pages.items.map(\.uid.nodeID), ["a", "t"])
        XCTAssertEqual(followed.current, 1)
        XCTAssertEqual(followed.arrived, [uid("t")])
    }

    func testAReturningTileArrivesSoTheViewerDropsItsOldImage() throws {
        // A second edit reuses the tile UID: u0 -> t -> u1 -> t.
        let items = [item("a"), item("u1")]
        let followed = try XCTUnwrap(
            follow(items, current: 1, replacements: ["u1": "t", "t": "u1"], timeline: ["a", "t"]))

        XCTAssertEqual(followed.pages.items.map(\.uid.nodeID), ["a", "t"])
        XCTAssertEqual(followed.current, 1)
        XCTAssertEqual(followed.arrived, [uid("t")])
    }

    private func follow(
        _ items: [PhotoItem], current: Int, replacements: [String: String], timeline: [String]
    ) -> ViewerReplacementFollow.Followed? {
        ViewerReplacementFollow.follow(
            TimelineSnapshot(trustingOrderOf: items),
            current: current,
            replacements: Dictionary(uniqueKeysWithValues: replacements.map { (uid($0.key), uid($0.value)) }),
            timeline: TimelineSnapshot(trustingOrderOf: timeline.map { item($0) }))
    }

    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: id) }

    private func item(_ id: String) -> PhotoItem {
        PhotoItem(uid: uid(id), captureTime: Date(timeIntervalSince1970: 0), mediaType: "image/jpeg")
    }
}
