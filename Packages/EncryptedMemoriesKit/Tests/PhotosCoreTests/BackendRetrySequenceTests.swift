import XCTest

@testable import PhotosCore

@MainActor
final class BackendRetrySequenceTests: XCTestCase {
    /// Records the steps of the retries and holds each shutdown of the earlier backend until the test releases it.
    @MainActor private final class Recorder {
        var events: [String] = []
        var holdsRetire = true
        private var retireGates: [CheckedContinuation<Void, Never>] = []

        var isRetiring: Bool { !retireGates.isEmpty }

        func retire() async {
            events.append("retire begins")
            if holdsRetire { await withCheckedContinuation { retireGates.append($0) } }
            events.append("retire ends")
        }

        /// Releases the shutdown that began first.
        func releaseFirstRetire() {
            guard !retireGates.isEmpty else { return }
            retireGates.removeFirst().resume()
        }

        /// Releases every held shutdown, so a test never waits for a retry that a defect left blocked.
        func releaseRetire() {
            retireGates.forEach { $0.resume() }
            retireGates = []
        }
    }

    /// Yields until `condition` holds, for at most five seconds, so a missing event fails instead of hanging.
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition(), "the condition did not become true", file: file, line: line)
    }

    /// The caller of a cancelled retry returns after the next retry started; it must not end that retry's place, or a
    /// later tap would start a third backend next to the second.
    func testTheCallerOfACancelledRetryLeavesTheNextRetryInPlace() async {
        let sequence = BackendRetrySequence()
        let recorder = Recorder()
        Task {
            await sequence.run(retire: { await recorder.retire() }, start: { recorder.events.append("first start") })
            recorder.events.append("first returns")
        }
        await waitUntil { recorder.isRetiring }
        sequence.cancel()
        Task {
            await sequence.run(retire: { await recorder.retire() }, start: { recorder.events.append("second start") })
            recorder.events.append("second returns")
        }
        await waitUntil { recorder.events.filter { $0 == "retire begins" }.count == 2 }
        let second = sequence.current

        // The first shutdown ends, and its caller returns, while the second retry still shuts down.
        recorder.releaseFirstRetire()
        await waitUntil { recorder.events.contains("first returns") }
        XCTAssertNotNil(second)
        XCTAssertEqual(sequence.current, second, "the second retry keeps its place")
        Task {
            await sequence.run(retire: { await recorder.retire() }, start: { recorder.events.append("third start") })
            recorder.events.append("third returns")
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(recorder.events.filter { $0 == "retire begins" }.count, 2, "a third tap joins the second retry")

        recorder.releaseRetire()
        await waitUntil { recorder.events.contains("second returns") && recorder.events.contains("third returns") }
        XCTAssertEqual(recorder.events.filter { $0.hasSuffix("start") }, ["second start"])
    }
}
