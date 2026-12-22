import Foundation
import ProtonDriveSDK

/// Couples one SDK operation to its matching native cancellation call with the same token.
enum SDKCancellableOperation {
    static func run<Value: Sendable>(
        token: UUID = UUID(),
        operation: @Sendable @escaping (UUID) async throws -> Value,
        cancel: @Sendable @escaping (UUID) async -> Void
    ) async throws -> Value {
        let cancellation = SDKCancellationJoin(token: token, cancel: cancel)
        let result: Result<Value, any Error>
        do {
            result = .success(
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await operation(token)
                } onCancel: {
                    cancellation.request()
                })
        } catch {
            result = .failure(error)
        }

        // A non-cooperative operation can return while cancellation is already pending. Requesting
        // again is harmless and closes the race with the synchronous cancellation handler.
        if Task.isCancelled {
            cancellation.request()
        }
        await cancellation.join()

        switch result {
        case .success(let value):
            try Task.checkCancellation()
            return value
        case .failure(let error):
            throw error
        }
    }
}

private final class SDKCancellationJoin: @unchecked Sendable {
    private let token: UUID
    private let cancel: @Sendable (UUID) async -> Void
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    init(token: UUID, cancel: @escaping @Sendable (UUID) async -> Void) {
        self.token = token
        self.cancel = cancel
    }

    func request() {
        lock.withLock {
            guard task == nil else { return }
            task = Task { [token, cancel] in
                await cancel(token)
            }
        }
    }

    func join() async {
        let pending = lock.withLock { task }
        await pending?.value
    }
}

/// Thread-safe buffer for SDK enumeration callbacks. Callers publish the result only after the
/// native enumeration has completed, so a callback failure cannot expose a partial timeline.
final class SDKEnumerationCollector<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [Element] = []
    private var firstError: (any Error)?

    func receive(_ result: Result<Element, any Error>) {
        lock.withLock {
            guard firstError == nil else { return }
            switch result {
            case .success(let element):
                elements.append(element)
            case .failure(let error):
                firstError = error
            }
        }
    }

    /// Everything received so far and the first callback failure, without throwing. Callers use it when elements
    /// that arrived before a failure still describe completed work.
    func snapshot() -> (elements: [Element], failure: (any Error)?) {
        lock.withLock { (elements, firstError) }
    }

    func collected() throws -> [Element] {
        try lock.withLock {
            if let firstError {
                throw firstError
            }
            return elements
        }
    }
}

/// The answer of the SDK for one node of a batch write.
typealias SDKNodeResult = IdentifiedResult<SDKNodeUid, Void>

extension IdentifiedResult {
    /// The error of a failed item, or `nil` for a success.
    var error: ProtonDriveSDKError? {
        guard case .failure(_, let error) = self else { return nil }
        return error
    }
}
