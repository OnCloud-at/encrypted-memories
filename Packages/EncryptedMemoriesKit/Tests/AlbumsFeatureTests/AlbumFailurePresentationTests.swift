import Foundation
import PhotosCore
import XCTest

@testable import AlbumCore
@testable import AlbumsFeature

final class AlbumFailurePresentationTests: XCTestCase {
    @MainActor
    func testAnAlbumSectionExistsOnlyWhileItHoldsSomethingToOpenOrUse() async {
        var capabilities = AlbumCapabilities.sdkCatalogAndWrites
        capabilities.canCreate = false
        let backend = FakeAlbumBackend(capabilities: capabilities, albums: [])
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        XCTAssertTrue(coordinator.showsAlbumsSection, "the first load shows its loading row")
        XCTAssertFalse(coordinator.showsSharedAlbumsSection)

        await coordinator.refresh()
        await coordinator.refreshSharedAlbums()
        XCTAssertFalse(coordinator.showsAlbumsSection)
        XCTAssertFalse(coordinator.showsSharedAlbumsSection)

        backend.listError = URLError(.timedOut)
        backend.sharedListError = URLError(.timedOut)
        await coordinator.refresh()
        await coordinator.refreshSharedAlbums()
        XCTAssertTrue(coordinator.showsAlbumsSection, "a failed load is never shown as no albums")
        XCTAssertTrue(coordinator.showsSharedAlbumsSection)
    }

    @MainActor
    func testCancelledReadsKeepCachedListsWithoutAnError() async {
        for error: any Error in [CancellationError(), URLError(.cancelled)] {
            let backend = FakeAlbumBackend(
                capabilities: .sdkCatalogAndWrites,
                albums: [AlbumSummary(id: "existing", title: "Trip", photoCount: 2, coverPhotoID: nil)]
            )
            backend.sharedAlbums = [sharedAlbum()]
            let coordinator = AlbumActionCoordinator(repository: repository(backend))
            await coordinator.refresh()
            await coordinator.refreshSharedAlbums()
            backend.listError = error
            backend.sharedListError = error

            let owned = await coordinator.refreshCatalog(shared: false)
            let shared = await coordinator.refreshCatalog(shared: true)
            XCTAssertFalse(owned)
            XCTAssertFalse(shared)

            XCTAssertEqual(coordinator.albums.map(\.id), ["existing"])
            XCTAssertEqual(coordinator.sharedAlbums.map(\.node.nodeID), ["shared"])
            XCTAssertNil(coordinator.loadFailure)
            XCTAssertNil(coordinator.sharedLoadFailure)
            XCTAssertNil(coordinator.loadErrorMessage)
            XCTAssertNil(coordinator.sharedLoadErrorMessage)
            XCTAssertFalse(coordinator.showsAlbumLoadingPlaceholder)
            XCTAssertFalse(coordinator.showsSharedAlbumLoadingPlaceholder)
            XCTAssertEqual(backend.listAlbumRequests, 2)
            XCTAssertEqual(backend.listSharedAlbumRequests, 2)
        }
    }

    @MainActor
    func testManualReadAfterTransientFailureCanRecoverWithoutReplayingWrites() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        backend.listError = URLError(.notConnectedToInternet)
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        await coordinator.refresh()
        XCTAssertEqual(backend.listAlbumRequests, 1)
        XCTAssertEqual(coordinator.loadErrorMessage, L10n.string("albums.load_failed_message"))

        backend.listError = nil
        backend.albums = [AlbumSummary(id: "recovered", title: "Trip", photoCount: 2, coverPhotoID: nil)]
        await coordinator.refresh()

