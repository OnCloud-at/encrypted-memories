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
        /// A current read or committed result proves this unit is complete.
        case finished
        /// A current read confirms this unit does not apply.
        case notNeeded
        /// Work remains or its completion is unknown.
        case deferred
        case noNetwork
        /// The unit verified an execution failure.
        case failed

        fileprivate var outcome: BackgroundWindowOutcome {
            switch self {
            case .finished: .ran
            case .notNeeded: .notNeeded
            case .deferred: .deferred
            case .noNetwork: .noNetwork
            case .failed: .failed
            }
        }

        fileprivate func merging(_ other: End) -> End {
            switch (self, other) {
            case (.failed, _), (_, .failed): .failed
            case (.deferred, _), (_, .deferred): .deferred
            case (.noNetwork, _), (_, .noNetwork): .noNetwork
            case (.finished, _), (_, .finished): .finished
            default: .notNeeded
            }
        }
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

    /// State of work that needs a long window, a reachable network and a free lane.
    package static func libraryState(
        in kind: BackgroundWindowKind, work: LibraryLaneWork, request: LibraryWorkRequest, isOwed: Bool,
        runtime: LibraryRuntimeState
    ) -> State {
        guard kind != .libraryRefresh else { return .idle }
        let snapshot = runtime.snapshot()
        if snapshot.network.isReachable, LibraryResourcePolicy.permits(work, request, snapshot) { return .ready }
        return isOwed ? .blocked : .idle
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

    @MainActor private final class Account {
        let units: [BackgroundWorkUnit]
        let libraryLoaded: @MainActor () async -> Void
        private let libraryCompletion = WorkCompletion()
        private var libraryLoad: Task<Void, Never>?
        var nextRank: [Bool: BackgroundWorkRank] = [:]

        init(units: [BackgroundWorkUnit], libraryLoaded: @escaping @MainActor () async -> Void) {
            self.units = units
            self.libraryLoaded = libraryLoaded
        }

        func waitForLibrary() async {
            if libraryLoad == nil {
                libraryLoad = Task { [libraryLoaded, libraryCompletion] in
                    await libraryLoaded()
                    libraryCompletion.finish()
                }
            }
            await libraryCompletion.wait()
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
        var lastRank: BackgroundWorkRank?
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
    private let expiryDeadline: @Sendable () async -> Void
    private let turnEnd: @Sendable (Duration) async -> Void
    private let accountReference = WeakAsyncReference<Account>()
    private var account: Account?
    private var windows: [UUID: Task<Void, Never>] = [:]
    private var rounds: [Bool: Round] = [:]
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
        for round in rounds.values { round.work?.cancel() }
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
        for round in rounds.values {
            round.rank = nil
            round.work?.cancel()
        }
        publishTurns()
        for kind in Self.requestedKinds { requester?.cancel(kind) }
    }

    // MARK: - Requests

    /// Replaces the pending requests with the ones that the affected work needs now.
    public func requestWindows(_ kinds: [BackgroundWindowKind] = BackgroundWorkScheduler.requestedKinds) {
        guard account != nil else { return }
        let wanted = requests()
        for kind in kinds {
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

    public func needsWindow(_ kind: BackgroundWindowKind) -> Bool { requests()[kind] != nil }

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
        let nextWindow = Date(timeIntervalSinceNow: Self.nextWindowDelay)
        if let next = requests()[kind] ?? (account == nil ? nextWindow : nil) {
            submit(kind, max(next, nextWindow))
        }
        let completion = BackgroundWindowCompletion(kind: kind, ledger: ledger, complete: complete)
        let id = UUID()
        let work = Task {
            let outcome = await run(kind, didExpire: { completion.didExpire })
            windows[id] = nil
            if account != nil {
                if let next = requests()[kind] {
                    submit(kind, outcome == .ran ? next : max(next, nextWindow))
                } else {
                    requester?.cancel(kind)
                }
            }
            if !completion.didExpire { await requestMissingWindows() }
            await completion.finish(after: { [weak self] in await self?.requester?.submissionsEnded() }) {
                (completion.didExpire ? .expired : outcome, nil)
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

    /// Waits for the account and offers the window's time to each unit by rank, until no unit can run or the window is
    /// cancelled. A recurring Mac backup wake joins until backup settles, so a long index cannot hold the next wake.
    @discardableResult
    public func run(
        _ kind: BackgroundWindowKind, endsAfterBackup: Bool = false, didExpire: @Sendable () -> Bool = { false }
    ) async -> BackgroundWindowOutcome {
        // The short window does nothing in Low Power Mode, so it does not start the account either.
        if kind == .libraryRefresh, runtimeState.snapshot().isLowPowerMode { return .deferred }
        let waitStart = ContinuousClock.now
        launch.ensureStarted(unlessCancelled: Task.isCancelled)
        // The OS gives a short window up to 30 seconds in total.
        let wait = await readiness.wait(
            for: accountReference, timeout: kind == .libraryRefresh ? .seconds(15) : .seconds(30))
        log.accountWait(kind, wait, waited: .now - waitStart)
        guard case .ready(let account) = wait else { return wait.outcomeWithoutService(didExpire: didExpire()) }

        guard !Task.isCancelled, self.account === account else {
            return didExpire() ? .expired : .deferred
        }

        let isShort = kind == .libraryRefresh
        if endsAfterBackup, rounds[isShort]?.rank != .backup {
            guard let backup = account.units.first(where: { $0.rank == .backup }) else { return .notNeeded }
            if !backup.isReady(in: kind) { return backup.state(kind) == .blocked ? .deferred : .notNeeded }
        }
        // A retiring round still owns its work boundary. A new window does not queue another driver behind it.
        if rounds[isShort]?.work?.isCancelled == true { return .deferred }
        let round = round(for: account, isShort: isShort)
        let id = UUID()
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
            if let rank = round.lastRank, let index = account.units.firstIndex(where: { $0.rank == rank }) {
                account.nextRank[isShort] = account.units.dropFirst(index + 1).first?.rank
            }
            round.rank = nil
            publishTurns()
            round.work?.cancel()
            await round.work?.value
        } else {
            round.reconsider?()
        }
        return didExpire() ? .expired : .deferred
    }

    private func round(for account: Account, isShort: Bool) -> Round {
        let previous = rounds[isShort]
        if let previous, previous.account === account, previous.work?.isCancelled == false { return previous }

        let round = Round(account: account)
        rounds[isShort] = round
        round.work = Task {
            let outcome = await drive(round, isShort: isShort)
            if rounds[isShort] === round { rounds[isShort] = nil }
            for window in round.windows.values { window.finish(outcome) }
            round.work = nil
        }
        return round
    }

    private func drive(_ round: Round, isShort: Bool) async -> BackgroundWindowOutcome {
        var open = round.account.units
        if let rank = round.account.nextRank.removeValue(forKey: isShort),
            let index = open.firstIndex(where: { $0.rank == rank })
        {
            open = Array(open[index...] + open[..<index])
        }
        var nextRound: [BackgroundWorkUnit] = []
        var libraryIsLoaded = false
        var result = BackgroundWorkUnit.End.notNeeded
        while !Task.isCancelled {
            if round.refreshesBackup {
                round.refreshesBackup = false
                if let backup = round.backup, round.kind(for: backup) != nil {
                    nextRound.removeAll { $0.rank == .backup }
                    if open.first?.rank != .backup { open.insert(backup, at: 0) }
                } else {
                    round.finishBackupWindows(round.backup?.state(.photoBackup) == .blocked ? .deferred : .notNeeded)
                }
            }
            guard let index = open.firstIndex(where: { round.kind(for: $0) != nil }),
                let kind = round.kind(for: open[index])
            else {
                guard nextRound.contains(where: { round.kind(for: $0) != nil }) else { break }
                open = (open + nextRound).sorted { $0.rank.order < $1.rank.order }
                nextRound = []
                continue
            }
            if open[index].needsLibrary, !libraryIsLoaded {
                await round.account.waitForLibrary()
                libraryIsLoaded = true
                continue
            }
            let unit = open[index]
            let (end, isTurnOver) = await run(
                unit, in: kind, round: round, isShort: isShort, yieldingTo: open[..<index],
                others: open.filter { $0.rank != unit.rank } + nextRound)
            if unit.rank == .backup, let end {
                round.finishBackupWindows(end.outcome)
            }
            if isTurnOver, end == .deferred {
                nextRound.append(open.remove(at: index))
            } else if let end {
                open.remove(at: index)
                result = result.merging(end)
            }
        }
        if Task.isCancelled { return .deferred }
        let kinds = Set(round.windows.values.map(\.kind))
        if (open + nextRound).contains(where: { unit in kinds.contains { unit.state($0) == .blocked } }) {
            result = result.merging(
                result == .notNeeded && !runtimeState.snapshot().network.isReachable ? .noNetwork : .deferred)
        }
        return result.outcome
    }

    private func run(
        _ unit: BackgroundWorkUnit, in kind: BackgroundWindowKind, round: Round, isShort: Bool,
        yieldingTo higher: ArraySlice<BackgroundWorkUnit>, others: [BackgroundWorkUnit]
    ) async -> (end: BackgroundWorkUnit.End?, isTurnOver: Bool) {
        let start = ContinuousClock.now
        round.rank = unit.rank
        round.lastRank = unit.rank
        publishTurns()
        let work = Task {
            guard !Task.isCancelled else { return BackgroundWorkUnit.End.deferred }
            return await unit.run(kind)
        }
        let reconsider = {
            // Backup handles transient network changes itself. Indexing and suggestions lose their grant when the
            // charger window leaves, even when another processing window remains.
            if round.refreshesBackup && round.backup.flatMap({ round.kind(for: $0) }) != nil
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
        let limit = LibraryBackgroundWorkTuning.turn(of: unit.rank, isShort: isShort)
        var isTurnOver = false
        let turn = Task {
            repeat {
                await turnEnd(limit)
                guard !Task.isCancelled, !work.isCancelled else { return }
            } while runtimeState.snapshot().executionOpportunity < .backgroundPermitted
                || !others.contains { round.kind(for: $0) != nil }
            isTurnOver = true
            round.rank = nil
            publishTurns()
            if !unit.endTurn(kind) { work.cancel() }
        }
        let end = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        watch.cancel()
        turn.cancel()
        round.reconsider = nil
        round.rank = nil
        publishTurns()
        log.notice(
            BackgroundWorkLog.category(for: kind), "window.unit",
            [
                (.init("kind"), .name(kind)), (.init("unit"), .name(unit.rank)),
                (.init("end"), work.isCancelled && !isTurnOver ? .word("stopped") : .name(end)),
                (.init("ms"), .milliseconds(.now - start)),
            ])
        return (work.isCancelled ? (isTurnOver ? .deferred : nil) : end, isTurnOver)
    }

    private func publishTurns() {
        let turns = Set(rounds.values.compactMap(\.rank))
        runtimeState.update { $0.backgroundTurns = turns }
    }
}
