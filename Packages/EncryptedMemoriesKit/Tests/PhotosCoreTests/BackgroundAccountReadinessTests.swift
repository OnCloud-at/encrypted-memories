import Foundation
import Testing

@testable import PhotosCore

/// When a background window ends before its account is ready, and when it keeps waiting.
@Suite @MainActor struct BackgroundAccountReadinessTests {
    private final class Service: Sendable {}

    private final class Rereads {
        var count = 0
    }

    private static func reason(_ wait: BackgroundAccountWait<Service>) -> BackgroundWindowOutcome? {
        guard case .cannotRun(let reason) = wait else { return nil }
        return reason
    }

    private static func service(_ wait: BackgroundAccountWait<Service>) -> Service? {
        guard case .ready(let service) = wait else { return nil }
        return service
    }

    @Test func aReadThatFoundNoSignInEndsTheWindowAtOnceWithNoAccount() async {
        let readiness = BackgroundAccountReadiness(grace: {})
        let reference = WeakAsyncReference<Service>()
        readiness.record(.absent)
        let wait = await readiness.wait(for: reference, timeout: .seconds(2))
        #expect(Self.reason(wait) == .noAccount)
    }

    /// The process read the sign-in before the first unlock since the restart. The phone was unlocked once since then,
    /// so the night window must not end on that old result.
    @Test func aProcessThatReadBeforeTheFirstUnlockRunsItsWindowAfterTheUnlock() async {
        let readiness = BackgroundAccountReadiness(grace: {})
        let reference = WeakAsyncReference<Service>()
        let service = Service()
        let rereads = Rereads()
        readiness.record(.unreadable)
        readiness.installReread {
            rereads.count += 1
            readiness.record(.readable)
            reference.value = service
        }
        let wait = await readiness.wait(for: reference, timeout: .seconds(2))
        #expect(Self.service(wait) === service)
        #expect(Self.reason(wait) == nil)
        #expect(rereads.count == 1)
    }

    @Test func aWindowBeforeAnyReadKeepsWaitingForTheService() async {
        let readiness = BackgroundAccountReadiness(grace: {})
        let reference = WeakAsyncReference<Service>()
        let service = Service()
        let window = Task { await readiness.wait(for: reference, timeout: .seconds(30)) }
        await Task.yield()
        readiness.record(.readable)
        reference.value = service
        let wait = await window.value
        #expect(Self.service(wait) === service)
    }

    @Test func aWindowWithoutItsServiceRecordsWhyAndAnExpiryDecidesFirst() {
        let locked = BackgroundAccountWait<Service>.cannotRun(.endedAtOnceLocked)
        let noAccount = BackgroundAccountWait<Service>.cannotRun(.noAccount)
        let late = BackgroundAccountWait<Service>.notReady
        #expect(locked.outcomeWithoutService(didExpire: false) == .endedAtOnceLocked)
        #expect(noAccount.outcomeWithoutService(didExpire: false) == .noAccount)
        #expect(late.outcomeWithoutService(didExpire: false) == .failed)
        #expect(locked.outcomeWithoutService(didExpire: true) == .expired)
        #expect(noAccount.outcomeWithoutService(didExpire: true) == .expired)
        #expect(late.outcomeWithoutService(didExpire: true) == .expired)
        #expect(!BackgroundWindowOutcome.endedAtOnceLocked.reportsSuccess, "the OS hears failure, as before")
        #expect(!BackgroundWindowOutcome.noAccount.reportsSuccess)
    }

    @Test func aPassThatWaitedForTheNetworkUntilTheWindowEndedRecordsNoNetwork() {
        let after = BackgroundWindowOutcome.afterWork(didExpire:didComplete:waitedForNetwork:)
        #expect(after(true, false, true) == .noNetwork, "the window expired while its pass waited for the path")
        #expect(after(false, true, true) == .noNetwork)
        #expect(after(true, false, false) == .expired)
        #expect(after(false, true, false) == .ran)
        #expect(BackgroundWindowOutcome.noNetwork.afterTheEndWait(didExpire: true) == .noNetwork)
        #expect(!BackgroundWindowOutcome.noNetwork.reportsSuccess, "the OS hears failure, as for the expiry before")
    }
}
