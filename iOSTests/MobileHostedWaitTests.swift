import Testing

/// A hosted runner can need minutes for a state that a free runner reaches at once (#1723). A Swift Testing test that
/// waits with `hostedWaitLimit` must not reach its own time limit first.
@Suite struct MobileHostedWaitTests {
    @Test func aHostedTimeLimitOutlastsTwoWaitsAtTheSharedLimit() {
        #expect(TimeLimitTrait.hostedTimeLimit.timeLimit > hostedWaitLimit * 2)
    }
}
