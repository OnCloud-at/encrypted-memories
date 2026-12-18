import Foundation
import SQLiteTestSupport

extension AsyncTestSignal {
    /// False when the event did not happen within the hang limit.
    func happens() async -> Bool { await wait(limit: Self.hangLimit) }
}

/// Checks `condition` on the main actor until it holds. The limit only ends a hung test.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + AsyncTestSignal.hangLimit
    // The pause between checks is a poll interval, not a limit: it keeps the wait from holding a core.
    while !condition() && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    return condition()
}
