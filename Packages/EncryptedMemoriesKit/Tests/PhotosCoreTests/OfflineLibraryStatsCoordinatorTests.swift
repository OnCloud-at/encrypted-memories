import Foundation
import XCTest

@testable import PhotosCore

final class OfflineLibraryStatsCoordinatorTests: XCTestCase {
    private final class StatusSource: @unchecked Sendable {
        private let lock = NSLock()
        private var value: OfflineCacheStatus
        private var reads = 0
        private let firstStarted: DispatchSemaphore?
        private let releaseFirst: DispatchSemaphore?

        init(
            _ value: OfflineCacheStatus,
            firstStarted: DispatchSemaphore? = nil,
            releaseFirst: DispatchSemaphore? = nil
        ) {
            self.value = value
            self.firstStarted = firstStarted
            self.releaseFirst = releaseFirst
        }

        func set(_ value: OfflineCacheStatus) {
            lock.withLock { self.value = value }
        }

        func read() -> OfflineCacheStatus {
            let (snapshot, isFirst) = lock.withLock { () -> (OfflineCacheStatus, Bool) in
                reads += 1
                return (value, reads == 1)
            }
            if isFirst {
                firstStarted?.signal()
                releaseFirst?.wait()
            }
            return snapshot
        }

        var readCount: Int { lock.withLock { reads } }
    }

    private static func status(_ value: Int) -> OfflineCacheStatus {
        OfflineCacheStatus(
            cacheSizeBytes: Int64(value),
            previewCacheSizeBytes: Int64(value * 2),
            originalsCacheSizeBytes: Int64(value * 3)
        )
    }

    func testDelayedCallerReusesCompletedDemandButNewRequestAndMutationReadAgain() async throws {
        let coordinator = OfflineLibraryStatsCoordinator()
        let session = coordinator.beginSession()
        let demand = try XCTUnwrap(coordinator.requestRefresh(in: session))
        let source = StatusSource(Self.status(1))
        let initial = await coordinator.refresh(in: session, satisfying: demand) { source.read() }
        let delayed = await coordinator.refresh(in: session, satisfying: demand) { source.read() }
        XCTAssertEqual(initial, delayed)
        XCTAssertEqual(source.readCount, 1)

        source.set(Self.status(2))
        let newDemand = try XCTUnwrap(coordinator.requestRefresh(in: session))
        let fresh = await coordinator.refresh(in: session, satisfying: newDemand) { source.read() }
        XCTAssertEqual(fresh?.status, Self.status(2))
        XCTAssertEqual(source.readCount, 2)

        source.set(Self.status(3))
        let mutation = try XCTUnwrap(coordinator.markDirty(in: session))
        let afterMutation = await coordinator.refresh(in: session, satisfying: demand) { source.read() }
        let delayedMutation = await coordinator.refresh(in: session, satisfying: mutation) { source.read() }
        XCTAssertEqual(afterMutation, delayedMutation)
        XCTAssertEqual(afterMutation?.status, Self.status(3))
        XCTAssertEqual(source.readCount, 3)
        await coordinator.stopAndJoin(session)
    }
}