        XCTAssertEqual(coordinator.albums.map(\.id), ["recovered"])
        XCTAssertNil(coordinator.loadErrorMessage)
        XCTAssertEqual(backend.listAlbumRequests, 2)
        XCTAssertTrue(backend.created.isEmpty)
        XCTAssertTrue(backend.added.isEmpty)
        XCTAssertTrue(backend.deleted.isEmpty)
    }

    @MainActor
    func testSuccessfulCreateWithFailedReloadKeepsTheSuccessAndCachedAlbums() async {
        let backend = FakeAlbumBackend(
            capabilities: .sdkCatalogAndWrites,
            albums: [AlbumSummary(id: "existing", title: "Trip", photoCount: 2, coverPhotoID: nil)]
        )
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        await coordinator.refresh()
        backend.listError = URLError(.timedOut)

        let outcome = await coordinator.createAlbum(name: "New album")

        XCTAssertEqual(outcome, .completed(albumID: "album-0"))
        XCTAssertNil(coordinator.actionFailure)
        XCTAssertEqual(backend.created, ["New album"])
        XCTAssertEqual(coordinator.albums.map(\.id), ["existing"])
        XCTAssertEqual(coordinator.loadErrorMessage, L10n.string("albums.load_failed_message"))
        XCTAssertEqual(coordinator.loadFailure?.canRetry, true)
        XCTAssertEqual(backend.listAlbumRequests, 2)

        // A read already in flight cannot overwrite the next mutation's rows or its reload error.
        for failReload in [false, true] {
            let (old, release) = await heldAlbumRead(backend, coordinator)
            let joined = Task.immediate { await coordinator.refreshCatalog(shared: false) }
            backend.listError = failReload ? URLError(.timedOut) : nil
            let created = await coordinator.createAlbum(name: "Next")
            XCTAssertNotNil(created)
            let expected = coordinator.albums
            XCTAssertEqual(coordinator.loadFailure != nil, failReload)
            backend.listError = nil
            backend.albums = []
            release.finish()
            let publishedOld = await old.value
            XCTAssertFalse(publishedOld)
            let published = await joined.value
            XCTAssertFalse(published)
            XCTAssertEqual(coordinator.albums, expected)
            XCTAssertEqual(coordinator.loadFailure != nil, failReload)
        }

        backend.listError = CancellationError()
        let refreshed = await coordinator.refreshCatalog(shared: false)
        XCTAssertFalse(refreshed)
        XCTAssertEqual(coordinator.loadFailure?.canRetry, true)
        XCTAssertEqual(coordinator.albums.map(\.id), ["existing", "album-0", "album-1"])
    }

    @MainActor
    func testCancelledTaskDoesNotPublishALateSuccessfulRead() async {
        let backend = FakeAlbumBackend(capabilities: .sdkCatalogAndWrites)
        let coordinator = AlbumActionCoordinator(repository: repository(backend))
        await coordinator.refresh()
        backend.albums = [AlbumSummary(id: "late", title: "Trip", photoCount: 2, coverPhotoID: nil)]
        backend.sharedAlbums = [sharedAlbum()]
        let cancelled = readTask {
            withUnsafeCurrentTask { $0?.cancel() }
            await coordinator.refresh()
            await coordinator.refreshSharedAlbums()
        }
        await finish([cancelled])

        XCTAssertTrue(coordinator.albums.isEmpty)
        XCTAssertTrue(coordinator.sharedAlbums.isEmpty)
        XCTAssertNil(coordinator.loadFailure)
        XCTAssertNil(coordinator.sharedLoadFailure)
    }

    @MainActor
    func testAReplacementReadIsNotDroppedWhenTheFirstReadIsCancelled() async {
        for (shared, cancelReplacement) in [(false, false), (true, false), (false, true), (true, true)] {
            let backend = FakeAlbumBackend(
                capabilities: .sdkCatalogAndWrites,
                albums: [AlbumSummary(id: "replacement", title: "Trip", photoCount: 2, coverPhotoID: nil)]
            )
            backend.sharedAlbums = [sharedAlbum()]
            let gate = CancelledAlbumReadGate()
            backend.listHold = { await gate.hold() }
            let coordinator = AlbumActionCoordinator(repository: repository(backend))
            @MainActor func refresh() async {
                if shared { await coordinator.refreshSharedAlbums() } else { await coordinator.refresh() }
            }
            let first = readTask {
                await refresh()
                XCTAssertTrue(shared ? coordinator.isLoadingShared : coordinator.isLoading)
            }
            await fulfillment(of: [gate.heldExpectation], timeout: 5)
            first.cancel()
            // Join before releasing the cancelled read, including a caller that cancels while waiting.
            let cancelled = readTask { await refresh() }
            let replacement = readTask { await refresh() }
            let secondReplacement = readTask {
                let fresh = await coordinator.refreshCatalog(shared: shared)
                XCTAssertEqual(fresh, !cancelReplacement)
            }
            cancelled.cancel()
            backend.listHold = {
                if cancelReplacement { withUnsafeCurrentTask { $0?.cancel() } }
            }
            await gate.open()
            await finish([first, cancelled, replacement, secondReplacement])
            XCTAssertFalse(shared ? coordinator.isLoadingShared : coordinator.isLoading)

            XCTAssertEqual(shared ? backend.listSharedAlbumRequests : backend.listAlbumRequests, 2)
            if cancelReplacement {
                XCTAssertFalse(
                    shared ? coordinator.hasCompletedInitialSharedAlbumLoad : coordinator.hasCompletedInitialAlbumLoad)
                XCTAssertNil(shared ? coordinator.sharedLoadFailure : coordinator.loadFailure)
                backend.listHold = nil
                let retried = await coordinator.refreshCatalog(shared: shared)
                XCTAssertTrue(retried)
                continue
            }
            if shared {
                XCTAssertEqual(coordinator.sharedAlbums.map(\.node.nodeID), ["shared"])
                XCTAssertTrue(coordinator.hasCompletedInitialSharedAlbumLoad)
                XCTAssertNil(coordinator.sharedLoadFailure)
                XCTAssertFalse(coordinator.showsSharedAlbumLoadingPlaceholder)
            } else {
                XCTAssertEqual(coordinator.albums.map(\.id), ["replacement"])
                XCTAssertTrue(coordinator.hasCompletedInitialAlbumLoad)
                XCTAssertNil(coordinator.loadFailure)
                XCTAssertFalse(coordinator.showsAlbumLoadingPlaceholder)
            }
        }
    }

    @MainActor
    private func readTask(
        _ operation: @escaping @MainActor @Sendable () async -> Void
    ) -> AlbumReadTestTask {
        let finished = expectation(description: "album read caller completed")
        let task = Task.immediate { @MainActor in
            await operation()
            finished.fulfill()
        }
        return AlbumReadTestTask(task: task, finished: finished)
    }

    @MainActor
    private func finish(_ tasks: [AlbumReadTestTask]) async {
        await fulfillment(of: tasks.map(\.finished), timeout: 5)
        for task in tasks { task.cancel() }
    }

    private func sharedAlbum() -> SharedAlbumSummary {
        SharedAlbumSummary(
            node: AlbumNodeIdentifier(volumeID: "shared-volume", nodeID: "shared"),
            title: "Shared trip", photoCount: 2, coverPhotoID: nil, owner: nil,
            lastActivityTime: nil, isSharedByURL: false, isMetadataDegraded: false
        )
    }
}

private actor CancelledAlbumReadGate {
    private var isOpen = false
    private var held: CheckedContinuation<Void, Never>?
    nonisolated let heldExpectation = XCTestExpectation(description: "album read reached gate")

    func hold() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            held = continuation
            heldExpectation.fulfill()
        }
    }

    func open() {
        isOpen = true
        held?.resume()
        held = nil
    }
}

private struct AlbumReadTestTask {
    let task: Task<Void, Never>
    let finished: XCTestExpectation

    func cancel() { task.cancel() }
}
