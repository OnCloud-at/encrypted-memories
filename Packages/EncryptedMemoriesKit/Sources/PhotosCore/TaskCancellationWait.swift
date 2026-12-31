import Foundation

/// One operation's completion. A cancelled observer removes only its own wait.
package final class WorkCompletion: @unchecked Sendable {
    private typealias Waiters = [UUID: AsyncStream<Void>.Continuation]
    // Nil means the operation has finished.
    private let lock = NSLock()
    private var waiters: Waiters? = [:]

    package init() {}

    package var isFinished: Bool { lock.withLock { waiters == nil } }

    package func wait() async {
        let id = UUID()
        let (ends, end) = AsyncStream<Void>.makeStream()
        let registered = lock.withLock {
            guard waiters != nil else { return false }
            waiters?[id] = end
            return true
        }
        guard registered else { return }
        defer { lock.withLock { waiters?[id] = nil } }
        var iterator = ends.makeAsyncIterator()
        _ = await iterator.next()
    }

    package func finish() {
        let completed = lock.withLock {
            defer { waiters = nil }
            return waiters
        }
        completed?.values.forEach { $0.finish() }
    }

    #if DEBUG
        package var waiterCount: Int { lock.withLock { waiters?.count ?? 0 } }
    #endif
}

extension Task where Success: Sendable {
    /// The task's result for one waiter. A cancelled waiter throws `CancellationError` at once; the task itself keeps
    /// running for its other waiters.
    package func valueUntilCancelled() async throws -> Success {
        let waiter = CancellableTaskWaiter<Success>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard waiter.attach(continuation) else { return }
                Task<Void, Never> { waiter.resume(with: await self.result.mapError { $0 }) }
            }
        } onCancel: {
            waiter.cancel()
        }
    }
}

/// Resumes one waiter once, with the first of the task's result and the waiter's cancellation.
private final class CancellableTaskWaiter<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var outcome: Result<Value, any Error>?

    /// False when the waiter was already cancelled; the continuation is then resumed.
    func attach(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        let outcome = lock.withLock { () -> Result<Value, any Error>? in
            if self.outcome == nil { self.continuation = continuation }
            return self.outcome
        }
        guard let outcome else { return true }
        continuation.resume(with: outcome)
        return false
    }

    func cancel() {
        resume(with: .failure(CancellationError()))
    }

    func resume(with result: Result<Value, any Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Value, any Error>? in
            guard outcome == nil else { return nil }
            outcome = result
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}
