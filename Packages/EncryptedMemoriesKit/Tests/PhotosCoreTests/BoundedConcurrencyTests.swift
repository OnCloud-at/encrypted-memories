import Foundation
import SQLiteTestSupport
import Testing

@testable import PhotosCore

@Suite("Bounded concurrency")
struct BoundedConcurrencyTests {
    @Test func answersKeepTheItemOrderWhateverOrderTheItemsEnd() async throws {
        let items = Array(0..<24)
        let values = try await BoundedConcurrency.throwingMap(items, limit: 4) { item in
            try await Task.sleep(for: .microseconds(Int.random(in: 0...3_000)))
            return item * 10
        }
        #expect(values == items.map { $0 * 10 })
        let mapped = await BoundedConcurrency.map(items, limit: 4) { item in
            try? await Task.sleep(for: .microseconds(Int.random(in: 0...3_000)))
            return item + 1
        }
        #expect(mapped == items.map { $0 + 1 })
    }

    @Test func runsAtMostTheLimitAtOnceAndUsesTheWholeLimit() async {
        let probe = ConcurrencyProbe()
        _ = await BoundedConcurrency.map(Array(0..<20), limit: 3) { _ in
            probe.enter()
            try? await Task.sleep(for: .milliseconds(2))
            probe.leave()
        }
        #expect(probe.maximum == 3)
        #expect(probe.entered == 20)
    }

    @Test func reportsEachEndedItemInOrder() async {
        let reports = ConcurrencyProbe()
        let report: @Sendable (Int) async -> Void = { reports.record($0) }
        _ = await BoundedConcurrency.map(Array(0..<7), limit: 2, progress: report) { $0 }
        #expect(reports.recorded == Array(1...7))
    }

    /// The first load ends only after the third one started, so the loads run ahead. The values still arrive in order,
    /// and never more than the limit are loading or waiting. A failure or a cancellation leaves no load behind.
    @Test(.timeLimit(.minutes(1))) func loadsAheadInOrderWithinTheLimit() async throws {
        for ending in ["none", "failure", "cancellation"] {
            let probe = ConcurrencyProbe()
            let (firstWindowStarted, firstWindow) = AsyncStream.makeStream(of: Void.self)
            let run = Task {
                try await BoundedConcurrency.forEachInOrder(Array(0..<8), limit: 3) { item in
                    if probe.enter() == 3 { firstWindow.finish() }
                    if item == 0 { for await _ in firstWindowStarted {} }
                    if item == 4, ending == "failure" { throw URLError(.badServerResponse) }
                    return item * 10
                } consume: { item, value in
                    probe.record(value)
                    probe.leave()
                    if item == 3, ending == "cancellation" { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            let result = await run.result
            #expect(probe.maximum == 3)
            switch ending {
            case "failure":
                #expect(throws: URLError.self) { try result.get() }
                #expect((5...7).contains(probe.entered))
            case "cancellation":
                #expect(throws: CancellationError.self) { try result.get() }
                #expect(probe.entered == 6)
            default:
                #expect(throws: Never.self) { try result.get() }
                #expect(probe.entered == 8)
            }
            #expect(probe.recorded == Array(0..<(ending == "none" ? 8 : 4)).map { $0 * 10 })
        }
    }

    @Test func noItemsCallNothing() async throws {
        let probe = ConcurrencyProbe()
        let mapped = await BoundedConcurrency.map([Int](), limit: 4) { item in
            probe.enter()
            return item
        }
        let thrown = try await BoundedConcurrency.throwingMap([Int](), limit: 4) { item in
            probe.enter()
            return item
        }
        #expect(mapped.isEmpty)
        #expect(thrown.isEmpty)
        #expect(probe.entered == 0)
    }

    @Test func aFailedPrefetchStopsNewLoadsBeforeItsTurn() async throws {
        let run = BoundedRun<Int>(loadsInOrder: true)
        #expect(run.start(0) { 0 })
        #expect(run.start(1) { throw URLError(.badServerResponse) })
        let failed = await run.settle(1)
        #expect(throws: URLError(.badServerResponse)) { try failed.get() }

        let started = run.start(2) { 2 }
        #expect(!started)
        if started { _ = await run.settle(2) }
        let first = await run.settle(0)
        #expect(try first.get() == 0)
        run.finish()
    }

    @Test(.timeLimit(.minutes(1))) func aFailedPrefetchCancelsOnlyLaterLoads() async throws {
        let run = BoundedRun<Int>(loadsInOrder: true)
        let laterStarted = AsyncTestSignal()
        let finishLoads = AsyncTestSignal()
        #expect(
            run.start(0) {
                await finishLoads.wait()
                try Task.checkCancellation()
                return 0
            })
        #expect(
            run.start(1) {
                await laterStarted.wait()
                throw URLError(.badServerResponse)
            })
        #expect(
            run.start(2) {
                laterStarted.fire()
                await finishLoads.wait()
                try Task.checkCancellation()
                return 2
            })

        let failed = await run.settle(1)
        finishLoads.fire()
        let earlier = await run.settle(0)
        let later = await run.settle(2)
        run.finish()

        #expect(throws: URLError(.badServerResponse)) { try failed.get() }
        #expect(try earlier.get() == 0)
        #expect(throws: CancellationError.self) { try later.get() }
    }
}

/// Counts the items that run at once, and records values in the order they arrive.
private final class ConcurrencyProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _active = 0
    private var _maximum = 0
    private var _entered = 0
    private var _recorded: [Int] = []

    var active: Int { lock.withLock { _active } }
    var maximum: Int { lock.withLock { _maximum } }
    var entered: Int { lock.withLock { _entered } }
    var recorded: [Int] { lock.withLock { _recorded } }

    @discardableResult
    func enter() -> Int {
        lock.withLock {
            _active += 1
            _entered += 1
            _maximum = max(_maximum, _active)
            return _entered
        }
    }

    func leave() { lock.withLock { _active -= 1 } }

    func record(_ value: Int) { lock.withLock { _recorded.append(value) } }
}
