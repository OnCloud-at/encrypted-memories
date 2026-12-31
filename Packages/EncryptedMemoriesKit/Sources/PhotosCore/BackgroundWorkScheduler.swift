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

    public enum End: String, Sendable, BackgroundLogName {
        case ran
        /// The device stopped permitting this visit. A lower rank can yield back when the unit is ready again.
        case blocked
        case notNeeded
        case interrupted

        fileprivate var outcome: BackgroundWindowOutcome {
            switch self {
            case .ran: .ran
            case .blocked: .deferred
            case .notNeeded: .notNeeded
            case .interrupted: .failed
            }
        }
    }

    let rank: BackgroundWorkRank
    /// The work reads the photo library, so it waits until the library of the account is loaded.
    let needsLibrary: Bool
    /// Earliest dates for requested windows, with nil values for unreadable demand. An absent key means off.
    let requests: @MainActor () -> [BackgroundWindowKind: Date?]
    let state: @MainActor (BackgroundWindowKind) -> State
    /// Works until nothing is left, until the device state stops it, or until the task is cancelled.
    let run: @MainActor (BackgroundWindowKind) async -> End

    public init(
        _ rank: BackgroundWorkRank, needsLibrary: Bool = true,
        requests: @escaping @MainActor () -> [BackgroundWindowKind: Date?] = { [:] },
        state: @escaping @MainActor (BackgroundWindowKind) -> State,
        run: @escaping @MainActor (BackgroundWindowKind) async -> End
    ) {
        self.rank = rank
        self.needsLibrary = needsLibrary
        self.requests = requests
        self.state = state
        self.run = run
    }

    /// State of work that needs a long window and a free lane.
    package static func libraryState(
        in kind: BackgroundWindowKind, work: LibraryLaneWork, request: LibraryWorkRequest, isOwed: Bool,
        runtime: LibraryRuntimeState
    ) -> State {
        guard kind != .libraryRefresh else { return .idle }
        let snapshot = runtime.snapshot()
        guard isOwed else { return .idle }
        return LibraryResourcePolicy.permits(work, request, snapshot) ? .ready : .blocked
    }

    func isReady(in kind: BackgroundWindowKind) -> Bool { state(kind) == .ready }
}

/// The OS scheduler that delivers the windows, as iOS has one. macOS runs its windows on a timer and requests none.
@MainActor
public protocol BackgroundWindowRequesting: AnyObject, Sendable {
    /// Replaces the pending request of this kind.
    func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?)
    func cancel(_ kind: BackgroundWindowKind)
    /// Secure the next upload before a lower priority task can use the rest of the window.
    func backupEnded(_ kind: BackgroundWindowKind, outcome: BackgroundWindowOutcome) async
    func submissionsEnded(outcome: BackgroundWindowOutcome) async
}

/// Gives the time of every background window to the work of the account, by rank. Work that cannot run now does not
/// hold the next one back; when it can run again, the lower work stops at its boundary and gives the window back.
/// The scheduler gives one unit of a window the turn at a time. A turn's result only describes this visit.
/// OS requests are owned by enabled features, independently of the work that ran.
@MainActor
public final class BackgroundWorkScheduler {
    public static let shared = BackgroundWorkScheduler()
    /// Minimum delay for each new request, measured from submission.
    public static let nextWindowDelay: TimeInterval = 15 * 60
    /// The backup coordinator owns the upload request. A continued task starts only with the person's tap.
    public static let requestedKinds: [BackgroundWindowKind] = [.smartSearch, .libraryRefresh]
    /// How long an expired window waits for its work to stop before it tells the OS that it ended. The OS suspends or
    /// ends an app that does not answer the expiry soon.
    public static let expiryLimit: Duration = .seconds(2)
    private static let shortReadinessBudget: Duration = .seconds(15)
    private static let processingReadinessBudget: Duration = .seconds(30)

    @MainActor private final class Account {
        let units: [BackgroundWorkUnit]
        private let libraryCompletion = WorkCompletion()

