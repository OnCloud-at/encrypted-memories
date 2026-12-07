import Foundation
import MediaFeedCore
import PhotosCore
import Testing

@testable import TimelineCore

@Suite @MainActor struct LibraryThumbnailUpdateCoordinatorTests {
    @Test func inventoryDeltaReturnsOnlyAddedUIDsInCurrentOrder() {
        let previous = [uid("a"), uid("b"), uid("removed")]
        let current = [uid("b"), uid("c"), uid("a"), uid("d"), uid("c")]

        #expect(LibraryInventoryDelta.addedUIDs(previous: previous, current: current) == [uid("c"), uid("d")])
    }

    @Test func laterRefreshMergesNewIDsAndRemovesDeletedPendingIDs() async {
        let availability = Availability()
        let coordinator = LibraryThumbnailUpdateCoordinator(policy: fastPolicy)
        let first = uid("first")
        let deleted = uid("deleted")
        let later = uid("later")

        coordinator.reconcile(currentUIDs: [first, deleted], addedUIDs: [first, deleted]) { uids, _ in
            await availability.resolution(for: uids)
        }
        #expect(await waitUntil { @MainActor in coordinator.state.pendingCount == 2 })
        coordinator.reconcile(currentUIDs: [first, later], addedUIDs: [later]) { uids, _ in
            await availability.resolution(for: uids)
        }
        #expect(await waitUntil { @MainActor in coordinator.state.pendingCount == 2 })

        await availability.makeAvailable(first)
        await availability.makeTerminal(later)
        #expect(await waitUntil { @MainActor in !coordinator.state.isActive })
    }

    private var fastPolicy: LibraryThumbnailUpdatePolicy {
        LibraryThumbnailUpdatePolicy(
            pollInterval: .milliseconds(5),
            maximumStatusBatch: 2,
            pollsBetweenRetries: 2
        )
    }

    private func uid(_ value: String) -> PhotoUID {
        PhotoUID(volumeID: "v", nodeID: value)
    }
}

private actor Availability {
    private var available = Set<PhotoUID>()
    private var terminal = Set<PhotoUID>()

    func makeAvailable(_ uid: PhotoUID) { available.insert(uid) }
    func makeTerminal(_ uid: PhotoUID) { terminal.insert(uid) }

    func resolution(for uids: [PhotoUID]) -> LibraryThumbnailResolutionSnapshot {
        LibraryThumbnailResolutionSnapshot(
            availableUIDs: uids.filter { available.contains($0) },
            terminalUIDs: uids.filter { terminal.contains($0) }
        )
    }
}
