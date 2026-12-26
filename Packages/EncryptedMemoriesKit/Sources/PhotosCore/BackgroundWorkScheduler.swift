import Foundation

/// The kinds of work that use a background window, in the order in which every window offers its time.
public enum BackgroundWorkRank: String, CaseIterable, Sendable, BackgroundLogName {
    case backup
    case timeline
    case thumbnails
    case searchIndex
    case places
    case suggestions
    case widget

    fileprivate var order: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

/// Work that can use a background window. It owns its progress and saves it itself: `run` can be cancelled at any time,
/// stops at its next saved boundary and continues in a later window.
@MainActor
public struct BackgroundWorkUnit {
    public enum State: Sendable {
        /// The work is off, nothing is known to be left, or it does not use windows of this kind.
        case idle
        /// Work is left, but the state of the device does not let it run now.
        case blocked
        case ready
    }

    public enum End: Sendable {
        case finished
        /// Work is left that could not run, for another reason than the state of the device.
        case deferred
    }

    let rank: BackgroundWorkRank
    /// The work reads the photo library, so it waits until the library of the account is loaded.
    let needsLibrary: Bool
    /// The windows that this work asks the OS for, each with its earliest begin; `.distantPast` for as soon as possible.
    /// Work that is off asks for none.
    let requests: @MainActor () -> [BackgroundWindowKind: Date]
    let state: @MainActor (BackgroundWindowKind) -> State
    /// Works until nothing is left, until the device state stops it, or until the task is cancelled.
    let run: @MainActor (BackgroundWindowKind) async -> End
    /// Lets `run` return at its next boundary, because other work waits for the window. False: `run` is cancelled.
    let endTurn: @MainActor (BackgroundWindowKind) -> Bool

    public init(
        _ rank: BackgroundWorkRank, needsLibrary: Bool = true,
        requests: @escaping @MainActor () -> [BackgroundWindowKind: Date] = { [:] },
        state: @escaping @MainActor (BackgroundWindowKind) -> State,
        run: @escaping @MainActor (BackgroundWindowKind) async -> End,
        endTurn: @escaping @MainActor (BackgroundWindowKind) -> Bool = { _ in false }
    ) {
        self.rank = rank
        self.needsLibrary = needsLibrary
        self.requests = requests
        self.state = state
        self.run = run
        self.endTurn = endTurn
    }

    func isReady(in kind: BackgroundWindowKind) -> Bool { state(kind) == .ready }
}

/// The OS scheduler that delivers the windows, as iOS has one. macOS runs its windows on a timer and requests none.
@MainActor
public protocol BackgroundWindowRequesting: AnyObject, Sendable {
    /// Replaces the pending request of this kind.
    func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?)
    func cancel(_ kind: BackgroundWindowKind)
    /// The kinds with a pending request; nil when the OS does not answer in time.
    func pendingKinds() async -> Set<BackgroundWindowKind>?
    /// Returns, bounded, when the submitted requests reached the OS.
    func submissionsEnded() async
}

/// Gives the time of every background window to the work of the account, by rank. Work that cannot run now does not
/// hold the next one back; when it can run again, the lower work stops at its boundary and gives the window back.
/// Work that used its turn (`LibraryBackgroundWorkTuning`) while other work is ready waits for the next round, which
/// starts with the backup again. The scheduler gives one unit of a window the turn at a time.
/// The scheduler stores nothing: each unit knows from its own saved state what is left.
@MainActor
public final class BackgroundWorkScheduler {
    public static let shared = BackgroundWorkScheduler()
    /// The earliest begin of the next window that no work asked to start at a certain time, counted from its request.
    public static let nextWindowDelay: TimeInterval = 15 * 60
    /// The windows that the scheduler requests. A continued task starts only with the person's tap.
    public static let requestedKinds: [BackgroundWindowKind] = [.photoBackup, .smartSearch, .libraryRefresh]
    /// How long an expired window waits for its work to stop before it tells the OS that it ended. The OS suspends or
    /// ends an app that does not answer the expiry soon.
    public static let expiryLimit: Duration = .seconds(2)

