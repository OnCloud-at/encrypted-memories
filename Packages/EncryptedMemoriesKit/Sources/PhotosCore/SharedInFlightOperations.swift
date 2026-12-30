import Foundation

/// Lets overlapping callers with the same key share one running operation. It keeps no finished result: a caller
/// that arrives after the operation ended starts a new one.
///
/// Each caller waits on its own. A cancelled caller stops waiting at once; the operation is cancelled only when no
/// caller waits for it any more. `invalidate()` detaches every running operation, so later callers start new ones,
/// while the callers that already wait keep the answer of the operation they joined. `invalidateAndJoin()` also
/// cancels the detached operations and waits until they ended, before their owner shuts the client down.
package actor SharedInFlightOperations<Key: Hashable & Sendable, Value: Sendable> {
    private struct Flight {
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Value, any Error>] = [:]
    }

    private var flights: [UUID: Flight] = [:]
    private var current: [Key: UUID] = [:]
    package private(set) var generation: UInt64 = 0
    #if DEBUG
        private var callerCountWatchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    #endif

    package init() {}

    package func run(
        _ key: Key,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                join(key, waiterID: waiterID, continuation: continuation, operation: operation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    /// A page can leave running single reads to their existing callers and join them separately.
    package func runningIndices(in keys: [Key]) -> (indices: [Int], generation: UInt64) {
        (keys.indices.filter { current[keys[$0]] != nil }, generation)
    }

    /// The callers that wait now, over all running operations.
    package var waitingCallers: Int { flights.values.reduce(0) { $0 + $1.waiters.count } }

    #if DEBUG
        /// Returns once `count` callers wait, without a clock. It lets a test start the next caller only after the
        /// previous one joined.
        package func waitUntilCallersWait(_ count: Int) async {
            if waitingCallers >= count { return }
            await withCheckedContinuation { continuation in
                callerCountWatchers.append((count, continuation))
            }
        }
    #endif

    package func invalidate() {
        generation &+= 1
        current.removeAll()
    }

    package func invalidateAndJoin() async {
        invalidate()
        let tasks = flights.values.compactMap(\.task)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    private func join(
        _ key: Key,
        waiterID: UUID,
        continuation: CheckedContinuation<Value, any Error>,
        operation: @escaping @Sendable () async throws -> Value
    ) {
        if let flightID = current[key], flights[flightID] != nil {
            flights[flightID]?.waiters[waiterID] = continuation
        } else {
            let flightID = UUID()
            flights[flightID] = Flight(waiters: [waiterID: continuation])
            current[key] = flightID
            let task = Task { [weak self] in
                let result: Result<Value, any Error>
                do {
                    result = .success(try await operation())
                } catch {
                    result = .failure(error)
                }
                await self?.complete(key, flightID: flightID, result: result)
            }
            flights[flightID]?.task = task
        }
        if Task.isCancelled {
            cancelWaiter(waiterID)
        }
        #if DEBUG
            let waiting = waitingCallers
            let ready = callerCountWatchers.filter { $0.count <= waiting }
            callerCountWatchers.removeAll { $0.count <= waiting }
            for watcher in ready { watcher.continuation.resume() }
        #endif
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let (flightID, flight) = flights.first(where: { $0.value.waiters[waiterID] != nil }),
            let continuation = flights[flightID]?.waiters.removeValue(forKey: waiterID)
        else { return }
        if flight.waiters.count == 1 {
            // Nobody waits any more. A later caller must not join the cancelled operation; the operation stays in
            // `flights` until it ended, so a shutdown still joins it.
            current = current.filter { $0.value != flightID }
            flight.task?.cancel()
        }
        continuation.resume(throwing: CancellationError())
    }

    private func complete(_ key: Key, flightID: UUID, result: Result<Value, any Error>) {
        if current[key] == flightID {
            current[key] = nil
        }
        guard let flight = flights.removeValue(forKey: flightID) else { return }
        for continuation in flight.waiters.values {
            continuation.resume(with: result)
        }
    }
}
