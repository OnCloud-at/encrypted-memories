import Foundation
import Testing

@testable import PhotosCore

@Suite("Background work scheduler", .timeLimit(.minutes(1))) @MainActor
struct BackgroundWorkSchedulerTests {
    /// Work that a test holds, stops and lets finish. It records each run.
    @MainActor private final class Work {
        let rank: BackgroundWorkRank
        var state = BackgroundWorkUnit.State.ready
        var end = BackgroundWorkUnit.End.ran
        var holds = false
        var ignoresCancellation = false
        private(set) var runs = 0
        private(set) var stops = 0
        var runsAndStops: [Int] { [runs, stops] }
        private let started = AsyncStream<Void>.makeStream()
        private var hold: CheckedContinuation<Void, Never>?

        init(_ rank: BackgroundWorkRank) { self.rank = rank }

        func unit(
            requests: [BackgroundWindowKind: Date?] = [:], needsLibrary: Bool = false,
            log: @escaping @MainActor (BackgroundWorkRank) -> Void = { _ in }
        ) -> BackgroundWorkUnit {
            BackgroundWorkUnit(
                rank, needsLibrary: needsLibrary, requests: { requests }, state: { [self] _ in state },
                run: { [self] _ in
                    runs += 1
                    log(rank)
                    started.continuation.yield()
                    guard holds else { return end }
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { hold = $0 }
                    } onCancel: {
                        Task { @MainActor in if !self.ignoresCancellation { self.release() } }
                    }
                    if Task.isCancelled { stops += 1 }
                    return end
                })
        }

        func waitForRun() async { for await _ in started.stream { return } }

