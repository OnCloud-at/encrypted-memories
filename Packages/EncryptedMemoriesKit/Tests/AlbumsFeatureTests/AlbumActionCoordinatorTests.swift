import PhotosCore
import XCTest

@testable import AlbumCore
@testable import AlbumsFeature

private func coordinatorUID(_ nodeID: String) -> PhotoUID {
    PhotoUID(volumeID: "volume", nodeID: nodeID)
}

final class AlbumActionCoordinatorTests: XCTestCase {
    private func sharedAlbum(_ nodeID: String) -> SharedAlbumSummary {
        SharedAlbumSummary(
            node: AlbumNodeIdentifier(volumeID: "shared-volume", nodeID: nodeID),
            title: "Shared \(nodeID)",
            photoCount: 4,
            coverPhotoID: nil,
            owner: "Owner",
            lastActivityTime: nil,
            isSharedByURL: false,
            isMetadataDegraded: false
        )
    }

    @MainActor
    func testCreateAndAddRefreshesSharedAlbumState() async throws {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        let catalog = repository(backend)
        let coordinator = AlbumActionCoordinator(repository: catalog)

        let outcome = await coordinator.createAlbum(
            name: "  Summer  ",
            adding: [coordinatorUID("one"), coordinatorUID("two")]
        )

        XCTAssertEqual(outcome, .completed(albumID: "album-0"))
        XCTAssertEqual(coordinator.albums.map(\.title), ["Summer"])
        XCTAssertEqual(backend.added.first?.uids.count, 2)
        XCTAssertNil(coordinator.actionFailure)
        XCTAssertFalse(coordinator.isWorking)

        let before = backend.listAlbumRequests
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "a#media=1#order=1")
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "a#media=2#order=1")
        XCTAssertEqual(backend.listAlbumRequests, before + 1)
        let saved = backend.albums
        backend.albums = []
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "a#media=3#order=1", appearing: true)
        XCTAssertTrue(coordinator.albums.isEmpty, "a deletion while Collections was closed must be visible on return")
        backend.albums = saved
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "b#media=2#order=1")
        XCTAssertEqual(backend.listAlbumRequests, before + 3)
        coordinator.ownedAlbumsDidChange()
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "b#media=2#order=2")
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "b#media=2#order=3#pending")
        XCTAssertEqual(backend.listAlbumRequests, before + 5)
        backend.listError = URLError(.notConnectedToInternet)
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "c#media=1#order=1")
        XCTAssertNotNil(coordinator.loadFailure)
        backend.listError = nil
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "c#media=2#order=1")
        XCTAssertNil(coordinator.loadFailure)
        XCTAssertEqual(backend.listAlbumRequests, before + 7)
        let (versioned, releaseVersioned) = await heldAlbumRead(
            backend, coordinator, afterChange: "c#media=2#order=1")
        let manual = Task.immediate { await coordinator.refresh() }
        releaseVersioned.finish()
        _ = await versioned.value
        await manual.value
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "c#media=3#order=1")
        XCTAssertEqual(backend.listAlbumRequests, before + 9, "joining a manual refresh clears monitor proof")

        for mediaRevision in [4, 5] {
            let beforeManualRead = backend.listAlbumRequests
            let (manualRead, releaseManualRead) = await heldAlbumRead(backend, coordinator)
            let token = "c#media=\(mediaRevision)#order=1"
            let local = Task.immediate { await coordinator.refreshCatalog(shared: false, afterChange: token) }
            releaseManualRead.finish()
            _ = await manualRead.value
            let localFresh = await local.value
            XCTAssertTrue(localFresh)
            XCTAssertEqual(backend.listAlbumRequests, beforeManualRead + 1, "share the manual read")
        }
        let afterManualReads = backend.listAlbumRequests
        _ = await coordinator.refreshCatalog(shared: false, afterChange: "c#media=6#order=1")
        XCTAssertEqual(backend.listAlbumRequests, afterManualReads + 1, "later refresh reads again")

        let (old, release) = await heldAlbumRead(backend, coordinator)
        defer { release.finish() }
        try await catalog.deleteAlbum(albumID: "album-0")
        coordinator.ownedAlbumsDidChange()
        backend.albums = []
        let postDelete = Task.immediate { await coordinator.refreshCatalog(shared: false) }
        release.finish()
        let publishedOld = await old.value
        let publishedNew = await postDelete.value
        XCTAssertFalse(publishedOld)
        XCTAssertTrue(publishedNew)
        XCTAssertEqual(backend.deleted, ["album-0"])
        XCTAssertTrue(coordinator.albums.isEmpty)
    }

    @MainActor
    func testBothWaitersSeeAlbumsFromTheNewerRemoteRevision() async {
        let oldAlbum = AlbumSummary(id: "old", title: "Old", photoCount: 0, coverPhotoID: nil)
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites, albums: [oldAlbum])
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        let (old, release) = await heldAlbumRead(backend, coordinator, afterChange: "a#media=1#order=1")
        backend.albums = [AlbumSummary(id: "new", title: "New", photoCount: 0, coverPhotoID: nil)]
        let revision = "b#media=1#order=1"
        let first = Task.immediate {
            let fresh = await coordinator.refreshCatalog(shared: false, afterChange: revision)
            return fresh ? coordinator.albums.map(\.id) : []
        }
        let second = Task.immediate {
            let fresh = await coordinator.refreshCatalog(shared: false, afterChange: revision)
            return fresh ? coordinator.albums.map(\.id) : []
        }
        release.finish()

        _ = await old.value
        let firstAlbums = await first.value
        let secondAlbums = await second.value
        XCTAssertEqual(firstAlbums, ["new"])
        XCTAssertEqual(secondAlbums, ["new"])
        XCTAssertEqual(backend.listAlbumRequests, 2)
    }

    @MainActor
    func testCreatedAlbumMembershipFailureKeepsAlbumAndReportsRetryOutcome() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        backend.addError = AlbumError.partialAdd(succeeded: 1, total: 2, message: "retry later")
        let coordinator = AlbumActionCoordinator(repository: repository(backend))

        let outcome = await coordinator.createAlbum(
            name: "Summer",
            adding: [coordinatorUID("one"), coordinatorUID("two")]
        )

        XCTAssertEqual(outcome, .albumCreatedNeedsMembershipRetry(albumID: "album-0"))
        XCTAssertEqual(coordinator.albums.map(\.id), ["album-0"])
        XCTAssertNotNil(coordinator.actionFailure)
        XCTAssertTrue(coordinator.actionFailure?.message.contains("Summer") == true)
        XCTAssertFalse(coordinator.actionFailure?.message.contains("retry later") == true)
    }

    @MainActor
    func testExistingAlbumAddFailurePreservesSelectionForRetry() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        backend.addError = NSError(
            domain: "ProtonAlbumAPI",
            code: 2_000,
            userInfo: [NSLocalizedDescriptionKey: "service unavailable"]
        )
        let coordinator = AlbumActionCoordinator(repository: repository(backend))

        let succeeded = await coordinator.add([coordinatorUID("one")], to: "album-existing")

        XCTAssertFalse(succeeded)
        XCTAssertEqual(coordinator.actionFailure?.message, L10n.string("error.album_backend"))
        XCTAssertFalse(coordinator.actionFailure?.message.contains("service unavailable") == true)
        XCTAssertFalse(coordinator.isWorking)
    }

    @MainActor
    func testSharedCatalogRefreshAndLeaveUpdateOneSharedStateMachine() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        backend.sharedAlbums = [sharedAlbum("one"), sharedAlbum("two")]
        let coordinator = AlbumActionCoordinator(repository: repository(backend))

        _ = await coordinator.refreshCatalog(shared: true, afterChange: "a#media=1#order=1")
        XCTAssertEqual(coordinator.sharedAlbums.map(\.node.nodeID), ["one", "two"])
        backend.sharedAlbums = [sharedAlbum("one")]
        _ = await coordinator.refreshCatalog(shared: true, afterChange: "a#media=1#order=2")
        XCTAssertEqual(coordinator.sharedAlbums.map(\.node.nodeID), ["one"], "revocation must still be visible")
        backend.sharedAlbums = [sharedAlbum("one"), sharedAlbum("two")]
        await coordinator.refreshSharedAlbums()

        let left = await coordinator.leaveSharedAlbum(coordinator.sharedAlbums[0])

        XCTAssertTrue(left)
        XCTAssertEqual(backend.leftSharedAlbums.map(\.nodeID), ["one"])
        XCTAssertEqual(coordinator.sharedAlbums.map(\.node.nodeID), ["two"])
    }

    @MainActor
    func testMembershipHintsAvoidRedundantAddAndOnlySubmitMissingPhotos() async {
        let first = coordinatorUID("one")
        let second = coordinatorUID("two")
        let albumID = "album-existing"
        let backend = FakeAlbumBackend(
            capabilities: .sdkCatalogAndWrites,
            albums: [AlbumSummary(id: albumID, title: "Existing", photoCount: 1, coverPhotoID: nil)]
        )
        backend.memberships[first] = [AlbumNodeIdentifier(volumeID: "volume", nodeID: albumID)]
        let coordinator = AlbumActionCoordinator(repository: repository(backend))

        await coordinator.loadMemberships(for: [first, second])
        XCTAssertEqual(coordinator.membershipState(for: albumID), .some)
        XCTAssertEqual(coordinator.membershipState(for: "another-album"), AlbumMembershipState.none)

        backend.albums = [AlbumSummary(id: albumID, title: "Updated", photoCount: 2, coverPhotoID: nil)]
        let added = await coordinator.addWithCatalog([first, second], to: albumID)
        XCTAssertNotNil(added)
        backend.listError = URLError(.notConnectedToInternet)
        let fresh = await coordinator.refreshCatalog(shared: false, afterAdding: added)
        XCTAssertTrue(fresh)
        XCTAssertEqual(backend.listAlbumRequests, 1)
        XCTAssertEqual(coordinator.albums.first?.photoCount, 2)
        XCTAssertEqual(coordinator.albums.first?.title, "Updated")
        XCTAssertTrue(coordinator.hasCompletedInitialAlbumLoad)
        XCTAssertEqual(backend.added.count, 1)
        XCTAssertEqual(Set(backend.added[0].uids), Set([second]))
        XCTAssertEqual(coordinator.membershipState(for: albumID), .all)

        coordinator.ownedAlbumsDidChange()
        let outdated = await coordinator.refreshCatalog(shared: false, afterAdding: added)
        XCTAssertFalse(outdated)
        let redundantAdd = await coordinator.addWithCatalog([first, second], to: albumID)
        XCTAssertNotNil(redundantAdd)
        XCTAssertEqual(backend.added.count, 1)
        _ = await coordinator.refreshCatalog(shared: false, afterAdding: redundantAdd)
        XCTAssertEqual(backend.listAlbumRequests, 3)

        let interrupted = await coordinator.addWithCatalog([coordinatorUID("third")], to: albumID)
        XCTAssertNotNil(interrupted)
        XCTAssertNotNil(coordinator.loadFailure)
        backend.listError = nil
        let recovered = await coordinator.refreshCatalog(shared: false, afterAdding: interrupted)
        XCTAssertTrue(recovered)
        XCTAssertNil(coordinator.loadFailure)
        XCTAssertEqual(backend.listAlbumRequests, 5)
    }

    @MainActor
    func testLargeSelectionDoesNotSchedulePerPhotoMembershipReads() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        let selection = (0...AlbumActionCoordinator.membershipSelectionLimit)
            .map { coordinatorUID("\($0)") }

        await coordinator.loadMemberships(for: selection)

        XCTAssertTrue(backend.membershipRequests.isEmpty)
        XCTAssertNil(coordinator.membershipState(for: "album"))
    }
}

@MainActor
func heldAlbumRead(
    _ backend: FakeAlbumBackend, _ coordinator: AlbumActionCoordinator, afterChange token: String? = nil
) async -> (
    Task<Bool, Never>, AsyncStream<Void>.Continuation
) {
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    backend.listHold = {
        entered.continuation.finish()
        for await _ in release.stream {}
    }
    let old = Task { await coordinator.refreshCatalog(shared: false, afterChange: token) }
    for await _ in entered.stream {}
    backend.listHold = nil
    return (old, release.continuation)
}
