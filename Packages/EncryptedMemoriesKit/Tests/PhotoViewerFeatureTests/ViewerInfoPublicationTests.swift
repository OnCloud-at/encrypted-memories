import Foundation
import PhotoViewerCore
import PhotosCore
import Testing

@Suite("Viewer Info publication")
@MainActor
struct ViewerInfoPublicationTests {
    nonisolated private static let uid = PhotoUID(volumeID: "v", nodeID: "photo")

    @Test func aPublishedAlbumReadFailureCanFollowAConnectionReturn() async throws {
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(network: LibraryNetworkState(isReachable: false)))
        let connection = ConnectionLossWait(state: runtime)
        let token = connection.restorationToken(for: Self.uid)
        let pending = PhotoUID(localPending: .photoLibrary, identifier: "local")
        #expect(connection.restorationToken(for: pending) == nil)
        var membershipFailure: ViewerAlbumMembershipFailure?
        await ViewerInfoPublication.run(
            metadata: { "metadata" },
            memberships: { ViewerAlbumMembershipFailure(uid: Self.uid, cause: .network, connection: token) },
            isCurrent: { true },
            publishMetadata: { _ in },
            publishMemberships: { membershipFailure = $0 })

        let failure = try #require(membershipFailure)
        #expect(failure.canRetry)
        let wake = try #require(failure.reconnect?.after)
        runtime.update { $0.network = .init() }
        #expect(await connection.waitForRestoration(after: wake))
        #expect(
            ViewerAlbumMembershipFailure(uid: Self.uid, cause: .serviceTemporary, connection: token).reconnect == nil)
    }

    @Test func aCancelledRequestLeavesTheVisibleAlbumReadRetryable() {
        let token = ConnectionLossWait(state: LibraryRuntimeState()).restorationToken(for: Self.uid)
        let cause = ConnectionLossWait.readFailureCause(CancellationError())
        let failure = ViewerAlbumMembershipFailure(uid: Self.uid, cause: cause, connection: token)
        #expect(failure.canRetry)
    }

    @Test func aReturnForTheOldFailureDoesNotRestartAManualRetry() async throws {
        let connection = ConnectionLossWait(state: LibraryRuntimeState())
        let oldFailure = try #require(
            ConnectionLossWait.PublishedFailure(uid: Self.uid, after: connection.restorationToken(for: Self.uid)))
        let replacement = try #require(
            ConnectionLossWait.PublishedFailure(uid: Self.uid, after: connection.restorationToken(for: Self.uid)))
        var reloads = 0

        await oldFailure.retry(ifStillShown: nil) { reloads += 1 }
        await oldFailure.retry(ifStillShown: replacement) { reloads += 1 }
        #expect(reloads == 0, "A waiting reconnect cannot restart the manual request it predated")

        await replacement.retry(ifStillShown: replacement) { reloads += 1 }
        #expect(reloads == 1)
    }

    @Test func aPrefetchedFailureDoesNotStartAReloadBeforeTheFirstInfoResult() async throws {
        let connection = ConnectionLossWait(state: LibraryRuntimeState())
        let prefetched = try #require(
            ConnectionLossWait.PublishedFailure(uid: Self.uid, after: connection.restorationToken(for: Self.uid)))
        let metadata = Gate()
        let log = PublicationLog()
        let first = Task { @MainActor in
            await ViewerInfoPublication.run(
                metadata: {
                    await metadata.wait()
                    return "Photo details"
                },
                memberships: { [String]() },
                isCurrent: { true },
                publishMetadata: { log.append($0) },
                publishMemberships: { _ in })
        }
        let entered = await metadata.waitUntilEntered()
        #expect(entered)
        await prefetched.retry(ifStillShown: nil) { log.append("Reload") }
        await metadata.open()
        await first.value

        #expect(log.values == ["Photo details"])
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