        func release() {
            hold?.resume()
            hold = nil
        }
    }

    /// Records the requests as iOS would keep them.
    @MainActor private final class System: BackgroundWindowRequesting {
        var pending: [BackgroundWindowKind: Date?] = [:]
        private(set) var submissions: [BackgroundWindowKind] = []
        var rejectNext: BackgroundWindowKind?
        var backup: PhotoBackupProcessingRequestCheck?
        var retry: Date?
        var delay: AsyncStream<Void>?

        func configureBackup(
            retry: Date?,
            deadline: @escaping @Sendable () async -> Void = BackgroundTaskRequestSubmitter.defaultDeadline
        ) {
            self.retry = retry
            backup = PhotoBackupProcessingRequestCheck(
                identifier: "backup", pendingIdentifiers: { [weak self] in await self?.identifiers() ?? [] },
                answerDeadline: deadline, submit: { [weak self] in self?.requestBackup() })
            requestBackup()
        }

        func requestBackup() {
            if backup != nil { submit(.photoBackup, earliestBegin: retry) }
        }

        func identifiers() async -> [String] {
            if let delay { for await _ in delay {} }
            return pending.keys.contains(.photoBackup) ? ["backup"] : []
        }

        func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?) {
            submissions.append(kind)
            if rejectNext == kind {
                rejectNext = nil
                return
            }
            pending[kind] = earliestBegin
        }
        func cancel(_ kind: BackgroundWindowKind) { pending[kind] = nil }
        func submissionsEnded(outcome: BackgroundWindowOutcome) async {}
        func backupEnded(_ kind: BackgroundWindowKind, outcome: BackgroundWindowOutcome) async {
            await backup?.workEnded(kind, outcome: outcome)
        }
    }

    private let runtime = LibraryRuntimeState()
    private let launch = BackgroundLaunchAccountStart()
    private let ledger = BackgroundWindowLedger(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("scheduler-\(UUID().uuidString).json"),
        isPurgePending: { false })

    private func makeScheduler(
        log: BackgroundWorkLog = BackgroundWorkLog { _, _ in },
        now: @escaping @MainActor () -> Date = Date.init,
        expiryDeadline: @escaping @Sendable () async -> Void = {},
        readinessDeadline: @escaping @Sendable (Duration) async -> Void = { _ in }
    ) -> BackgroundWorkScheduler {
        BackgroundWorkScheduler(
            runtimeState: runtime, readiness: BackgroundAccountReadiness(), launch: launch, ledger: ledger,
            log: log, now: now, expiryDeadline: expiryDeadline, waitForReadinessDeadline: readinessDeadline)
    }

    /// Opens a window. `end` returns what the OS hears at its end, or nil when the time limit of the test cancels it.
    private func open(
        _ kind: BackgroundWindowKind, of scheduler: BackgroundWorkScheduler
    ) -> (expire: @Sendable () -> Void, end: @MainActor () async -> Bool?) {
        let (ends, end) = AsyncStream<Bool>.makeStream()
        if kind == .photoBackup { (scheduler.requester as? System)?.requestBackup() }
        let expire = scheduler.open(kind) {
            end.yield($0)
            end.finish()
        }
        return (
            expire,
            {
                for await success in ends { return success }
                return nil
            }
        )
    }

    @Test func aWindowServesTheWorkByRankAndPassesOverWorkThatCannotRun() async {
        let timeoutAllowed = WorkCompletion()
        let scheduler = makeScheduler(readinessDeadline: { _ in
            #expect(timeoutAllowed.isFinished, "an already loaded library has no readiness race")
        })
        let backup = Work(.backup)
        let index = Work(.searchIndex)
        var order: [BackgroundWorkRank] = []
        let loaded = WorkCompletion()
        scheduler.accountStarted([
            index.unit(needsLibrary: true) { order.append($0) }, backup.unit { order.append($0) },
        ]) { loaded.finish() }
        await loaded.wait()
        #expect(await scheduler.run(.smartSearch) == .ran)
        #expect(order == [.backup, .searchIndex])

        backup.state = .blocked
        #expect(await scheduler.run(.smartSearch) == .ran, "the index ran while backup was blocked")
        #expect(order == [.backup, .searchIndex, .searchIndex], "blocked work does not hold the next one back")

        index.state = .idle
        runtime.update { $0.network = LibraryNetworkState(isReachable: false) }
        #expect(await scheduler.run(.smartSearch) == .deferred)

        backup.state = .idle
        #expect(await scheduler.run(.smartSearch) == .notNeeded)

        backup.state = .ready
        index.state = .ready
        timeoutAllowed.finish()
        let pendingLoad = WorkCompletion()
        scheduler.accountStarted([index.unit(needsLibrary: true), backup.unit()]) { await pendingLoad.wait() }
        defer { pendingLoad.finish() }
        let ranBefore = index.runs
        #expect(await scheduler.run(.smartSearch) == .ran, "backup runs even when the library misses its deadline")
        #expect(index.runs == ranBefore)
    }

    @Test(arguments: [false, true])
    func aRunningLowerRankStopsWhenItsGrantChanges(higherBecomesReady: Bool) async throws {
        let scheduler = makeScheduler()
        let backup = Work(.backup)
        let index = Work(.searchIndex)
        if higherBecomesReady { backup.state = .blocked }
        index.holds = true
        var order: [BackgroundWorkRank] = []
        scheduler.accountStarted([backup.unit { order.append($0) }, index.unit { order.append($0) }])
        let window = Task { await scheduler.run(.smartSearch) }
        await index.waitForRun()

        if higherBecomesReady {
            backup.state = .ready
            index.holds = false
        } else {
            index.state = .blocked
        }
        runtime.update { $0.thermalLevel = .critical }
        #expect(try await window.valueUntilCancelled() == .ran)
        #expect(order == (higherBecomesReady ? [.searchIndex, .backup, .searchIndex] : [.backup, .searchIndex]))
        #expect(index.stops == 1)
    }

    @Test func anExpiredWindowTellsTheSystemAlthoughItsWorkDoesNotStop() async {
        let scheduler = makeScheduler()
        let system = System()
        scheduler.requester = system
        let backup = Work(.backup)
        backup.holds = true
        backup.ignoresCancellation = true
        system.configureBackup(retry: nil)
        system.pending[.photoBackup] = nil
        scheduler.accountStarted([backup.unit(requests: [.photoBackup: .distantPast])])
        let window = open(.photoBackup, of: scheduler)
        await backup.waitForRun()

        window.expire()

        #expect(await window.end() == false)
        #expect(ledger.displayRecords().map(\.outcome) == [.expired])
        #expect(system.pending.keys.contains(.photoBackup), "the next window was requested at the start of this one")
        backup.release()
    }

    @Test func twoLongWindowsShareOneRunThatStopsWithTheLastOfThem() async {
        let (accountWaits, accountWait) = AsyncStream<Void>.makeStream()
        let scheduler = makeScheduler(
            log: BackgroundWorkLog { if $1.hasPrefix("window.account") { accountWait.yield() } },
            // The end of a window waits for its work here, not for the limit.
            expiryDeadline: { await waitUntilCancelled() })
        var windowsWithAccount = accountWaits.makeAsyncIterator()
        let backup = Work(.backup)
        backup.holds = true
        scheduler.accountStarted([backup.unit()])
        let first = open(.photoBackup, of: scheduler)
        await backup.waitForRun()
        await windowsWithAccount.next()
        let second = open(.smartSearch, of: scheduler)
        await windowsWithAccount.next()

        first.expire()
        #expect(await first.end() == false)
        #expect(backup.stops == 0, "the second window keeps the backup")

        second.expire()
        #expect(await second.end() == false)
        #expect(backup.stops == 1)
        #expect(backup.runs == 1, "one backup ran for both windows")
    }

    @Test func eachWindowReconcilesAllThreeRequestKinds() async {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let scheduler = makeScheduler(now: { now }, expiryDeadline: { await waitUntilCancelled() })
        let system = System()
        scheduler.requester = system
        var starts = 0
        launch.install { starts += 1 }
        runtime.update { $0.isLowPowerMode = true }
        #expect(await open(.libraryRefresh, of: scheduler).end() == true)
        #expect(starts == 0)
        runtime.update { $0.isLowPowerMode = false }
        let later = now.addingTimeInterval(3_600)
        system.pending[.photoBackup] = later
        scheduler.requestWindows()
        #expect(system.pending[.photoBackup] == later, "an unopened account keeps its pending request")
        system.pending[.photoBackup] = nil
        let backup = Work(.backup)
        let launched = AsyncStream<Void>.makeStream()
        launch.install { launched.continuation.yield() }
        let cold = open(.libraryRefresh, of: scheduler)
        for await _ in launched.stream { break }
        launched.continuation.finish()
        launch.install {}
        system.rejectNext = .photoBackup
        system.configureBackup(retry: later)
        let widget = Work(.widget)
        widget.holds = true
        scheduler.accountStarted([
            backup.unit(requests: [.photoBackup: later, .smartSearch: later, .libraryRefresh: .distantPast]),
            widget.unit(),
        ])
        #expect(system.pending[.photoBackup] == nil, "the OS refused the long request")
        await widget.waitForRun()
        #expect(system.pending[.photoBackup] == later, "the scan secures upload before export")
        cold.expire()
        #expect(await cold.end() == false)
        #expect(widget.stops == 1)
        #expect(backup.runs == 1, "the short visit ran after account restoration")

        #expect(system.pending[.photoBackup] == later, "the short window restores the long opportunity")
        #expect(Set(system.pending.keys) == [.photoBackup, .smartSearch, .libraryRefresh])
        #expect(system.pending[.libraryRefresh] == now.addingTimeInterval(BackgroundWorkScheduler.nextWindowDelay))

        scheduler.accountStarted([
            backup.unit(requests: [.photoBackup: .distantPast, .smartSearch: later, .libraryRefresh: .distantPast])
        ])
        system.retry = nil
        system.pending[.photoBackup] = now
        let sent = system.submissions.count
        #expect(await open(.libraryRefresh, of: scheduler).end() == true)
        #expect(system.pending[.photoBackup] == now)
        #expect(system.submissions.dropFirst(sent) == [.libraryRefresh])

        let held = AsyncStream<Void>.makeStream()
        system.configureBackup(retry: nil, deadline: {})
        system.delay = held.stream
        let beforeTimeout = system.submissions.count
        system.pending[.photoBackup] = nil
        #expect(await open(.libraryRefresh, of: scheduler).end() == true)
        held.continuation.finish()
        #expect(system.submissions.dropFirst(beforeTimeout).filter { $0 == .photoBackup }.count == 1)
        #expect(system.pending[.photoBackup] == .some(nil), "a missing upload is due without another delay")
        system.delay = nil
        system.configureBackup(retry: later)

        scheduler.accountStarted([backup.unit(requests: [.photoBackup: later, .smartSearch: nil])])
        #expect(system.pending[.smartSearch] == later, "unreadable demand keeps the existing opportunity")
        #expect(system.pending[.libraryRefresh] == nil, "confirmed off cancels the request")

        for state in [BackgroundWorkUnit.State.ready, .blocked] {
            backup.state = state
            let runs = backup.runs
            let attempts = system.submissions.count
            system.pending[.photoBackup] = nil
            system.rejectNext = .photoBackup
            #expect(await open(.photoBackup, of: scheduler).end() == true)
            #expect(backup.runs == runs + (state == .ready ? 1 : 0))
            #expect(system.pending[.photoBackup] == later, "a rejected replacement is restored even if blocked")
            #expect(system.submissions.dropFirst(attempts).filter { $0 == .photoBackup }.count == 2)
        }
        backup.state = .ready

        backup.end = .interrupted
        system.pending[.photoBackup] = nil
        let expired = open(.photoBackup, of: scheduler)
        #expect(system.pending[.photoBackup] == later, "pre-submitting the next window respects the delayed retry")
        expired.expire()
        #expect(await expired.end() == false)
        #expect(system.pending[.photoBackup] == later, "expiry does not advance a delayed retry")

        system.pending[.photoBackup] = nil
        system.rejectNext = .photoBackup
        let refused = open(.photoBackup, of: scheduler)
        refused.expire()
        #expect(await refused.end() == false)
        #expect(system.pending[.photoBackup] == later, "immediate expiry also restores a rejected request")

        system.backup = nil
        system.cancel(.photoBackup)
        scheduler.accountStarted([backup.unit(requests: [.libraryRefresh: later])])
        #expect(Set(system.pending.keys) == [.libraryRefresh], "work that is off now takes its requests back")

        scheduler.stop()
        #expect(system.pending.isEmpty)
        let submissionCount = system.submissions.count
        scheduler.requestWindows()
        let late = open(.photoBackup, of: scheduler)
        late.expire()
        #expect(await late.end() == false)
        #expect(system.submissions.count == submissionCount, "a closed account requests nothing")
    }

    @Test(arguments: [false, true])
    func aSecondLongWindowJoinsTheRoundAlreadyAtSearch(chargerExpires: Bool) async {
        let (accountWaits, accountWait) = AsyncStream<Void>.makeStream()
        let scheduler = makeScheduler(
            log: BackgroundWorkLog { if $1.hasPrefix("window.account") { accountWait.yield() } },
            expiryDeadline: { await waitUntilCancelled() })
        var windowsWithAccount = accountWaits.makeAsyncIterator()
        let backup = Work(.backup)
        let index = Work(.searchIndex)
        index.holds = true
        let search = index.unit()
        scheduler.accountStarted([
            backup.unit(),
            BackgroundWorkUnit(
                .searchIndex, needsLibrary: false,
                state: { $0 == .smartSearch ? .ready : .idle }, run: search.run),
        ])

        let charger = open(.smartSearch, of: scheduler)
        await index.waitForRun()
        await windowsWithAccount.next()
        let processing = open(.photoBackup, of: scheduler)
        await windowsWithAccount.next()
        if chargerExpires { charger.expire() } else { index.release() }

        #expect(await charger.end() == !chargerExpires)
        #expect(await processing.end() == true)
        #expect(backup.runs == 1, "an overlapping window must not return to a rank that already finished")
        #expect(index.runs == 1)
        #expect(index.stops == (chargerExpires ? 1 : 0), "the backup window does not grant charger-only work")
    }

    @Test func aRecurringMacBackupWakeGivesBackupAnotherTurnBeforeTheIndexFinishes() async throws {
        let scheduler = makeScheduler()
        let backup = Work(.backup)
        let index = Work(.searchIndex)
        index.holds = true
        let search = index.unit()
        scheduler.accountStarted([
            backup.unit(),
            BackgroundWorkUnit(
                .searchIndex, needsLibrary: false,
                state: { $0 == .smartSearch ? .ready : .idle }, run: search.run),
        ])

        let indexing = Task { await scheduler.run(.smartSearch) }
        defer {
            indexing.cancel()
            index.release()
        }
        await index.waitForRun()
        backup.state = .blocked
        #expect(await scheduler.run(.photoBackup, endsAfterBackup: true) == .deferred)
        #expect(index.stops == 0, "a blocked Mac backup leaves the index running")
        backup.state = .ready
        for _ in 0..<2 {
            let recurring = Task { await scheduler.run(.photoBackup, endsAfterBackup: true) }
            defer { recurring.cancel() }
            #expect(
                try await recurring.valueUntilCancelled() == .ran, "the native timer can run again before search ends")
            await index.waitForRun()
        }
        index.release()

        #expect(try await indexing.valueUntilCancelled() == .ran)
        #expect(backup.runs == 3)
        #expect(index.runsAndStops == [3, 2])
    }
}