        init(units: [BackgroundWorkUnit], libraryLoaded: @escaping @MainActor () async -> Void) {
            self.units = units
            Task { [libraryCompletion] in
                await libraryLoaded()
                libraryCompletion.finish()
            }
        }

        func waitForLibrary(deadline: @escaping @Sendable () async -> Void) async -> Bool {
            if libraryCompletion.isFinished { return true }
            return await withTaskGroup(of: Bool.self) { group in
                group.addTask { [libraryCompletion] in
                    await libraryCompletion.wait()
                    return !Task.isCancelled
                }
                group.addTask {
                    await deadline()
                    return false
                }
                let ready = await group.next() ?? false
                group.cancelAll()
                return ready || libraryCompletion.isFinished
            }
        }
    }

    /// Long windows share a round. A short refresh has its own round so a long upload cannot starve the widget.
    @MainActor private final class Round {
        struct Window {
            let kind: BackgroundWindowKind
            let endsAfterBackup: Bool
            let end: AsyncStream<BackgroundWindowOutcome>.Continuation

            func finish(_ outcome: BackgroundWindowOutcome) {
                end.yield(outcome)
                end.finish()
            }
        }

        let account: Account
        var windows: [UUID: Window] = [:]
        var work: Task<Void, Never>?
        var rank: BackgroundWorkRank?
        var refreshesBackup = false
        var reconsider: (() -> Void)?

        init(account: Account) { self.account = account }

        func kind(for unit: BackgroundWorkUnit) -> BackgroundWindowKind? {
            windows.values.lazy.filter { !$0.endsAfterBackup || unit.rank == .backup }
                .map(\.kind).filter(unit.isReady(in:)).min()
        }

        var backup: BackgroundWorkUnit? { account.units.first { $0.rank == .backup } }

        func finishBackupWindows(_ outcome: BackgroundWindowOutcome) {
            for (id, window) in windows where window.endsAfterBackup {
                window.finish(outcome)
                windows[id] = nil
            }
        }
    }

    /// The OS scheduler; nil on macOS.
    public weak var requester: (any BackgroundWindowRequesting)?

    private let runtimeState: LibraryRuntimeState
    private let readiness: BackgroundAccountReadiness
    private let launch: BackgroundLaunchAccountStart
    private let ledger: BackgroundWindowLedger
    private let log: BackgroundWorkLog
    private let now: @MainActor () -> Date
    private let expiryDeadline: @Sendable () async -> Void
    private let waitForReadinessDeadline: @Sendable (Duration) async -> Void
    private let accountReference = WeakAsyncReference<Account>()
    private var account: Account?
    private var windows: [UUID: (work: Task<Void, Never>, needsBackupEnd: Bool)] = [:]
    private var rounds: [Bool: Round] = [:]
    private var isStopped = false

