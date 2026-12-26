import Foundation

/// Runs one operation for each item, at most `limit` at once, and keeps the item order in the answers.
///
/// Each item runs in its own unstructured task that the caller awaits before it returns, so no item outlives the call.
/// A cancellation of the caller cancels every running item and starts no further item. This replaces replenishing
/// task groups: with Swift 6.4 in optimized builds, a group child that catches the error of a cancelled read could
/// complete into a group that had already been destroyed (`swift::TaskGroup::offer` on freed memory).
public enum BoundedConcurrency {
    /// One answer for each item, in order. An item that never started because the caller was cancelled is nil.
    public static func map<Item: Sendable, Value: Sendable>(
        _ items: [Item], limit: Int, progress: (@Sendable (_ finished: Int) async -> Void)? = nil,
        _ operation: @escaping @Sendable (Item) async -> Value
    ) async -> [Value?] {
        await run(items, limit: limit, stopsOnFailure: false, progress: progress) { await operation($0) }
            .results.map { try? $0?.get() }
    }

    /// One answer for each item, in order. The first failure cancels the other items and is thrown once every running
    /// item has ended; `progress` counts no item after it. A cancelled caller gets `CancellationError` unless an item
    /// failed first.
    public static func throwingMap<Item: Sendable, Value: Sendable>(
        _ items: [Item], limit: Int, progress: (@Sendable (_ finished: Int) async -> Void)? = nil,
        _ operation: @escaping @Sendable (Item) async throws -> Value
    ) async throws -> [Value] {
        let run = await run(items, limit: limit, stopsOnFailure: true, progress: progress, operation)
        if let failure = run.firstFailure { throw failure }
        let values = run.results.compactMap { try? $0?.get() }
        guard values.count == items.count else { throw CancellationError() }
        return values
    }

    /// Loads the items ahead and hands each value to `consume` in item order, one after the other. At most `limit`
    /// items load or wait at once, including the one that `consume` holds. A load failure prevents new loads and cancels
    /// later ones. The first failure in item order, or a cancellation, is thrown once every started load has ended.
    public static func forEachInOrder<Item: Sendable, Value: Sendable>(
        _ items: [Item], limit: Int, isolation: isolated (any Actor)? = #isolation,
        load: @escaping @Sendable (Item) async throws -> Value, consume: (Item, Value) async throws -> Void
    ) async throws {
        let state = BoundedRun<Value>(loadsInOrder: true)
        let failure = await withTaskCancellationHandler {
            var next = 0
            var failure: (any Error)?
            for (index, item) in items.enumerated() {
                while next < min(index + max(limit, 1), items.count) {
                    let ahead = items[next]
                    guard state.start(next, { try await load(ahead) }) else { break }
                    next += 1
                }
                guard index < next else { break }
                let result = await state.settle(index)
                guard failure == nil else { continue }
                do {
                    try Task.checkCancellation()
                    try await consume(item, result.get())
                } catch {
                    failure = error
                    state.stop()
                }
            }
            state.finish()
            return failure
        } onCancel: {
            state.stop()
        }
        if let failure { throw failure }
        try Task.checkCancellation()
    }

    private static func run<Item: Sendable, Value: Sendable>(
        _ items: [Item], limit: Int, stopsOnFailure: Bool, progress: (@Sendable (Int) async -> Void)?,
        _ operation: @escaping @Sendable (Item) async throws -> Value
    ) async -> (results: [Result<Value, any Error>?], firstFailure: (any Error)?) {
        guard !items.isEmpty else { return ([], nil) }
        let state = BoundedRun<Value>()
        return await withTaskCancellationHandler {
            var results: [Result<Value, any Error>?] = Array(repeating: nil, count: items.count)
            var next = 0
            var running = 0
            var finished = 0
            var firstFailure: (any Error)?
            func startNext() {
                guard next < items.count else { return }
                let item = items[next]
                guard state.start(next, { try await operation(item) }) else { return }
                next += 1
                running += 1
            }
            for _ in 0..<min(max(limit, 1), items.count) { startNext() }
            while running > 0 {
                let index = await state.nextEnded()
                running -= 1
                finished += 1
                let result = await state.settle(index)
                results[index] = result
                if case .failure(let error) = result, stopsOnFailure, firstFailure == nil {
                    firstFailure = error
                    state.stop()
                }
                startNext()
                // After a failure the other items only end; the run reports no further progress.
                if firstFailure == nil { await progress?(finished) }
            }
            state.finish()
            return (results, firstFailure)
        } onCancel: {
            state.stop()
        }
    }
}

/// The shared state of one run. Only runs that settle by completion order record completion indices.
final class BoundedRun<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let loadsInOrder: Bool
    private var tasks: [Int: Task<Value, any Error>] = [:]
    private var ended: [Int] = []
    private var waiter: CheckedContinuation<Int, Never>?
    private var stopped = false
    private var returned = false

    init(loadsInOrder: Bool = false) { self.loadsInOrder = loadsInOrder }

    /// Starts the item at `index` unless the run stopped. False when it did not start.
    func start(_ index: Int, _ operation: @escaping @Sendable () async throws -> Value) -> Bool {
        lock.withLock {
            guard !stopped else { return false }
            tasks[index] = Task {
                var failed = true
                defer { self.ended(index, failed: failed) }
                let value = try await operation()
                failed = false
                return value
            }
            return true
        }
    }

    /// Cancels every running item and starts no further item.
    func stop() {
        let running = lock.withLock {
            stopped = true
            return Array(tasks.values)
        }
        running.forEach { $0.cancel() }
    }

    /// Waits until a running item has ended and returns its index.
    func nextEnded() async -> Int {
        await withCheckedContinuation { continuation in
            let index: Int? = lock.withLock {
                guard ended.isEmpty else { return ended.removeFirst() }
                waiter = continuation
                return nil
            }
            if let index { continuation.resume(returning: index) }
        }
    }

    /// Awaits the task of a started item and forgets it.
    func settle(_ index: Int) async -> Result<Value, any Error> {
        guard let task = lock.withLock({ tasks[index] }) else {
            preconditionFailure("BoundedConcurrency settled an item that it did not start")
        }
        let result = await task.result
        lock.withLock { tasks[index] = nil }
        return result
    }

    /// Every started item has ended.
    func finish() { lock.withLock { returned = true } }

    private func ended(_ index: Int, failed: Bool) {
        let (waiter, laterLoads): (CheckedContinuation<Int, Never>?, [Task<Value, any Error>]) = lock.withLock {
            #if DEBUG
                precondition(!returned, "a BoundedConcurrency item ended after the call returned")
            #endif
            if loadsInOrder {
                guard failed else { return (nil, []) }
                stopped = true
                return (nil, tasks.compactMap { $0.key > index ? $0.value : nil })
            }
            guard let waiter = self.waiter else {
                ended.append(index)
                return (nil, [])
            }
            self.waiter = nil
            return (waiter, [])
        }
        waiter?.resume(returning: index)
        laterLoads.forEach { $0.cancel() }
    }
}
