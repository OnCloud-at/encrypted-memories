import Foundation

/// The one place that carries a request over a short loss or change of the network, such as Wi-Fi to Ethernet.
///
/// It reads `LibraryRuntimeState`, the state that the platform's path monitor feeds. It only delays a request and
/// never refuses one: after the wait the request runs and fails as it does without this type. A device that was
/// offline from the start lost no connection, so nothing waits there.
public struct ConnectionLossWait: Sendable {
    package enum WriteFailure: Error { case neverStarted(any Error) }

    public static let shared = ConnectionLossWait(state: .shared)

    public struct RestorationToken: Equatable, Sendable {
        fileprivate let session: UInt64
        fileprivate let returns: UInt64
    }

    /// One failure as published by a viewer. Reads sharing a restoration counter still have distinct failures.
    public struct PublishedFailure: Equatable, Sendable {
        public let uid: PhotoUID
        public let after: RestorationToken
        private let publication = UUID()

        public init?(uid: PhotoUID, after: RestorationToken?) {
            guard let after else { return nil }
            self.uid = uid
            self.after = after
        }

        public init?(uid: PhotoUID, after token: RestorationToken?, error: any Error, source: (any Sendable)?) {
            guard let token, ConnectionLossWait.readFailureCause(error, source: source) == .network else { return nil }
            self.init(uid: uid, after: token)
        }

        @MainActor public func retry(ifStillShown current: Self?, action: () -> Void) {
            guard self == current else { return }
            action()
        }
    }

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

    /// Captured before a visible remote read so even a return before its error is handled can wake it.
    public func restorationToken(for uid: PhotoUID) -> RestorationToken? {
        guard !uid.isLocalPending else { return nil }
        let snapshot = state.snapshot()
        return RestorationToken(session: snapshot.generation, returns: snapshot.restoredConnections)
    }

    public func isOfflineOrRestored(since token: RestorationToken) -> Bool {
        let snapshot = state.snapshot()
        return snapshot.generation == token.session
            && (snapshot.network.isOffline || snapshot.restoredConnections != token.returns)
    }

    /// Publishes an interruption only when the network changed since the attached video was prepared.
    public func playbackFailure(for uid: PhotoUID, after token: RestorationToken?) -> PublishedFailure? {
        guard let token, isOfflineOrRestored(since: token) else { return nil }
        return PublishedFailure(uid: uid, after: token)
    }

    /// Waits for a return since a failed visible read began. The owner cancels the wait when the read is no longer shown.
    public func waitForRestoration(after token: RestorationToken) async -> Bool {
        for await snapshot in state.updates() {
            guard !Task.isCancelled, snapshot.generation == token.session else { return false }
            if snapshot.network.isDetermined, snapshot.network.isReachable,
                snapshot.restoredConnections != token.returns
            {
                return true
            }
        }
        return false
    }

    /// The evidence a visible read already has, including a transport cause recognized by its repository.
    public static func readFailureCause(_ error: any Error, source: (any Sendable)? = nil) -> FailureCause? {
        if FailureCancellation.isCancellation(error) { return .cancelled }
        if isConnectionFailure(error) { return .network }
        if error is any LibraryChangeTerminalError { return .permission }
        return (error as? any FailureClassifiable)?.failureCause
            ?? (source as? any ReadFailureReporting)?.transportReadFailureCause(for: error)
    }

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