    public init(
        runtimeState: LibraryRuntimeState = .shared, readiness: BackgroundAccountReadiness = .shared,
        launch: BackgroundLaunchAccountStart = .shared, ledger: BackgroundWindowLedger = .shared,
        log: BackgroundWorkLog = .system,
        now: @escaping @MainActor () -> Date = Date.init,
        expiryDeadline: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: BackgroundWorkScheduler.expiryLimit)
        },
        waitForReadinessDeadline: @escaping @Sendable (Duration) async -> Void = {
            try? await Task.sleep(for: $0)
        }
    ) {
        self.runtimeState = runtimeState
        self.readiness = readiness
        self.launch = launch
        self.ledger = ledger
        self.log = log
        self.now = now
        self.expiryDeadline = expiryDeadline
        self.waitForReadinessDeadline = waitForReadinessDeadline
    }

    // MARK: - Account

    /// The account's services are ready; windows that wait for them start their work. `libraryLoaded` returns when the
    /// first load of the photo library ended. A launch without a scene has no library yet: work that reads it would find
    /// nothing, and the window would end before the library could load.
    public func accountStarted(
        _ units: [BackgroundWorkUnit], libraryLoaded: @escaping @MainActor () async -> Void = {}
    ) {
        isStopped = false
        for round in rounds.values { round.work?.cancel() }
        let account = Account(units: units.sorted { $0.rank.order < $1.rank.order }, libraryLoaded: libraryLoaded)
        self.account = account
        accountReference.value = account
        requestWindows()
    }

    /// The account closes or its local data is about to go: no window may start its work, and none is requested.
    public func stop() {
        isStopped = true
        account = nil
        accountReference.value = nil
        for window in windows.values { window.work.cancel() }
        windows.removeAll()
        // The next account never joins the work of this one.
        for round in rounds.values {
            round.rank = nil
            round.work?.cancel()
        }
        publishTurns()
        for kind in Self.requestedKinds { requester?.cancel(kind) }
    }

    // MARK: - Requests

    public func requestWindows() { reconcileWindows() }

    /// iOS replaces a pending request when the same identifier is submitted again.
    private func reconcileWindows(renewing delivered: BackgroundWindowKind? = nil) {
        guard !isStopped, let requester else { return }
        let wanted = requests()
        let minimum = now().addingTimeInterval(Self.nextWindowDelay)
        let canSubmit = !BackupLocalDataPurge.isPurgePending()
        for kind in Self.requestedKinds where delivered == nil || kind == delivered {
            if let demand = wanted[kind] {
                if canSubmit, let date = demand { requester.submit(kind, earliestBegin: max(date, minimum)) }
            } else if account != nil || readiness.lastRead == .absent {
                requester.cancel(kind)
            } else if canSubmit, kind == delivered {
                // A delivered request carries its opportunity through a temporarily unreadable sign-in.
                requester.submit(kind, earliestBegin: minimum)
            }
        }
    }

    private func requests() -> [BackgroundWindowKind: Date?] {
        (account?.units ?? []).reduce(into: [:]) { all, unit in
            all.merge(unit.requests()) { earlier, later in
                if let earlier, let later { return min(earlier, later) }
                return earlier ?? later
            }
        }
    }

    public func needsWindow(_ kind: BackgroundWindowKind) -> Bool { requests()[kind] != nil }

    // MARK: - Windows

    /// Runs a window that the OS delivered. `complete` tells the OS once that the window ended. Call the returned
    /// closure when the OS expires the window; it can run on any thread.
    public func open(
        _ kind: BackgroundWindowKind, complete: @escaping (Bool) -> Void
    ) -> @Sendable () -> Void {
        reconcileWindows(renewing: kind)
        let completion = BackgroundWindowCompletion(kind: kind, ledger: ledger, complete: complete)
        let id = UUID()
        let work = Task {
            let outcome = await run(kind, id: id, endsAfterBackup: false, didExpire: { completion.didExpire })
            if outcome != .noAccount { await endBackupIfNeeded(id, outcome: outcome) }
            windows[id] = nil
            if outcome == .noAccount, account == nil { requestWindows() }
            await completion.finish(after: { [weak self] in await self?.requester?.submissionsEnded(outcome: outcome) })
            {
                (completion.didExpire ? .expired : outcome, nil)
            }
        }
        windows[id] = (work, kind == .photoBackup)
        return { [log, expiryDeadline] in
            log.expirationReceived(kind)
            completion.markExpired()
            work.cancel()
            Task {
                await completion.finish(.expired) {
                    let bound = Deadline(expiryDeadline)
                    _ = await bound.race(work)
                    bound.cancel()
                }
            }
        }
    }

    /// Each delivery consumes one processing request. Signal its end after backup or, if backup could
    /// not run, when the window closes. Claim it before awaiting the host so expiry cannot repeat it.
    private func endBackupIfNeeded(_ id: UUID, outcome: BackgroundWindowOutcome) async {
        guard windows[id]?.needsBackupEnd == true else { return }
        windows[id]?.needsBackupEnd = false
        await requester?.backupEnded(.photoBackup, outcome: outcome)
    }

    /// Waits for the account and offers the window's time to each unit by rank, until no unit can run or the window is
    /// cancelled. A recurring Mac backup wake joins until backup settles, so a long index cannot hold the next wake.
    @discardableResult
    public func run(
        _ kind: BackgroundWindowKind, endsAfterBackup: Bool = false, didExpire: @Sendable () -> Bool = { false }
    ) async -> BackgroundWindowOutcome {
        await run(kind, id: UUID(), endsAfterBackup: endsAfterBackup, didExpire: didExpire)
    }

    private func run(
        _ kind: BackgroundWindowKind, id: UUID, endsAfterBackup: Bool, didExpire: @Sendable () -> Bool
    ) async -> BackgroundWindowOutcome {
        // The short window does nothing in Low Power Mode, so it does not start the account either.
        if kind == .libraryRefresh, runtimeState.snapshot().isLowPowerMode { return .deferred }
        let waitStart = ContinuousClock.now
        let readinessBudget = kind == .libraryRefresh ? Self.shortReadinessBudget : Self.processingReadinessBudget
        launch.ensureStarted(unlessCancelled: Task.isCancelled)
        let wait = await readiness.wait(for: accountReference, timeout: readinessBudget)
        log.accountWait(kind, wait, waited: .now - waitStart)
        guard case .ready(let account) = wait else { return wait.outcomeWithoutService(didExpire: didExpire()) }

        guard !Task.isCancelled, self.account === account else {
            return didExpire() ? .expired : .deferred
        }

        let isShort = kind == .libraryRefresh
        if endsAfterBackup, rounds[isShort]?.rank != .backup {
            guard let backup = account.units.first(where: { $0.rank == .backup }) else { return .notNeeded }
            let state = backup.state(kind)
            if state != .ready { return state == .blocked ? .deferred : .notNeeded }
        }
        // A retiring round still owns its work boundary. A new window does not queue another driver behind it.
        if rounds[isShort]?.work?.isCancelled == true { return .deferred }
        let round = round(for: account, isShort: isShort, readinessDeadline: waitStart + readinessBudget)
        let (outcomes, end) = AsyncStream<BackgroundWindowOutcome>.makeStream()
        round.windows[id] = Round.Window(kind: kind, endsAfterBackup: endsAfterBackup, end: end)
        if endsAfterBackup, round.rank != .backup { round.refreshesBackup = true }
        round.reconsider?()
        var iterator = outcomes.makeAsyncIterator()
        let outcome = await iterator.next()
        round.windows[id] = nil
        if let outcome, !Task.isCancelled { return outcome }

        if !round.windows.values.contains(where: \.endsAfterBackup) { round.refreshesBackup = false }
        if round.windows.isEmpty {
            round.rank = nil
            publishTurns()
            round.work?.cancel()
            // The work can outlive the expiry deadline.
            await endBackupIfNeeded(id, outcome: didExpire() ? .expired : .deferred)
            await round.work?.value
        } else {
            round.reconsider?()
        }
        return didExpire() ? .expired : .deferred
    }

    private func round(
        for account: Account, isShort: Bool, readinessDeadline: ContinuousClock.Instant
    ) -> Round {
        let previous = rounds[isShort]
        if let previous, previous.account === account, previous.work?.isCancelled == false { return previous }

        let round = Round(account: account)
        rounds[isShort] = round
        round.work = Task {
            let outcome = await drive(round, readinessDeadline: readinessDeadline)
            if rounds[isShort] === round { rounds[isShort] = nil }
            for window in round.windows.values { window.finish(outcome) }
            round.work = nil
        }
        return round
    }

    private func drive(_ round: Round, readinessDeadline: ContinuousClock.Instant) async -> BackgroundWindowOutcome {
        var open = round.account.units
        var libraryReady: Bool?
        var outcome = BackgroundWindowOutcome.notNeeded
        while !Task.isCancelled, runtimeState.snapshot().executionOpportunity.permitsLibraryStep {
            if round.refreshesBackup {
                round.refreshesBackup = false
                if let backup = round.backup, round.kind(for: backup) != nil {
                    if open.first?.rank != .backup { open.insert(backup, at: 0) }
                } else {
                    round.finishBackupWindows(round.backup?.state(.photoBackup) == .blocked ? .deferred : .notNeeded)
                }
            }
            guard
                let (index, kind) = open.enumerated().lazy.compactMap({ index, unit in
                    round.kind(for: unit).map { (index, $0) }
                }).first
            else { break }
            let unit = open[index]
            if unit.needsLibrary {
                if libraryReady == nil {
                    libraryReady = await round.account.waitForLibrary { [waitForReadinessDeadline] in
                        await waitForReadinessDeadline(ContinuousClock.now.duration(to: readinessDeadline))
                    }
                    continue
                }
                if libraryReady == false {
                    open.remove(at: index)
                    if outcome == .notNeeded { outcome = .deferred }
                    continue
                }
            }
            guard let end = await run(unit, in: kind, round: round, yieldingTo: open[..<index]) else { continue }
            if unit.rank == .backup { round.finishBackupWindows(end.outcome) }
            if end == .blocked { continue }
            open.remove(at: index)
            if end == .interrupted || (end == .ran && outcome != .failed) { outcome = end.outcome }
        }
        if Task.isCancelled { return .deferred }
        let kinds = Set(round.windows.values.map(\.kind))
        if outcome == .notNeeded, open.contains(where: { unit in kinds.contains { unit.state($0) == .blocked } }) {
            return .deferred
        }
        return outcome
    }

    private func run(
        _ unit: BackgroundWorkUnit, in kind: BackgroundWindowKind, round: Round,
        yieldingTo higher: ArraySlice<BackgroundWorkUnit>
    ) async -> BackgroundWorkUnit.End? {
        let start = ContinuousClock.now
        round.rank = unit.rank
        publishTurns()
        let work = Task<BackgroundWorkUnit.End?, Never> {
            guard !Task.isCancelled else { return nil }
            guard runtimeState.snapshot().executionOpportunity.permitsLibraryStep, unit.isReady(in: kind) else {
                return nil
            }
            let end = await unit.run(kind)
            if unit.rank == .backup, account === round.account {
                if kind == .libraryRefresh {
                    await requester?.backupEnded(kind, outcome: end.outcome)
                } else {
                    for id in round.windows.keys { await endBackupIfNeeded(id, outcome: end.outcome) }
                }
            }
            return Task.isCancelled ? nil : end
        }
        let reconsider = {
            // Backup handles transient network changes itself. Indexing and suggestions lose their grant when the
            // charger window leaves, even when another processing window remains.
            let opportunity = self.runtimeState.snapshot().executionOpportunity
            let keepsUpload = unit.rank == .backup && kind != .libraryRefresh && opportunity == .foregroundInactive
            if (!opportunity.permitsLibraryStep && !keepsUpload)
                || (round.refreshesBackup && round.backup.flatMap({ round.kind(for: $0) }) != nil)
                || higher.contains(where: { round.kind(for: $0) != nil })
                || (unit.rank != .backup && round.kind(for: unit) == nil)
            {
                work.cancel()
            }
        }
        round.reconsider = reconsider
        let watch = Task { [runtimeState] in
            for await _ in runtimeState.updates() { reconsider() }
        }
        let end = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        watch.cancel()
        round.reconsider = nil
        round.rank = nil
        publishTurns()
        log.notice(
            BackgroundWorkLog.category(for: kind), "window.unit",
            [
                (.init("kind"), .name(kind)), (.init("unit"), .name(unit.rank)),
                (.init("end"), end.map { .name($0) } ?? .word("stopped")),
                (.init("ms"), .milliseconds(.now - start)),
            ])
        return end
    }

    private func publishTurns() {
        let turns = Set(rounds.values.compactMap(\.rank))
        runtimeState.update { $0.backgroundTurns = turns }
    }
}
