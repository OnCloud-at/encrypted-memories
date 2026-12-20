import Foundation

/// A one-shot event with a watchdog. The event, not the clock, releases a successful wait.
public final class AsyncTestSignal: @unchecked Sendable {
    /// The limit only ends a hung test. Machine load never reaches it.
    public static let hangLimit: Duration = .seconds(300)

    private let lock = NSLock()
    private var fired = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init() {}

    public func fire() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            fired = true
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        resumed.forEach { $0.resume() }
    }

    public var hasFired: Bool { lock.withLock { fired } }

    /// Returns when the event has happened, or when the awaiting task is cancelled.
    public func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready = lock.withLock { () -> Bool in
                    if fired || Task.isCancelled { return true }
                    waiters[id] = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { waiters.removeValue(forKey: id) }?.resume()
        }
    }

    /// Returns false when the producer ends before this event fires.
    public func wait(until producerFinished: AsyncTestSignal) async -> Bool {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.wait() }
            group.addTask { await producerFinished.wait() }
            _ = await group.next()
            group.cancelAll()
        }
        return hasFired
    }

    /// Returns false only when the watchdog ends a hung wait. Use a limit that only a hung test can reach.
    public func wait(limit: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await self.wait()
                return true
            }
            group.addTask {
                // test-rule-exception: this sleep is only a hang watchdog; the event controls successful waits.
                try? await Task.sleep(for: limit)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first && hasFired
        }
    }
}
