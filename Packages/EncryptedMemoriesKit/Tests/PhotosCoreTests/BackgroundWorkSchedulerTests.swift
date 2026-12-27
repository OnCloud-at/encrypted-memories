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
            requests: [BackgroundWindowKind: Date] = [:], needsLibrary: Bool = false,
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
        let submitted = AsyncStream<BackgroundWindowKind>.makeStream()

        func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?) {
            submissions.append(kind)
            pending[kind] = earliestBegin
            submitted.continuation.yield(kind)
        }
        func cancel(_ kind: BackgroundWindowKind) { pending[kind] = nil }
        func pendingKinds() async -> Set<BackgroundWindowKind>? { Set(pending.keys) }
        func submissionsEnded() async {}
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
        let scheduler = makeScheduler()
        let backup = Work(.backup)
        let index = Work(.searchIndex)
        var order: [BackgroundWorkRank] = []
        scheduler.accountStarted([index.unit { order.append($0) }, backup.unit { order.append($0) }])
        #expect(await scheduler.run(.smartSearch) == .ran)
        #expect(order == [.backup, .searchIndex])

        backup.state = .blocked
        #expect(await scheduler.run(.smartSearch) == .ran, "the index ran while backup was blocked")
        #expect(order == [.backup, .searchIndex, .searchIndex], "blocked work does not hold the next one back")

        index.state = .idle
        runtime.update { $0.network = LibraryNetworkState(isReachable: false) }
        #expect(await scheduler.run(.smartSearch) == .deferred)

        backup.state = .ready
        backup.end = .interrupted
        #expect(await scheduler.run(.smartSearch) == .failed)

        backup.state = .idle
        #expect(await scheduler.run(.smartSearch) == .notNeeded)
    }

    @Test func workOfALowerRankStopsWhenHigherWorkCanRunAgainAndContinuesAfterIt() async throws {
        let scheduler = makeScheduler()
        let backup = Work(.backup)
        let index = Work(.searchIndex)
        backup.state = .blocked
        index.holds = true
        var order: [BackgroundWorkRank] = []
        scheduler.accountStarted([backup.unit { order.append($0) }, index.unit { order.append($0) }])
        let window = Task { await scheduler.run(.smartSearch) }
        await index.waitForRun()

        // The network returns. A change that does not concern the backup leaves the index alone.
        runtime.update { $0.isLowPowerMode = true }
        backup.state = .ready
        index.holds = false
        runtime.update { $0.isLowPowerMode = false }

        await backup.waitForRun()
        index.release()
        #expect(try await window.valueUntilCancelled() == .ran)
        #expect(order == [.searchIndex, .backup, .searchIndex])
        #expect(index.stops == 1)
    }

    @Test func aRunningUnitLosesItsGrantWhenItBecomesBlocked() async throws {
        let scheduler = makeScheduler()
        let backup = Work(.backup)
        let thumbnails = Work(.thumbnails)
        backup.holds = true
        thumbnails.holds = true
        let (reads, read) = AsyncStream<BackgroundWorkUnit.State>.makeStream()
        let pass = backup.unit()
        scheduler.accountStarted([
            pass,
            BackgroundWorkUnit(
                .thumbnails, needsLibrary: false,
                state: { _ in
                    read.yield(thumbnails.state)
                    return thumbnails.state
                },
                run: thumbnails.unit().run),
        ])
        let window = Task { await scheduler.run(.smartSearch) }
        await backup.waitForRun()
        // Only this run holds. A backup that starts again ends by itself, and the window can end.
        backup.holds = false
        backup.release()

        await thumbnails.waitForRun()
        thumbnails.state = .blocked
        runtime.update { $0.thermalLevel = .critical }
        // Work that does not stop fails the test at its time limit.
        for await state in reads where state == .blocked { break }
        #expect(try await window.valueUntilCancelled() == .ran)
        #expect(thumbnails.stops == 1)
    }

    @Test func aShortWindowRenewsTheWidgetDuringALongBackup() async throws {
        runtime.update { $0.executionOpportunity = .backgroundPermitted }
        let scheduler = makeScheduler()
        let pass = Work(.backup)
        let widget = Work(.widget)
        pass.holds = true
        scheduler.accountStarted([
            BackgroundWorkUnit(
                .backup, needsLibrary: false, state: { $0 == .libraryRefresh ? .blocked : .ready },
                run: pass.unit().run),
            widget.unit(),
        ])
        let long = Task { await scheduler.run(.photoBackup) }
        await pass.waitForRun()

        #expect(await scheduler.run(.libraryRefresh) == .ran)
        #expect(widget.runs == 1)
        #expect(pass.runsAndStops == [1, 0])
        long.cancel()
        _ = try await long.valueUntilCancelled()
    }

    @Test func libraryReadinessTimeoutGivesAnIndependentUnitItsTurn() async {
        let scheduler = makeScheduler()
        let timeline = Work(.timeline)
        let widget = Work(.widget)
        scheduler.accountStarted([timeline.unit(needsLibrary: true), widget.unit()]) {
            await waitUntilCancelled()
        }
        defer { scheduler.stop() }

        #expect(await scheduler.run(.libraryRefresh) == .ran)
        #expect(timeline.runs == 0)
        #expect(widget.runs == 1)
    }

    @Test func anExpiredWindowTellsTheSystemAlthoughItsWorkDoesNotStop() async {
        let scheduler = makeScheduler()
        let system = System()
        scheduler.requester = system
        let backup = Work(.backup)
        backup.holds = true
        backup.ignoresCancellation = true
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

    @Test func aWindowRequestsItsNextOneAndNeverMovesTheOthers() async {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let scheduler = makeScheduler(now: { now })
        let system = System()
        scheduler.requester = system
        let later = now.addingTimeInterval(3_600)
        system.pending[.photoBackup] = later
        scheduler.requestWindows()
        #expect(system.pending[.photoBackup] == later, "an unopened account keeps its pending request")
        let backup = Work(.backup)
        scheduler.accountStarted([
            backup.unit(requests: [.photoBackup: later, .smartSearch: later, .libraryRefresh: .distantPast])
        ])

        var submissions = system.submitted.stream.makeAsyncIterator()
        while let kind = await submissions.next(), kind != .smartSearch {}
        backup.state = .idle
        #expect(await open(.libraryRefresh, of: scheduler).end() == true)
        backup.state = .ready

        #expect(system.pending[.photoBackup] == later, "the short window leaves the long one alone")
        #expect(Set(system.pending.keys) == [.photoBackup, .smartSearch, .libraryRefresh])
        #expect(system.pending[.libraryRefresh] == now.addingTimeInterval(BackgroundWorkScheduler.nextWindowDelay))

        backup.end = .interrupted
        let expired = open(.photoBackup, of: scheduler)
        #expect(system.pending[.photoBackup] == later, "pre-submitting the next window respects the delayed retry")
        expired.expire()
        #expect(await expired.end() == false)
        #expect(system.pending[.photoBackup] == later, "expiry does not advance a delayed retry")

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

    @Test func theShortWindowDoesNotStartTheAccountInLowPowerMode() async {
        let scheduler = makeScheduler()
        var starts = 0
        launch.install { starts += 1 }
        runtime.update { $0.isLowPowerMode = true }
        #expect(await scheduler.run(.libraryRefresh) == .deferred)
        #expect(starts == 0)
    }
}