    private final class Account: Sendable {
        let units: [BackgroundWorkUnit]
        let libraryLoaded: @MainActor () async -> Void
        init(units: [BackgroundWorkUnit], libraryLoaded: @escaping @MainActor () async -> Void) {
            self.units = units
            self.libraryLoaded = libraryLoaded
        }
    }

    /// Windows that are open together share a running unit. Only the backup does a small step of its own in a short one.
    private struct RunKey: Hashable {
        let rank: BackgroundWorkRank
        let isShort: Bool

        init(_ rank: BackgroundWorkRank, in kind: BackgroundWindowKind) {
            self.rank = rank
            isShort = rank == .backup && kind == .libraryRefresh
        }
    }

    /// The running work of one unit. It stops when its last window leaves.
    private final class SharedRun {
        let work: Task<BackgroundWorkUnit.End, Never>
        var windows = 0
        var turn: Task<Void, Never>?
        var isTurnOver = false

        init(_ work: Task<BackgroundWorkUnit.End, Never>) { self.work = work }
    }

    /// The OS scheduler; nil on macOS.
    public weak var requester: (any BackgroundWindowRequesting)?

    private let runtimeState: LibraryRuntimeState
    private let readiness: BackgroundAccountReadiness
    private let launch: BackgroundLaunchAccountStart
    private let ledger: BackgroundWindowLedger
    private let log: BackgroundWorkLog
    private let expiryDeadline: @Sendable () async -> Void
    private let turnEnd: @Sendable (Duration) async -> Void
    private let accountReference = WeakAsyncReference<Account>()
    private var account: Account?
    private var windows: [UUID: Task<Void, Never>] = [:]
    private var running: [RunKey: SharedRun] = [:]
    private var isStopped = false

