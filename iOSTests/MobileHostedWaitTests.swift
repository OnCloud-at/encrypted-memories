import Testing

/// A hosted runner can need minutes for a state that a free runner reaches at once, and the short deadlines of the
/// shared waits failed correct tests in the merge queue (#1723). A wait without its own timeout must outlast them.
@Suite struct MobileHostedWaitTests {
    /// Longer than the 5 s default that `yieldUntil` had before #1723.
    private static let lateState: Duration = .seconds(6)

    @Test func aPollWithoutItsOwnTimeoutWaitsForALateState() async throws {
        let late = ContinuousClock.now + Self.lateState
        #expect(try await pollUntil { ContinuousClock.now >= late }, "the wait ended before the state came")
    }

    @Test func aYieldingWaitWithoutItsOwnTimeoutWaitsForALateState() async {
        let late = ContinuousClock.now + Self.lateState
        #expect(await yieldUntil { ContinuousClock.now >= late }, "the wait ended before the state came")
    }

    @Test func aHostedTimeLimitOutlastsTwoWaitsAtTheSharedLimit() {
        #expect(TimeLimitTrait.hostedTimeLimit.timeLimit > hostedWaitLimit * 2)
    }
}
