import Foundation

/// How timeline and thumbnail work asks for admission in an iOS background window, in one place. The values suit
/// Proton's crypto v1.5. Crypto v2 and SDK 1.0 (end of 2026) make local crypto much cheaper; retune them here.
public enum LibraryBackgroundWorkTuning {
    /// Below backup (`.automatic`), so every backup item that waits takes the single heavy permit first.
    public static let intent: LibraryWorkIntent = .maintenance
    /// One timeline order pass decrypts the order data of every page it reads.
    public static let orderPassMemoryClass: LibraryWorkMemoryClass = .medium
    /// One crawl batch decodes a few thumbnails.
    public static let crawlBatchMemoryClass: LibraryWorkMemoryClass = .small

    /// How long one kind of work keeps a background window while other work is ready to run in it. The backup comes first
    /// in each round and keeps the longest turn, and a long first backup still leaves time for the rest.
    public static let backupTurn: Duration = .seconds(180)
    public static let otherTurn: Duration = .seconds(60)
    /// The system gives the short window about 30 seconds in total.
    public static let shortWindowTurn: Duration = .seconds(10)

    static func turn(of rank: BackgroundWorkRank, isShort: Bool) -> Duration {
        isShort ? shortWindowTurn : rank == .backup ? backupTurn : otherTurn
    }

    public static var orderPass: LibraryWorkRequest {
        LibraryWorkRequest(workload: .timelineOrderPass, intent: intent, memoryClass: orderPassMemoryClass)
    }

    public static var metadataRequest: LibraryWorkRequest {
        LibraryWorkRequest(workload: .libraryMetadata, intent: intent, memoryClass: .small)
    }

    public static var crawlBatch: LibraryWorkRequest {
        LibraryWorkRequest(workload: .thumbnailCrawl, intent: intent, memoryClass: crawlBatchMemoryClass)
    }
}

/// The coordinator's single heavy permit, held for one quantum of work in an iOS background window. Work in such a
/// window runs only under this permit and only while the scheduler gives its rank the window, so it never runs a heavy
/// step beside another workload, and a waiting backup item takes the permit first. Foreground work does not use it.
public final class LibraryBackgroundWindowPermit: Sendable {
    /// Why the work of a permit must stop.
    public enum Stop: Sendable, Equatable {
        case yielded(LibraryWorkYieldReason)
        /// The turn of the work ended, or the app returned to the foreground or was suspended.
        case windowEnded
    }

    public let lease: LibraryWorkLease
    private let rank: BackgroundWorkRank
    private let runtimeState: LibraryRuntimeState
    private let released: PermitSignal

    private init(
        lease: LibraryWorkLease, rank: BackgroundWorkRank, runtimeState: LibraryRuntimeState, released: PermitSignal
    ) {
        self.lease = lease
        self.rank = rank
        self.runtimeState = runtimeState
        self.released = released
    }

    deinit { released.fire() }

    private static func hasTurn(_ rank: BackgroundWorkRank, _ snapshot: LibraryRuntimeSnapshot) -> Bool {
        snapshot.executionOpportunity == .backgroundPermitted && snapshot.backgroundTurns.contains(rank)
    }

    /// Waits for the turn of `rank` and then for the permit while the app stays in the background. Nil in the foreground
    /// and while suspended, when the window ends before the coordinator admits the work, and when the caller is
    /// cancelled. The wait never polls: the coordinator admits waiters on its own runtime changes.
    public static func acquire(
        _ rank: BackgroundWorkRank, _ request: LibraryWorkRequest, coordinator: LibraryResourceCoordinator,
        runtimeState: LibraryRuntimeState
    ) async -> LibraryBackgroundWindowPermit? {
        guard runtimeState.snapshot().executionOpportunity == .backgroundPermitted else { return nil }
        let admission = PermitAdmission()
        let released = PermitSignal()
        let holder = Task {
            var isOver = false
            while !isOver, !Task.isCancelled {
                for await snapshot in runtimeState.updates() where hasTurn(rank, snapshot) { break }
                isOver =
                    (try? await coordinator.withHeavyPermit(request) { lease in
                        // The turn can end during the wait for the permit; the work then waits for its next turn.
                        guard hasTurn(rank, runtimeState.snapshot()) else { return false }
                        // An admission that comes after the wait ended gives the permit back at once.
                        if admission.admit(lease) { await released.wait() }
                        return true
                    }) ?? true
            }
            admission.end()
        }
        let window = Task {
            for await snapshot in runtimeState.updates() where snapshot.executionOpportunity != .backgroundPermitted {
                if admission.end() { holder.cancel() }
                return
            }
        }
        let lease = await withTaskCancellationHandler {
            await admission.result()
        } onCancel: {
            if admission.end() { holder.cancel() }
        }
        window.cancel()
        guard let lease else { return nil }
        return LibraryBackgroundWindowPermit(lease: lease, rank: rank, runtimeState: runtimeState, released: released)
    }

