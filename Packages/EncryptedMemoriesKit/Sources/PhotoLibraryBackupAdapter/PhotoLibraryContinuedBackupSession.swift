import Foundation
import PhotosCore
import UploadCore

/// Carries the run that requested the continued processing task (#1108). A later round needs progress and due work.
/// The session reports the settled result once, or stops waiting when the expiry deadline is reached.
@MainActor
public final class PhotoLibraryContinuedBackupSession: ContinuedTaskSession {
    /// The longest wait for the carried pass to settle after an expiry. Measured stops took up to 5.6 s (#1108).
    public static let settlementWaitAfterExpiry: Duration = .seconds(5)
    public static let progressInterval: Duration = .seconds(1)
    static let progressLogInterval: Duration = .seconds(30)

    private let controller: PhotoLibraryBackupController
    private var pendingOutcome: (runID: String, updates: AsyncStream<BackupStatus>)?
    private let attempt: PhotoLibraryBackupWindowAttempt
    private let completion: BackgroundWindowCompletion
    private let report: @MainActor (ContinuedTaskCard) -> Void
    private let log: BackgroundWorkLog
    private let settlementWait: Duration
    private let progressInterval: Duration
    private var goal = PhotoLibraryContinuedBackupGoal()
    private var expiredAt: ContinuousClock.Instant?
    private var endWaiter: CheckedContinuation<Void, Never>?
    private var didEndWait = false
    private var settledStatus: BackupStatus?

    public init(
        controller: PhotoLibraryBackupController,
        submittedRunID: String,
        submittedOutcome: AsyncStream<BackupStatus>,
        completion: BackgroundWindowCompletion,
        protection: BackgroundBackupRunProtection = .shared,
        endShortGrace: @escaping @MainActor () -> Void,
        log: BackgroundWorkLog = .system,
        settlementWait: Duration = PhotoLibraryContinuedBackupSession.settlementWaitAfterExpiry,
        progressInterval: Duration = PhotoLibraryContinuedBackupSession.progressInterval,
        report: @escaping @MainActor (ContinuedTaskCard) -> Void
    ) {
        self.controller = controller
        pendingOutcome = (submittedRunID, submittedOutcome)
        self.completion = completion
        attempt = PhotoLibraryBackupWindowAttempt(
            owner: .iOSContinuedTask, protection: protection, endShortGrace: endShortGrace)
        self.log = log
        self.settlementWait = settlementWait
        self.progressInterval = progressInterval
        self.report = report
    }

    /// Runs the task to its one end.
    public func run() async {
        report(
            ContinuedTaskCard(
                progress: .init(completedUnitCount: 0, totalUnitCount: PhotoLibraryContinuedBackupGoal.scale),
                title: PhotoLibraryContinuedBackupCard.title,
                subtitle: PhotoLibraryContinuedBackupCard.preparingSubtitle))
        let reporter = Task { [weak self] in await self?.reportProgress() }
        let worker = Task { [weak self] in
            await self?.carryPasses()
            controller.continuedTaskRuns.withLock { $0 = false }
            self?.endWait()
        }
        await withCheckedContinuation { continuation in
            if didEndWait { continuation.resume() } else { endWaiter = continuation }
        }
        reporter.cancel()
        worker.cancel()
        pendingOutcome = nil
        let settled = settledStatus ?? BackupStatus()
        let progress = goal.update(status: settled, catalog: nil)
        let end = PhotoLibraryContinuedBackupEnd.after(
            goal: goal, settled: settled, didExpire: expiredAt != nil, backupRuns: controller.canRunBackup)
        let units =
            end == .completed
            ? BackupExecutionProgress(
                completedUnitCount: PhotoLibraryContinuedBackupGoal.scale,
                totalUnitCount: PhotoLibraryContinuedBackupGoal.scale) : progress.units
        report(
            ContinuedTaskCard(
                progress: units,
                title: PhotoLibraryContinuedBackupCard.finalTitle(after: end, settled: settled),
                subtitle: PhotoLibraryContinuedBackupCard.subtitle(
                    for: settled, goal: goal, didComplete: end.reportsSuccess)))
        log.notice(
            .photoBackup, "continued.end",
            [
                (.init("end"), .name(end)), (.init("success"), .flag(end.reportsSuccess)),
                (.init("expired"), .flag(expiredAt != nil)),
                (.init("waitMs"), expiredAt.map { .milliseconds(ContinuousClock.now - $0) } ?? .word("none")),
                (.init("settled"), .flag(settledStatus != nil)),
            ])
        await completion.finish(after: {}, deciding: { (end.windowOutcome, end.reportsSuccess) })
    }

