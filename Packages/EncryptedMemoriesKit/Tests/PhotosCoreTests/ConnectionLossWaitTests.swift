import Foundation
import Testing

@testable import PhotosCore

@Suite struct ConnectionLossWaitTests {
    /// A network whose state, clock and waits the test controls.
    private final class Network: @unchecked Sendable {
        private let lock = NSLock()
        private var uptime: UInt64 = 0
        private(set) var waits: [Duration] = []
        /// Runs when a wait begins. The wait then lasts until its task is cancelled, unless it returns true.
        var onWait: @Sendable (Duration) -> Bool = { _ in false }
        private(set) lazy var state = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(network: .undetermined),
            uptimeNanoseconds: { [unowned self] in lock.withLock { uptime } })
        private(set) lazy var wait = ConnectionLossWait(state: state) { [unowned self] limit in
            lock.withLock { waits.append(limit) }
            if onWait(limit) { return }
            // The stream never yields, so only the cancellation ends it.
            for await _ in AsyncStream<Void>.makeStream().stream {}
            throw CancellationError()
        }

        func reach(_ isReachable: Bool) { state.update { $0.network = LibraryNetworkState(isReachable: isReachable) } }
        func advance(_ seconds: UInt64) { lock.withLock { uptime += seconds * 1_000_000_000 } }
    }

    /// Wi-Fi to Ethernet: the connection breaks, the resend finds no network, and only then the system reports the
    /// loss. The request waits for the network and succeeds.
    @Test func aReadSurvivesALossThatTheSystemReportsAfterTheFirstFailures() async throws {
        let network = Network()
        network.reach(true)
        network.onWait = { [unowned network] limit in
            network.reach(limit != ConnectionLossWait.lossReportDelay)
            return false
        }
        var failures: [URLError.Code] = [.networkConnectionLost, .notConnectedToInternet, .cannotFindHost]

        let answer = try await network.wait.read { () throws -> Int in
            if !failures.isEmpty { throw URLError(failures.removeFirst()) }
            return 1
        }

        #expect(answer == 1)
        #expect(network.waits == [ConnectionLossWait.lossReportDelay, ConnectionLossWait.limit])
    }

    @Test func theWaitEndsAtItsLimitAndADeviceThatStartsOfflineNeverWaits() async throws {
        let network = Network()
        // Every wait ends at once, so a wait too many fails the test and does not hang it.
        network.onWait = { _ in true }
        network.reach(false)
        await #expect(throws: URLError.self) {
            try await network.wait.read { throw URLError(.notConnectedToInternet) }
        }
        #expect(network.waits == [], "no connection was lost")

        network.reach(true)
        network.reach(false)
        network.advance(5)
        network.onWait = { [unowned network] _ in
            network.advance(15)
            return true
        }
        #expect(try await network.wait.untilConnected() == false)
        #expect(try await network.wait.untilConnected() == false, "one loss is waited out once")
        #expect(network.waits == [.seconds(15)], "the limit counts from the loss")

        network.reach(true)
        network.reach(false)
        network.onWait = { _ in false }
        let waiting = Task { try await network.wait.untilConnected() }
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }
}