    /// Runs one short step of library work: under the permit while the app is in the background, directly otherwise.
    public static func step<Value: Sendable>(
        _ rank: BackgroundWorkRank, _ request: LibraryWorkRequest, coordinator: LibraryResourceCoordinator = .shared,
        runtimeState: LibraryRuntimeState = .shared, isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> Value
    ) async throws -> Value {
        while runtimeState.snapshot().executionOpportunity == .backgroundPermitted {
            if let permit = await acquire(rank, request, coordinator: coordinator, runtimeState: runtimeState) {
                defer { permit.release() }
                return try await operation()
            }
            // The wait also ends without a permit when the app returned to the foreground.
            try Task.checkCancellation()
        }
        return try await operation()
    }

    /// Waits until the work must stop: the lease yields, its turn ends, or the app leaves the background. Nil when the
    /// caller is cancelled.
    public func nextStop() async -> Stop? {
        let lease = self.lease
        let (rank, runtimeState) = (self.rank, self.runtimeState)
        return await withTaskGroup(of: Stop?.self) { group in
            group.addTask { await lease.nextYield().map(Stop.yielded) }
            group.addTask {
                for await snapshot in runtimeState.updates() where !Self.hasTurn(rank, snapshot) {
                    return .windowEnded
                }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// True when the work must stop now: the lease yields, its turn ended, or the app left the background. For a loop that
    /// checks at each step instead of waiting.
    public var mustStop: Bool {
        !lease.shouldContinue() || !Self.hasTurn(rank, runtimeState.snapshot())
    }

    /// Gives the permit back to the coordinator. Repeated calls are harmless.
    public func release() { released.fire() }
}

/// The admission of one wait for the permit: the lease once the coordinator admits it, or nil when the wait ended.
private final class PermitAdmission: @unchecked Sendable {
    private enum State {
        case waiting
        case admitted(LibraryWorkLease)
        case ended
    }

    private let lock = NSLock()
    private var state = State.waiting
    private var waiter: CheckedContinuation<LibraryWorkLease?, Never>?

    /// False when the wait already ended; the caller then gives the permit back.
    func admit(_ lease: LibraryWorkLease) -> Bool {
        let waiter = lock.withLock { () -> CheckedContinuation<LibraryWorkLease?, Never>?? in
            guard case .waiting = state else { return .none }
            state = .admitted(lease)
            defer { self.waiter = nil }
            return .some(self.waiter)
        }
        guard let waiter else { return false }
        waiter?.resume(returning: lease)
        return true
    }

    /// Ends a wait that has no lease yet. True when this call ended it.
    @discardableResult
    func end() -> Bool {
        let waiter = lock.withLock { () -> CheckedContinuation<LibraryWorkLease?, Never>?? in
            guard case .waiting = state else { return .none }
            state = .ended
            defer { self.waiter = nil }
            return .some(self.waiter)
        }
        guard let waiter else { return false }
        waiter?.resume(returning: nil)
        return true
    }

    func result() async -> LibraryWorkLease? {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> LibraryWorkLease?? in
                switch state {
                case .waiting:
                    waiter = continuation
                    return .none
                case .admitted(let lease): return .some(lease)
                case .ended: return .some(nil)
                }
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// Fires once; waiters before and after the firing return.
private final class PermitSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            fired = true
            defer { waiters = [] }
            return waiters
        }
        resumed.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                if fired { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }
}
