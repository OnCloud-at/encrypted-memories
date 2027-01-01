import Foundation

/// Handle to a thumbnail subscription. The registration is safe to end from any executor and is
/// idempotent, so a platform host can release its observer during deterministic teardown without racing a wake.
public final class ThumbnailWakeRegistration: @unchecked Sendable {
    private let lock = NSLock()
    private var cancel: (() -> Void)?

    fileprivate init(cancel: @escaping () -> Void) {
        self.cancel = cancel
    }

    /// Remove only this observer. Calling `end()` more than once has no effect.
    public func end() {
        let action = lock.withLock {
            defer { cancel = nil }
            return cancel
        }
        action?()
    }

    deinit { end() }
}

/// Registration is synchronous. A writer can capture the subscribers at commit and notify them after unlocking.
package final class ThumbnailObservers<Input: Sendable>: @unchecked Sendable {
    package typealias Callback = @Sendable (Input) -> Void
    private let lock = NSLock()
    private var callbacks: [UUID: Callback] = [:]

    package init() {}

    package func add(_ callback: @escaping Callback) -> ThumbnailWakeRegistration {
        let id = UUID()
        lock.withLock { callbacks[id] = callback }
        return ThumbnailWakeRegistration { [weak self] in
            self?.lock.withLock { self?.callbacks[id] = nil }
        }
    }

    package func snapshot() -> [Callback] { lock.withLock { Array(callbacks.values) } }

    package func call(_ value: Input) {
        for callback in snapshot() { callback(value) }
    }
}
