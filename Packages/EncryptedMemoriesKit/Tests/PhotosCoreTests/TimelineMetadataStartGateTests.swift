import Foundation
import SQLiteTestSupport
import XCTest

@testable import PhotosCore

/// The first full remote index build and the timeline metadata pass both read the whole library. The pass waits for
/// the build, but never longer than the gate's limits. The tests hold the gate's waits and release them, so no
/// assertion depends on how fast the machine is.
final class TimelineMetadataStartGateTests: XCTestCase {
    private let inventory = TimelineMetadataReconciliation.Inventory(
        items: [
            PhotoItem(
                uid: PhotoUID(volumeID: "library", nodeID: "0001"), captureTime: Date(timeIntervalSince1970: 500),
                mediaType: "image/jpeg")
        ], classifiedNodeIDs: [], libraryID: "library")

    func testRetirementEndsAHeldPassWithoutRunningIt() async {
        let waits = HeldWaits()
        let gate = TimelineMetadataStartGate(startLimit: .seconds(60), limit: .seconds(60), sleep: waits.sleep)
        let reconciliation = TimelineMetadataReconciliation(startGate: gate, taskPriority: .userInitiated)
        let events = StartGateEvents()
        reconciliation.schedule(inventory) { _ in await events.append("pass") }
        let waiting = await waits.waitUntilRequested(1)
        XCTAssertTrue(waiting, "the gate never started its limit timer")
        reconciliation.retire()
        let joined = AsyncTestSignal()
        let join = Task {
            await reconciliation.waitForCurrentPass()
            joined.fire()
        }
        await awaitEvent(joined, "the shutdown joining the held pass")
        join.cancel()
        let log = await events.entries
        XCTAssertEqual(log, [])
    }
}

/// The gate's sleeper: every wait is recorded and held until the test releases it.
private final class HeldWaits: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []
    private var held: [CheckedContinuation<Void, any Error>] = []
    private var counters: [(count: Int, signal: AsyncTestSignal)] = []

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in try await hold(duration) }
    }

    var requested: [Duration] {
        get async { lock.withLock { durations } }
    }

    private func hold(_ duration: Duration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Checked under the lock: a cancellation handler that already ran cannot leave this wait held.
                let ready = lock.withLock { () -> [AsyncTestSignal]? in
                    if Task.isCancelled { return nil }
                    durations.append(duration)
                    held.append(continuation)
                    let ready = counters.filter { $0.count <= durations.count }
                    counters.removeAll { $0.count <= durations.count }
                    return ready.map(\.signal)
                }
                guard let ready else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                ready.forEach { $0.fire() }
            }
        } onCancel: {
            // The gate cancels its timer when it opens; a held wait ends then.
            let pending = lock.withLock { () -> [CheckedContinuation<Void, any Error>] in
                defer { held = [] }
                return held
            }
            pending.forEach { $0.resume(throwing: CancellationError()) }
        }
    }

    /// Returns false when the gate has not asked for `count` waits within the hang limit.
    func waitUntilRequested(_ count: Int) async -> Bool {
        let signal = AsyncTestSignal()
        let ready = lock.withLock { () -> Bool in
            if durations.count >= count { return true }
            counters.append((count, signal))
            return false
        }
        if ready { return true }
        return await signal.wait(limit: XCTestCase.hangLimit)
    }
}

private actor StartGateEvents {
    private(set) var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}