    /// The OS expired the task, or the person stopped it on the system card. A pass that the person watches in the app
    /// keeps going; the end still waits, bounded, for the carried pass to settle.
    public func expire() {
        guard expiredAt == nil else { return }
        expiredAt = .now
        controller.continuedTaskRuns.withLock { $0 = false }
        completion.markExpired()
        attempt.expire()
        Task { [weak self, settlementWait] in
            try? await Task.sleep(for: settlementWait)
            self?.endWait()
        }
    }

    private func carryPasses() async {
        var requestedRunID = pendingOutcome?.runID
        while !Task.isCancelled {
            let carriedBefore = attempt.lastRunID
            let backedUpBefore = settledStatus?.backedUp ?? controller.status.backedUp
            settledStatus = nil
            if expiredAt == nil {
                let work = Task { [requestedRunID] in
                    await attempt.run(controller: controller, carrying: requestedRunID) { [self] runID in
                        if pendingOutcome?.runID != runID {
                            pendingOutcome = (runID, controller.runSettlement(runID))
                        }
                    }
                }
                attempt.work = work
                await work.value
                attempt.work = nil
            }
            guard !Task.isCancelled, let outcome = pendingOutcome else { return }
            pendingOutcome = nil
            var updates = outcome.updates.makeAsyncIterator()
            settledStatus = await updates.next()
            guard let settled = settledStatus else { return }
            _ = goal.update(status: settled, catalog: nil)
            guard expiredAt == nil, attempt.lastRunID != carriedBefore, controller.canRunBackup,
                settled.phase != .waitingForWiFi, settled.nextAttemptAt.map({ $0 <= Date() }) == true,
                settled.backedUp > backedUpBefore
            else { return }
            requestedRunID = nil
            log.notice(.photoBackup, "continued.nextPass")
        }
    }

    private func reportProgress() async {
        var lastLog: ContinuousClock.Instant?
        while !Task.isCancelled, !didEndWait {
            guard let runID = pendingOutcome?.runID, runID == controller.activeExecutionRunID else {
                try? await Task.sleep(for: progressInterval)
                continue
            }
            let status = controller.status
            let progress = goal.update(status: status, catalog: controller.lastCatalogProgress)
            report(
                ContinuedTaskCard(
                    progress: progress.units, title: PhotoLibraryContinuedBackupCard.title,
                    subtitle: PhotoLibraryContinuedBackupCard.subtitle(for: status, goal: goal)))
            if lastLog.map({ ContinuousClock.now - $0 >= Self.progressLogInterval }) ?? true {
                lastLog = .now
                log.notice(
                    .photoBackup, "continued.progress",
                    [
                        (.init("completedUnits"), .count(progress.units.completedUnitCount)),
                        (.init("backedUp"), progress.backedUp.map { .count($0) } ?? .word("none")),
                        (.init("goal"), progress.total.map { .count($0) } ?? .word("none")),
                    ])
            }
            try? await Task.sleep(for: progressInterval)
        }
    }

    private func endWait() {
        guard !didEndWait else { return }
        didEndWait = true
        endWaiter?.resume()
        endWaiter = nil
    }
}
