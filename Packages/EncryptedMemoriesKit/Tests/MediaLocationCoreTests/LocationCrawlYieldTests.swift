import Foundation
import PhotosCore
import Testing

@testable import MediaLocationCore

@Suite struct LocationCrawlYieldTests {
    @Test func theWaitWhileYieldingDoublesFromTheBaseUpToEightTimesTheBase() {
        var wait = LocationCrawlYieldWait(base: .milliseconds(500))
        let waits = (0..<6).map { _ in wait.next() }
        #expect(waits == [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(4), .seconds(4)])
    }

    fileprivate struct Case: Sendable {
        var thermalLevel: LibraryThermalLevel = .nominal
        var isLowPowerMode = false
        var hasUserTransfer = false
        var visibleDemand = false
        var hostPauses = false
        var yields: Bool
        var isThrottled = false
    }

    // The shared rule decides which signal counts; this checks that the crawl hands it the live state.
    @Test(
        arguments: [
            Case(yields: false),
            Case(thermalLevel: .serious, yields: false, isThrottled: true),
            Case(thermalLevel: .critical, yields: true),
            Case(visibleDemand: true, yields: true),
            Case(hostPauses: true, yields: true),
            Case(isLowPowerMode: true, hasUserTransfer: true, yields: false),
        ])
    fileprivate func theCrawlFollowsTheSharedRuleWithTheLiveStateAndAPausingHost(_ scenario: Case) async {
        let state = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(
                thermalLevel: scenario.thermalLevel, isLowPowerMode: scenario.isLowPowerMode,
                activeUserTransferCount: scenario.hasUserTransfer ? 1 : 0))
        let policy = LocationCrawlYield(
            runtimeState: state, yieldsAlways: { scenario.hostPauses }, visibleDemand: { scenario.visibleDemand })
        #expect(await policy.yields() == scenario.yields)
        #expect(await policy.isThrottled() == scenario.isThrottled)
    }

    @Test(arguments: [
        (hot: true, demand: false, host: false, canEnd: true),
        (hot: true, demand: true, host: false, canEnd: false),
        (hot: true, demand: false, host: true, canEnd: false),
        (hot: false, demand: true, host: false, canEnd: false),
    ])
    func onlyAWaitThatTheDeviceStateEndsMayBeLong(scenario: (hot: Bool, demand: Bool, host: Bool, canEnd: Bool)) async {
        let state = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(thermalLevel: scenario.hot ? .critical : .nominal))
        let policy = LocationCrawlYield(
            runtimeState: state, yieldsAlways: { scenario.host }, visibleDemand: { scenario.demand })
        #expect(await policy.yields())
        #expect(await policy.stateCanEndTheWait() == scenario.canEnd)
    }

    @Test func theHeatCheckBetweenTwoPhotosDoesNotAskForTheGridsDemand() async {
        let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .serious))
        let policy = LocationCrawlYield(
            runtimeState: state, yieldsAlways: { false },
            visibleDemand: {
                Issue.record("the heat check must not ask for the grid's demand")
                return false
            })
        #expect(await policy.isThrottled())
    }

    @Test(.timeLimit(.minutes(1)))
    func theWaitEndsWhenTheDeviceStateChangesAndNotOnItsTimer() async throws {
        let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical))
        let (stream, updates) = AsyncStream<LibraryRuntimeSnapshot>.makeStream()
        let (subscribed, subscription) = AsyncStream<Void>.makeStream()
        let (checked, check) = AsyncStream<Void>.makeStream()
        let policy = LocationCrawlYield(
            runtimeState: state, yieldsAlways: { false },
            visibleDemand: {
                check.yield()
                return false
            }, sleep: Self.neverEnds,
            updates: {
                subscription.yield()
                return stream
            })
        let wait = Task { try await policy.waitForChange(upTo: .seconds(4)) }
        for await _ in subscribed { break }

        // The state of the subscription: the device is still hot, so the wait goes on.
        updates.yield(state.snapshot())
        for await _ in checked { break }
        // The device cooled down: the next state ends the wait.
        state.update { $0.thermalLevel = .nominal }
        updates.yield(state.snapshot())
        // The time limit cancels this test; the cancellation reaches the wait, so a wait that never ends fails the test.
        try await withTaskCancellationHandler {
            try await wait.value
        } onCancel: {
            wait.cancel()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func aStateThatNoLongerYieldsEndsTheWaitAtOnce() async throws {
        let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .nominal))
        let (stream, updates) = AsyncStream<LibraryRuntimeSnapshot>.makeStream()
        let policy = LocationCrawlYield(
            runtimeState: state, yieldsAlways: { false }, visibleDemand: { false }, sleep: Self.neverEnds,
            updates: { stream })
        // The device cooled down between the last check and the subscription: its first snapshot already says so.
        updates.yield(state.snapshot())
        try await policy.waitForChange(upTo: .seconds(4))
    }

    @Test(.timeLimit(.minutes(1)))
    func theWaitEndsOnItsTimerWhileNothingChanges() async throws {
        let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(thermalLevel: .critical))
        let policy = LocationCrawlYield(
            runtimeState: state, yieldsAlways: { false }, visibleDemand: { false }, sleep: { _ in })
        try await policy.waitForChange(upTo: .seconds(4))
    }

    /// A sleep that only ends when its task is cancelled, so a test waits for the event and never for a clock.
    private static let neverEnds: @Sendable (Duration) async throws -> Void = { _ in
        let (stream, _) = AsyncStream<Void>.makeStream()
        for await _ in stream {}
        try Task.checkCancellation()
    }
}
