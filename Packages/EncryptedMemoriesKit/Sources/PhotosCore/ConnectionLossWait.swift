import Foundation

/// The one place that carries a request over a short loss or change of the network, such as Wi-Fi to Ethernet.
///
/// It reads `LibraryRuntimeState`, the state that the platform's path monitor feeds. It only delays a request and
/// never refuses one: after the wait the request runs and fails as it does without this type. A device that was
/// offline from the start lost no connection, so nothing waits there.
public struct ConnectionLossWait: Sendable {
    package enum WriteFailure: Error { case neverStarted(any Error) }

    public static let shared = ConnectionLossWait(state: .shared)

    /// How long requests wait for the network, counted once from the loss.
    public static let limit: Duration = .seconds(20)
    /// The path monitor can report a loss after the first requests failed.
    static let lossReportDelay: Duration = .seconds(2)
    /// The resends of one request while the network state does not change, and once more after a loss that ended.
    static let maximumResends = 2

    private let state: LibraryRuntimeState
    private let sleep: @Sendable (Duration) async throws -> Void

    public init(
        state: LibraryRuntimeState,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.state = state
        self.sleep = sleep
    }

    /// The network went away less than `limit` ago.
    public var isWaiting: Bool { remaining > .zero }

    private var remaining: Duration { state.connectionLossAge().map { Self.limit - $0 } ?? .zero }

    /// Waits for the network while `isWaiting`. True when the loss ended.
    @discardableResult
    public func untilConnected() async throws -> Bool {
        let remaining = remaining
        guard remaining > .zero else { return false }
        return try await reaches(isReachable: true, within: remaining)
    }

    /// Runs `operation`, a request that changes nothing at the server, and again after a connection failure.
    public func read<Value: Sendable>(
        isolation: isolated (any Actor)? = #isolation, _ operation: () async throws -> Value
    ) async throws -> Value {
        try await run(operation, canRepeat: { _ in true })
    }

    /// Runs `operation`, and again after a connection failure while `canRepeat` holds. It may hold only for a request
    /// that the server can receive twice, or that provably never left the device.
    public func run<Value: Sendable>(
        isolation: isolated (any Actor)? = #isolation, _ operation: () async throws -> Value,
        canRepeat: (any Error) -> Bool
    ) async throws -> Value {
        var resends = 0
        var lossEnded = false
        while true {
            do {
                return try await operation()
            } catch {
                // Before the first path arrives, nothing says whether a failure is short.
                guard Self.isConnectionFailure(error), resends < Self.maximumResends,
                    state.snapshot().network.isDetermined, canRepeat(error)
                else { throw error }
                if resends > 0, state.snapshot().network.isReachable {
                    _ = try await reaches(isReachable: false, within: Self.lossReportDelay)
                }
                resends += 1
                if try await untilConnected(), !lossEnded {
                    lossEnded = true
                    resends = 0
                }
                guard state.snapshot().network.isReachable else { throw error }
            }
        }
    }

    /// The connection broke, or none could be made. A timeout is not one: the request can still run at the server.
    public static func isConnectionFailure(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == NSURLErrorDomain
            && [
                NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost,
                NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost,
            ].contains(error.code)
    }

    private func reaches(isReachable: Bool, within limit: Duration) async throws -> Bool {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await snapshot in state.updates() where snapshot.network.isReachable == isReachable { return true }
                return false
            }
            group.addTask {
                try await sleep(limit)
                return false
            }
            defer { group.cancelAll() }
            let reached = try await group.next() ?? false
            try Task.checkCancellation()
            return reached
        }
    }
}
