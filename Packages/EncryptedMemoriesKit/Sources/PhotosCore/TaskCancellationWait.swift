import Foundation

extension Task where Success: Sendable, Failure == any Error {
    /// The task's result for one waiter. A cancelled waiter throws `CancellationError` at once; the task itself keeps
    /// running for its other waiters.
    package func valueUntilCancelled() async throws -> Success {
        let waiter = CancellableTaskWaiter<Success>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard waiter.attach(continuation) else { return }
                Task<Void, Never> { waiter.resume(with: await self.result) }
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
