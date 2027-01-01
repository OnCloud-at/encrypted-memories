import DesignSystemCore
import Foundation
import PhotoViewerCore
import PhotosCore
import Testing

@Suite("Viewer Info publication")
@MainActor
struct ViewerInfoPublicationTests {
    @Test func aPublishedAlbumReadFailureCanFollowAConnectionReturn() async throws {
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(network: LibraryNetworkState(isReachable: false)))
        let connection = ConnectionLossWait(state: runtime)
        let token = connection.restorationToken
        var membershipFailure: ViewerAlbumMembershipFailure?
        await ViewerInfoPublication.run(
            metadata: { "metadata" },
            memberships: { ViewerAlbumMembershipFailure(cause: .network, connection: token) },
            isCurrent: { true },
            publishMetadata: { _ in },
            publishMemberships: { membershipFailure = $0 })

        let failure = try #require(membershipFailure)
        #expect(failure.canRetry)
        let wake = try #require(failure.reconnectAfter)
        runtime.update { $0.network = .init() }
        #expect(await connection.waitForRestoration(after: wake))
        #expect(ViewerAlbumMembershipFailure(cause: .serviceTemporary, connection: token).reconnectAfter == nil)
    }

    @Test func movingToAnotherPhotoReplacesTheWaitForTheSameConnectionReturn() {
        let token = ConnectionLossWait(state: LibraryRuntimeState()).restorationToken
        let first = PhotoUID(volumeID: "v", nodeID: "first")
        let next = PhotoUID(volumeID: "v", nodeID: "next")
        #expect(
            ViewerInfoRead.taskID(uid: first, after: token, generation: 0)
                != ViewerInfoRead.taskID(uid: next, after: token, generation: 0))
    }

    @Test func metadataReconnectLeavesRefusedMembershipsAlone() {
        let token = ConnectionLossWait(state: LibraryRuntimeState()).restorationToken
        let refusal = ViewerAlbumMembershipFailure(cause: .authentication, connection: token)
        #expect(ViewerInfoRead.metadata.reconnectAfter(metadata: token, memberships: refusal.reconnectAfter) == token)
        #expect(ViewerInfoRead.memberships.reconnectAfter(metadata: token, memberships: refusal.reconnectAfter) == nil)
    }

    @Test(arguments: [false, true])
    func nothingMoreIsPublishedAfterThePhotoChangedOrTheRunWasCancelled(cancelled: Bool) async throws {
        let albums = Gate()
        let log = PublicationLog()
        let current = PublicationLog()
        let run = Task { @MainActor in
            await ViewerInfoPublication.run(
                metadata: { "metadata" },
                memberships: {
                    await albums.wait()
                    return ["Holiday"]
                },
                isCurrent: { current.values.isEmpty },
                publishMetadata: { log.append($0) },
                publishMemberships: { log.append($0.joined()) }
            )
        }
        try await waitUntil { log.values == ["metadata"] }
        if cancelled {
            // A retry or a privacy change replaces the task, which cancels this one.
            run.cancel()
        } else {
            // The person swiped to the next photo before the album read ended.
            current.append("moved")
        }
        await albums.open()
        await run.value
        #expect(log.values == ["metadata"])
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("condition did not become true before timeout")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
private final class PublicationLog {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}