    public init(
        runtimeState: LibraryRuntimeState = .shared, readiness: BackgroundAccountReadiness = .shared,
        launch: BackgroundLaunchAccountStart = .shared, ledger: BackgroundWindowLedger = .shared,
        log: BackgroundWorkLog = .system,
        expiryDeadline: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: BackgroundWorkScheduler.expiryLimit)
        },
        turnEnd: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.runtimeState = runtimeState
        self.readiness = readiness
        self.launch = launch
        self.ledger = ledger
        self.log = log
        self.expiryDeadline = expiryDeadline
        self.turnEnd = turnEnd
    }

    // MARK: - Account

    /// The account's services are ready; windows that wait for them start their work. `libraryLoaded` returns when the
    /// first load of the photo library ended. A launch without a scene has no library yet: work that reads it would find
    /// nothing, and the window would end before the library could load.
    public func accountStarted(
        _ units: [BackgroundWorkUnit], libraryLoaded: @escaping @MainActor () async -> Void = {}
    ) {
        isStopped = false
        let account = Account(units: units.sorted { $0.rank.order < $1.rank.order }, libraryLoaded: libraryLoaded)
        self.account = account
        accountReference.value = account
        Task { await requestMissingWindows() }
    }

    /// The account closes or its local data is about to go: no window may start its work, and none is requested.
    public func stop() {
        isStopped = true
        account = nil
        accountReference.value = nil
        for window in windows.values { window.cancel() }
        // The next account never joins the work of this one.
        for run in running.values { run.work.cancel() }
        running = [:]
        publishTurns()
        for kind in Self.requestedKinds { requester?.cancel(kind) }
    }

    // MARK: - Requests

    /// Replaces the pending requests with the ones that the work needs now. Call it when the app enters the background.
    public func requestWindows() {
        let wanted = requests()
        for kind in Self.requestedKinds {
            // Nobody needs this window any more, for example after the person turned the backup off.
            if let date = wanted[kind] { submit(kind, date) } else { requester?.cancel(kind) }
        }
    }

    /// Requests the windows that have no pending request, so that a window never moves the next one of another kind.
    private func requestMissingWindows() async {
        guard requester != nil else { return }
        let pending = await requester?.pendingKinds() ?? []
        for (kind, date) in requests() where !pending.contains(kind) { submit(kind, date) }
    }

    private func requests() -> [BackgroundWindowKind: Date] {
        (account?.units ?? []).reduce(into: [:]) { all, unit in all.merge(unit.requests(), uniquingKeysWith: min) }
    }

    private func submit(_ kind: BackgroundWindowKind, _ date: Date) {
        guard !isStopped, !BackupLocalDataPurge.isPurgePending() else { return }
        requester?.submit(kind, earliestBegin: date > Date() ? date : nil)
    }

    // MARK: - Windows

    /// Runs a window that the OS delivered. `complete` tells the OS once that the window ended. Call the returned
    /// closure when the OS expires the window; it can run on any thread.
    public func open(
        _ kind: BackgroundWindowKind, complete: @escaping (Bool) -> Void
    ) -> @Sendable () -> Void {
        // The OS consumed the request of this window. A new one is pending before anything can expire or fail.
        submit(kind, kind == .photoBackup ? .distantPast : Date(timeIntervalSinceNow: Self.nextWindowDelay))
        let completion = BackgroundWindowCompletion(kind: kind, ledger: ledger, complete: complete)
        let id = UUID()
        let work = Task {
            let outcome = await run(kind, didExpire: { completion.didExpire })
            windows[id] = nil
            if !completion.didExpire { await renewRequests(after: kind) }
            await completion.finish(after: { [weak self] in await self?.requester?.submissionsEnded() }) {
                (outcome.afterTheEndWait(didExpire: completion.didExpire), nil)
            }
        }
        windows[id] = work
        return { [log, expiryDeadline] in
            log.expirationReceived(kind)
            completion.markExpired()
            work.cancel()
            Task {
                await completion.finish(.expired) {
                    _ = await BackgroundTaskRequestSubmitter.answer(of: { await work.value }, deadline: expiryDeadline)
                }
            }
        }
    }

    private func renewRequests(after kind: BackgroundWindowKind) async {
        guard account != nil else { return }
        if let next = requests()[kind] { submit(kind, next) } else { requester?.cancel(kind) }
        await requestMissingWindows()
    }

    /// Waits for the account and offers the window's time to each unit by rank, until no unit can run or the window is
    /// cancelled.
    @discardableResult
    public func run(
        _ kind: BackgroundWindowKind, didExpire: @Sendable () -> Bool = { false }
    ) async -> BackgroundWindowOutcome {
        // The short window does nothing in Low Power Mode, so it does not start the account either.
        if kind == .libraryRefresh, runtimeState.snapshot().isLowPowerMode { return .notNeeded }
        let waitStart = ContinuousClock.now
        launch.ensureStarted(unlessCancelled: Task.isCancelled)
        // The OS gives a short window up to 30 seconds in total.
        let wait = await readiness.wait(
            for: accountReference, timeout: kind == .libraryRefresh ? .seconds(15) : .seconds(30))
        log.accountWait(kind, wait, waited: .now - waitStart)
        guard case .ready(let account) = wait else { return wait.outcomeWithoutService(didExpire: didExpire()) }

        var open = account.units
        var nextRound: [BackgroundWorkUnit] = []
        var libraryIsLoaded = false
        var didWork = false
        var isOwed = false
        // A window without a request of the OS, as on macOS, ends with its account.
        while self.account === account, !Task.isCancelled {
            guard let index = open.firstIndex(where: { $0.isReady(in: kind) }) else {
                guard nextRound.contains(where: { $0.isReady(in: kind) }) else { break }
                open = (open + nextRound).sorted { $0.rank.order < $1.rank.order }
                nextRound = []
                continue
            }
            if open[index].needsLibrary, !libraryIsLoaded {
                try? await Task { await account.libraryLoaded() }.valueUntilCancelled()
                libraryIsLoaded = true
                continue
            }
            let unit = open[index]
            let (end, isTurnOver) = await run(
                unit, in: kind, yieldingTo: open[..<index], others: open.filter { $0.rank != unit.rank } + nextRound)
            didWork = true
            if isTurnOver {
                nextRound.append(open.remove(at: index))
                continue
            }
            // Work that the device state stopped stays open and continues when the state lets it.
            guard let end, open[index].isReady(in: kind) else { continue }
            open.remove(at: index)
            if end == .deferred { isOwed = true }
        }
        guard !Task.isCancelled else { return .afterWork(didExpire: didExpire(), didComplete: false) }
        guard isOwed || (open + nextRound).contains(where: { $0.state(kind) == .blocked }) else {
            return didWork ? .ran : .notNeeded
        }
        return didWork || runtimeState.snapshot().network.isReachable ? .deferred : .noNetwork
    }

    /// Runs one unit, or waits for it when another window runs it already. Nil when the unit was stopped: by the end of
    /// a window, by the state of the device, or because work of a higher rank can run again.
    private func run(
        _ unit: BackgroundWorkUnit, in kind: BackgroundWindowKind, yieldingTo higher: ArraySlice<BackgroundWorkUnit>,
        others: [BackgroundWorkUnit]
    ) async -> (end: BackgroundWorkUnit.End?, isTurnOver: Bool) {
        let key = RunKey(unit.rank, in: kind)
        let start = ContinuousClock.now
        let shared = running[key] ?? startTurn(of: unit, in: kind, others: others)
        shared.windows += 1
        let wait = Task { try await shared.work.valueUntilCancelled() }
        // The backup decides itself when to give up: a pass outlasts a short network change.
        let watch = Task { [runtimeState] in
            for await _ in runtimeState.updates()
            where higher.contains(where: { $0.isReady(in: kind) }) || (unit.rank != .backup && !unit.isReady(in: kind))
            {
                wait.cancel()
            }
        }
        let end = try? await wait.valueUntilCancelled()
        watch.cancel()
        wait.cancel()
        let isTurnOver = shared.isTurnOver
        shared.windows -= 1
        if shared.windows == 0 {
            shared.turn?.cancel()
            shared.isTurnOver = true
            publishTurns()
            if end == nil { shared.work.cancel() }
            // Other work starts only after this work stopped.
            _ = await shared.work.value
            if shared.windows == 0, running[key] === shared { running[key] = nil }
        }
        let wasStopped = end == nil || shared.work.isCancelled
        log.notice(
            BackgroundWorkLog.category(for: kind), "window.unit",
            [
                (.init("kind"), .name(kind)), (.init("unit"), .name(unit.rank)),
                (
                    .init("end"),
                    wasStopped ? .word("stopped") : end == .finished ? .word("finished") : .word("deferred")
                ),
                (.init("ms"), .milliseconds(.now - start)),
            ])
        return (wasStopped ? nil : end, isTurnOver)
    }

    /// Starts the work and gives it the window. On macOS the app is never in the background, so no turn is limited there.
    private func startTurn(
        of unit: BackgroundWorkUnit, in kind: BackgroundWindowKind, others: [BackgroundWorkUnit]
    ) -> SharedRun {
        let shared = SharedRun(Task { await unit.run(kind) })
        running[RunKey(unit.rank, in: kind)] = shared
        publishTurns()
        let limit = LibraryBackgroundWorkTuning.turn(of: unit.rank, isShort: kind == .libraryRefresh)
        shared.turn = Task { [weak self, weak shared, runtimeState, turnEnd] in
            repeat {
                await turnEnd(limit)
                guard !Task.isCancelled else { return }
            } while runtimeState.snapshot().executionOpportunity < .backgroundPermitted
                || !others.contains { $0.isReady(in: kind) }
            shared?.isTurnOver = true
            self?.publishTurns()
            if !unit.endTurn(kind) { shared?.work.cancel() }
        }
        return shared
    }

    private func publishTurns() {
        let turns = Set(running.filter { !$0.value.isTurnOver }.keys.map(\.rank))
        runtimeState.update { $0.backgroundTurns = turns }
    }
}
