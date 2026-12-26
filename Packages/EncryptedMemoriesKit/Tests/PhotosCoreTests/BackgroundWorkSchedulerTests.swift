import Foundation
import Testing

@testable import PhotosCore

@Suite("Background work scheduler", .timeLimit(.minutes(1))) @MainActor
struct BackgroundWorkSchedulerTests {
    /// Work that a test holds, stops and lets finish. It records each run.
    @MainActor private final class Work {
        let rank: BackgroundWorkRank
        var state = BackgroundWorkUnit.State.ready
        var end = BackgroundWorkUnit.End.finished
        var holds = false
        var ignoresCancellation = false
        private(set) var runs = 0
        private(set) var stops = 0
        private let started = AsyncStream<Void>.makeStream()
        private var hold: CheckedContinuation<Void, Never>?

        init(_ rank: BackgroundWorkRank) { self.rank = rank }

        func unit(
            requests: [BackgroundWindowKind: Date] = [:],
            log: @escaping @MainActor (BackgroundWorkRank) -> Void = { _ in }
        ) -> BackgroundWorkUnit {
            BackgroundWorkUnit(
                rank, needsLibrary: false, requests: { requests }, state: { [self] _ in state },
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

        func submit(_ kind: BackgroundWindowKind, earliestBegin: Date?) {
            submissions.append(kind)
            pending[kind] = earliestBegin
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
        expiryDeadline: @escaping @Sendable () async -> Void = {}
    ) -> BackgroundWorkScheduler {
        BackgroundWorkScheduler(
            runtimeState: runtime, readiness: BackgroundAccountReadiness(), launch: launch, ledger: ledger,
            log: log, expiryDeadline: expiryDeadline)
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
        #expect(await scheduler.run(.smartSearch) == .deferred, "the backup still owes work")
        #expect(order == [.backup, .searchIndex, .searchIndex], "blocked work does not hold the next one back")

        index.state = .idle
        runtime.update { $0.network = LibraryNetworkState(isReachable: false) }
        #expect(await scheduler.run(.smartSearch) == .noNetwork)

        backup.state = .ready
        backup.end = .deferred
        #expect(await scheduler.run(.smartSearch) == .deferred, "work that is left and did not run is no run")

        backup.state = .idle
        #expect(await scheduler.run(.smartSearch) == .notNeeded)
    }

    @Test func workOfALowerRankStopsWhenHigherWorkCanRunAgainAndContinuesAfterIt() async {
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
        #expect(await window.value == .ran)
        #expect(order == [.searchIndex, .backup, .searchIndex])
        #expect(index.stops == 1)
    }

    @Test func workWhoseOwnStateClosesGivesTheWindowBackAndTheBackupKeepsItsPass() async throws {
        let scheduler = makeScheduler()
        let backup = Work(.backup)
        let thumbnails = Work(.thumbnails)
        backup.holds = true
        thumbnails.holds = true
        scheduler.accountStarted([backup.unit(), thumbnails.unit()])
        let window = Task { await scheduler.run(.smartSearch) }
        await backup.waitForRun()
        // Only this run holds. A backup that starts again ends by itself, and the window can end.
        backup.holds = false
        var changes = runtime.updates().makeAsyncIterator()
        _ = await changes.next()
        backup.state = .blocked
        runtime.update { $0.network = LibraryNetworkState(isReachable: false) }
        // The scheduler subscribed first, so it saw this change before the test does.
        _ = await changes.next()
        await Task.yield()
        runtime.update { $0.network = LibraryNetworkState() }
        backup.state = .ready
        backup.release()

        await thumbnails.waitForRun()
        thumbnails.state = .blocked
        runtime.update { $0.thermalLevel = .critical }
        // Work that does not stop fails the test at its time limit.
        #expect(try await window.valueUntilCancelled() == .deferred)
        #expect(thumbnails.stops == 1)
        #expect(backup.runs == 1, "a pass outlasts a short network change")
    }

    @Test func anExpiredWindowTellsTheSystemAlthoughItsWorkDoesNotStop() async {
        let scheduler = makeScheduler()
        let system = System()
        scheduler.requester = system
        let backup = Work(.backup)
        backup.holds = true
        backup.ignoresCancellation = true
        scheduler.accountStarted([backup.unit()])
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
        let (never, neverEnds) = AsyncStream<Void>.makeStream()
        defer { neverEnds.finish() }
        let scheduler = makeScheduler(
            log: BackgroundWorkLog { if $1.hasPrefix("window.account") { accountWait.yield() } },
            // The end of a window waits for its work here, not for the limit.
            expiryDeadline: { for await _ in never {} })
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
        let scheduler = makeScheduler()
        let system = System()
        scheduler.requester = system
        let later = Date(timeIntervalSinceNow: 3_600)
        system.pending[.photoBackup] = later
        let backup = Work(.backup)
        scheduler.accountStarted([
            backup.unit(requests: [.photoBackup: .distantPast, .smartSearch: later, .libraryRefresh: later])
        ])

        #expect(await open(.libraryRefresh, of: scheduler).end() == true)

        #expect(system.pending[.photoBackup] == later, "the short window leaves the long one alone")
        #expect(Set(system.pending.keys) == [.photoBackup, .smartSearch, .libraryRefresh])
        #expect(system.pending[.libraryRefresh] == later, "the end of a window asks for the time that the work needs")

        scheduler.accountStarted([backup.unit(requests: [.libraryRefresh: later])])
        scheduler.requestWindows()
        #expect(Set(system.pending.keys) == [.libraryRefresh], "work that is off now takes its requests back")

        scheduler.stop()
        #expect(system.pending.isEmpty)
        let submissions = system.submissions.count
        scheduler.requestWindows()
        let late = open(.photoBackup, of: scheduler)
        late.expire()
        #expect(await late.end() == false)
        #expect(system.submissions.count == submissions, "a closed account requests nothing")
    }

    @Test func theShortWindowDoesNotStartTheAccountInLowPowerMode() async {
        let scheduler = makeScheduler()
        var starts = 0
        launch.install { starts += 1 }
        runtime.update { $0.isLowPowerMode = true }
        #expect(await scheduler.run(.libraryRefresh) == .notNeeded)
        #expect(starts == 0)
    }
}
