import Foundation
import XCTest

@testable import UploadCore

/// The row's calm behaviour (#1769): a background step (scanning, checking) becomes the headline only after
/// it ran without a break for 2.5 s; visible states and terminal changes apply immediately; number updates
/// stay live while a headline is held. Clock is injected, so every assertion is deterministic - no sleeps.
final class BackupStatusStabilizerTests: XCTestCase {
    private func t(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    private func checking(
        value: Int = 0, total: Int = 100, fraction: Double = 0, remaining: Int = 0
    ) -> BackupStatusPresentation {
        var p = BackupStatusPresentation(
            headlineKey: "backup.phase_checking", isActive: true, accessory: .activity,
            progressFraction: fraction, backedUp: value, total: total)
        p.remainingCount = remaining
        return p
    }

    private func uploading(value: Int = 0, total: Int = 100, fraction: Double = 0) -> BackupStatusPresentation {
        BackupStatusPresentation(
            headlineKey: "backup.phase_uploading", isActive: true, accessory: .activity,
            progressFraction: fraction, backedUp: value, total: total)
    }

    private func completed(value: Int = 0, total: Int = 0) -> BackupStatusPresentation {
        BackupStatusPresentation(
            headlineKey: "backup.phase_completed", isActive: false, accessory: .success,
            progressFraction: nil, backedUp: value, total: total)
    }

    /// The person's own pause.
    private func paused(value: Int = 10, total: Int = 100) -> BackupStatusPresentation {
        var p = policyPaused(value: value, total: total)
        p.isUserPaused = true
        return p
    }

    /// A pause that the system causes, for example while the network is away.
    private func policyPaused(value: Int = 10, total: Int = 100) -> BackupStatusPresentation {
        BackupStatusPresentation(
            headlineKey: "backup.phase_paused", isActive: false, accessory: .paused,
            progressFraction: 0.1, backedUp: value, total: total)
    }

    /// A resting photo status that asks the person, as the card shows it between passes.
    private func attention() -> BackupStatusPresentation {
        var resting = BackupStatusPresentation(
            headlineKey: "backup.phase_attention", isActive: false, accessory: .attention,
            progressFraction: nil, backedUp: 69_500, total: 69_529, attentionCount: 27)
        resting.photoTotalIsKnown = true
        return resting
    }

    /// The scan of a foreground pass: active, with a photo total that the scan has not confirmed yet.
    private func scanning() -> BackupStatusPresentation {
        var scan = BackupStatusPresentation(
            headlineKey: "backup.phase_scanning", isActive: true, accessory: .activity, progressFraction: nil)
        scan.photoTotalIsKnown = false
        return scan
    }

    /// A background scan with its own live numbers, as the runner reports it mid-pass.
    private func scan(value: Int, fraction: Double, remaining: Int = 0) -> BackupStatusPresentation {
        var p = scanning()
        p.backedUp = value
        p.progressFraction = fraction
        p.remainingCount = remaining
        return p
    }

    /// A resting "needs attention" state with every detail field set, as the card shows it between passes.
    private func restingAttention() -> BackupStatusPresentation {
        var p = BackupStatusPresentation(
            headlineKey: "backup.phase_attention", isActive: false, accessory: .attention,
            progressFraction: nil, backedUp: 100, total: 200, attentionCount: 3,
            waitingCount: 2, nextAttemptAt: t(500))
        p.photoTotalIsKnown = true
        p.photoGroups = BackupPhotoGroupCounts()
        p.photoGroups?.backedUp = 100
        p.photoGroups?.other = 4
        p.showsLargeBackupHint = true
        p.remainingCount = 5
        p.uploadSpeedBytesPerSecond = 999
        return p
    }

    /// A resting "waiting" state with its detail fields set.
    private func restingWaiting() -> BackupStatusPresentation {
        var p = BackupStatusPresentation(
            headlineKey: "backup.phase_waiting", isActive: false, accessory: .waiting,
            progressFraction: nil, backedUp: 100, total: 200, waitingCount: 7,
            nextAttemptAt: t(600))
        p.photoTotalIsKnown = true
        p.photoGroups = BackupPhotoGroupCounts()
        p.photoGroups?.waiting = 7
        return p
    }

    /// A resting "completed" state with its detail fields set.
    private func restingCompleted() -> BackupStatusPresentation {
        var p = completed(value: 200, total: 200)
        p.photoTotalIsKnown = true
        p.photoGroups = BackupPhotoGroupCounts()
        p.photoGroups?.backedUp = 200
        p.listsFinalRows = true
        return p
    }

    /// A foreground pass without work (#1706) makes the status active for about 0.4 s. The row keeps its resting
    /// state, so the warning icon never changes to the spinning arrow and back: a background step needs 2.5 s.
    func testAShortPassWithoutWorkNeverShowsActivityOverARestingState() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(attention(), now: t(0))

        let started = s.ingest(scanning(), now: t(18))
        XCTAssertEqual(started.display.accessory, .attention, "a pass that just started must not show activity")
        XCTAssertFalse(started.display.isActive)
        XCTAssertEqual(started.wakeAt, t(20.5), "one wake at the end of the background delay")

        let ended = s.ingest(attention(), now: t(18.4))
        XCTAssertEqual(ended.display.accessory, .attention)
        XCTAssertNil(ended.wakeAt)

        let woken = s.wake(now: t(20.5))
        XCTAssertEqual(woken.display.accessory, .attention, "the wake finds the pass over and keeps the rest state")
        XCTAssertNil(woken.wakeAt)

        // The next short pass starts its own delay.
        let next = s.ingest(scanning(), now: t(36))
        XCTAssertEqual(next.display.accessory, .attention)
        XCTAssertEqual(next.wakeAt, t(38.5))
    }

    /// A visible active pass that runs longer than the entry delay shows its activity once the delay ends;
    /// leaving it stays immediate.
    func testAPassLongerThanTheEntryDelayShowsActivityAndEndsAtOnce() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(attention(), now: t(0))

        _ = s.ingest(uploading(value: 0), now: t(10))
        let running = s.ingest(uploading(value: 1), now: t(10.5))
        XCTAssertEqual(running.display.accessory, .attention)
        XCTAssertEqual(running.wakeAt, t(11), "a newer active status keeps the start of the delay")

        let shown = s.wake(now: t(11))
        XCTAssertEqual(shown.display.accessory, .activity)
        XCTAssertEqual(shown.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(shown.display.backedUp, 1, "the newest active status shows")
        XCTAssertNil(shown.wakeAt)

        let done = s.ingest(attention(), now: t(11.1))
        XCTAssertEqual(done.display.accessory, .attention, "leaving the active state is never delayed")
        XCTAssertNil(done.wakeAt)
    }

    /// A screen that closes drops its wake (#1706). When it opens again during a later short pass, that pass waits the
    /// full entry delay and does not reuse the start of the pass that ran when the screen closed.
    func testACancelledEntryWaitStartsAgainForTheNextActiveStatus() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(attention(), now: t(0))
        _ = s.ingest(uploading(), now: t(18))

        s.cancelPendingEntry()
        let reopened = s.ingest(uploading(), now: t(36))

        XCTAssertEqual(reopened.display.accessory, .attention, "a new pass waits again")
        XCTAssertEqual(reopened.wakeAt, t(37))
    }

    /// #1769: a background step that flaps back to a visible state within 2.5 s never becomes the headline -
    /// also when the previous state was uploading with its count. The count and the bar stay live meanwhile.
    func testABackgroundStepNeverReplacesAVisibleStateBeforeTheDelay() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(uploading(value: 5, total: 100, fraction: 0.05), now: t(0))

        var scanTick = checking(value: 6, total: 100, fraction: 0.06)
        scanTick.uploadSpeedBytesPerSecond = 2048
        let held = s.ingest(scanTick, now: t(10))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(held.display.backedUp, 6, "the count stays live while the headline is held")
        XCTAssertEqual(held.display.progressFraction, 0.06, "the progress bar stays live")
        XCTAssertEqual(held.display.uploadSpeedBytesPerSecond, 2048, "the speed stays live")
        XCTAssertEqual(held.wakeAt, t(12.5))

        let longer = s.ingest(checking(value: 7, total: 100, fraction: 0.07), now: t(12))
        XCTAssertEqual(longer.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(longer.wakeAt, t(12.5), "the run continues, the delay does not restart")

        let returned = s.ingest(uploading(value: 8, total: 100, fraction: 0.08), now: t(12.4))
        XCTAssertEqual(returned.display.headlineKey, "backup.phase_uploading")
        XCTAssertNil(returned.wakeAt, "a visible state ends the background run at once")

        let woken = s.wake(now: t(12.5))
        XCTAssertEqual(woken.display.headlineKey, "backup.phase_uploading", "the headline never changed to checking")
        XCTAssertNil(woken.wakeAt)
    }

    /// #1769: a background step that runs without a break for 2.5 s becomes the headline, also over an
    /// uploading state; the next background headline inside the visible run still dwells.
    func testABackgroundStepLongerThanTheDelayBecomesTheHeadline() {
        var s = BackupStatusStabilizer(dwell: 1.0, backgroundVisibleAfter: 2.5)
        _ = s.ingest(uploading(), now: t(0))

        let held = s.ingest(checking(), now: t(10))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(held.wakeAt, t(12.5))

        let shown = s.wake(now: t(12.5))
        XCTAssertEqual(shown.display.headlineKey, "backup.phase_checking")
        XCTAssertNil(shown.wakeAt)

        let next = s.ingest(scanning(), now: t(13))
        XCTAssertEqual(next.display.headlineKey, "backup.phase_checking", "the next background headline dwells")
        XCTAssertEqual(next.wakeAt, t(13.5), "subtitle applied at 12.5 plus dwell 1.0")

        let switched = s.wake(now: t(13.5))
        XCTAssertEqual(switched.display.headlineKey, "backup.phase_scanning")
        XCTAssertNil(switched.wakeAt)
    }

    /// #1769: pause, problem and finished apply at once, also over a visible background step.
    func testPauseProblemAndFinishedApplyAtOnceOverABackgroundStep() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(checking(), now: t(0))

        let pausedNow = s.ingest(paused(), now: t(0.5))
        XCTAssertEqual(pausedNow.display.headlineKey, "backup.phase_paused")
        XCTAssertEqual(pausedNow.display.accessory, .paused)
        XCTAssertNil(pausedNow.wakeAt, "a pause never waits")

        let problem = s.ingest(attention(), now: t(1))
        XCTAssertEqual(problem.display.accessory, .attention, "a problem never waits")
        XCTAssertNil(problem.wakeAt)

        let done = s.ingest(completed(), now: t(1.5))
        XCTAssertEqual(done.display.headlineKey, "backup.phase_completed", "finished never waits")
        XCTAssertNil(done.wakeAt)
    }

    /// While a background step is held back, the whole resting presentation stays -
    /// headline, icon, detail fields, total - and only the live numbers and the knowledge gate follow
    /// the scan.
    func testAShortScanKeepsEveryDetailFieldOfTheRestingState() {
        for rest in [restingAttention(), restingWaiting(), restingCompleted()] {
            var rest = rest
            rest.remainingCount = 5
            var s = BackupStatusStabilizer(dwell: 1.2)
            _ = s.ingest(rest, now: t(0))
            let incoming = scan(value: 101, fraction: 0.5, remaining: 0)

            let held = s.ingest(incoming, now: t(10))
            let d = held.display
            XCTAssertEqual(d.headlineKey, rest.headlineKey, "\(rest.headlineKey): headline kept")
            XCTAssertEqual(d.accessory, rest.accessory)
            XCTAssertEqual(d.isActive, rest.isActive)
            XCTAssertEqual(d.attentionCount, rest.attentionCount, "attention action kept")
            XCTAssertEqual(d.waitingCount, rest.waitingCount, "waiting detail kept")
            XCTAssertEqual(d.nextAttemptAt, rest.nextAttemptAt, "retry time kept")
            XCTAssertEqual(d.photoGroups, rest.photoGroups, "photo counts kept")
            XCTAssertEqual(d.total, rest.total, "subtitle total kept")
            XCTAssertEqual(d.showsLargeBackupHint, rest.showsLargeBackupHint)
            XCTAssertEqual(d.listsFinalRows, rest.listsFinalRows)
            XCTAssertEqual(d.backedUp, rest.backedUp, "a resting row keeps its photo count")
            XCTAssertEqual(d.remainingCount, incoming.remainingCount, "the remaining count follows the scan")
            XCTAssertEqual(d.progressFraction, incoming.progressFraction, "the progress fraction follows the scan")
            XCTAssertEqual(d.photoTotalIsKnown, incoming.photoTotalIsKnown, "the knowledge gate follows the scan")
            XCTAssertEqual(held.wakeAt, t(12.5))
        }
    }

    /// A resting completed row counts photos; a short scan's queue count (much smaller)
    /// must not replace it while the background step is held.
    func testABackgroundHoldKeepsTheRestingPhotoCount() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        var rest = completed(value: 500, total: 500)
        rest.photoTotalIsKnown = true
        rest.photoGroups = BackupPhotoGroupCounts()
        rest.photoGroups?.backedUp = 500
        _ = s.ingest(rest, now: t(0))

        let held = s.ingest(scan(value: 3, fraction: 0.5), now: t(10))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_completed")
        XCTAssertEqual(held.display.backedUp, 500, "the photo count stays, not the queue count")
        XCTAssertEqual(held.display.total, 500)
        XCTAssertEqual(held.wakeAt, t(12.5))
    }

    /// Leaving the paused state applies at once - after Resume the first scan (photo total
    /// still unknown, as in production) shows immediately. When the scan ends and uploading arrives with a
    /// known total, the knowledge change updates the numbers and the bar at once but never skips the dwell
    /// of the headline.
    func testLeavingThePausedStateAppliesAtOnceAndTheNextHeadlineDwells() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(paused(), now: t(0))

        let resumed = s.ingest(scanning(), now: t(0.5))
        XCTAssertEqual(resumed.display.headlineKey, "backup.phase_scanning")
        XCTAssertEqual(resumed.display.accessory, .activity)
        XCTAssertNil(resumed.wakeAt, "leaving paused never waits")

        var upload = uploading(value: 1, total: 100, fraction: 0.01)
        upload.photoTotalIsKnown = true
        let held = s.ingest(upload, now: t(0.6))
        XCTAssertEqual(
            held.display.headlineKey, "backup.phase_scanning", "knowledge change does not skip the dwell")
        XCTAssertEqual(held.display.photoTotalIsKnown, true, "the knowledge gate for the bar updates at once")
        XCTAssertEqual(held.display.progressFraction, 0.01, "the bar follows at once")
        XCTAssertEqual(held.display.backedUp, 1, "the count follows at once")
        XCTAssertEqual(held.wakeAt, t(1.7), "subtitle applied at 0.5 plus dwell 1.2")

        let shown = s.wake(now: t(1.7))
        XCTAssertEqual(shown.display.headlineKey, "backup.phase_uploading")
        XCTAssertNil(shown.wakeAt)
    }

    /// A pause that the system causes (the network is away for a moment) is not the person's pause.
    /// It keeps the entry delay against a status that is checking, so a flap of the network never shows
    /// "Paused, Checking, Paused".
    func testASystemPauseNeverFlapsToCheckingWithinTheEntryDelay() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(policyPaused(), now: t(0))

        let back = s.ingest(checking(remaining: 4), now: t(0.2))
        XCTAssertEqual(back.display.headlineKey, "backup.phase_paused", "the network returns: checking waits")
        XCTAssertEqual(back.wakeAt, t(1.2), "one second of work left, as before the stabilizer split")

        let gone = s.ingest(policyPaused(), now: t(0.5))
        XCTAssertEqual(gone.display.headlineKey, "backup.phase_paused")
        XCTAssertNil(gone.wakeAt)

        let again = s.ingest(checking(remaining: 4), now: t(0.7))
        XCTAssertEqual(again.display.headlineKey, "backup.phase_paused")
        XCTAssertEqual(again.wakeAt, t(1.7), "every flap starts a fresh wait")

        let flap = s.ingest(policyPaused(), now: t(1.1))
        XCTAssertEqual(flap.display.headlineKey, "backup.phase_paused")

        let uploadsAgain = s.ingest(uploading(), now: t(2.0))
        XCTAssertEqual(uploadsAgain.display.headlineKey, "backup.phase_paused", "an active status waits too")
        XCTAssertEqual(uploadsAgain.wakeAt, t(3.0))
    }

    func testCompletedStatusClearsAsSoonAsWorkIsKnown() {
        for work in [uploading(), checking(remaining: 3), scan(value: 0, fraction: 0, remaining: 3)] {
            var stabilizer = BackupStatusStabilizer()
            _ = stabilizer.ingest(restingCompleted(), now: t(0))

            let decision = stabilizer.ingest(work, now: t(5))
            XCTAssertEqual(decision.display, work, work.headlineKey)
            XCTAssertNil(decision.wakeAt)
        }
    }

    func testCompletedStatusClearsForBlockedRetriesAndSourceRechecks() {
        var blocked = BackupSyncProgress()
        blocked.isRunning = true
        blocked.blocked = 1
        blocked.outstanding = BackupOutstandingSnapshot(count: 1, issue: .remoteDraft)
        var recheck = BackupSyncProgress()
        recheck.isRunning = true
        recheck.pendingSourceRechecks = 1
        recheck.outstanding = BackupOutstandingSnapshot(count: 1, issue: .sourceMissing)

        for (progress, runningHeadline) in [
            (blocked, "backup.phase_checking"), (recheck, "backup.phase_checking_photos"),
        ] {
            for isScanning in [false, true] {
                let status = BackupStatus(progress: progress, isScanning: isScanning)
                let work = BackupStatusPresentation(status)
                XCTAssertEqual(work.headlineKey, isScanning ? "backup.phase_scanning" : runningHeadline)
                XCTAssertEqual(work.remainingCount, 0)
                var stabilizer = BackupStatusStabilizer()
                _ = stabilizer.ingest(restingCompleted(), now: t(0))

                let decision = stabilizer.ingest(work, now: t(0.1))
                XCTAssertEqual(decision.display, work, work.headlineKey)
                XCTAssertNil(decision.wakeAt)
            }
        }
    }

    func testAQuickNewUploadLeavesAndReturnsToCompleted() {
        var progress = BackupSyncProgress()
        progress.total = 2
        progress.alreadyBackedUp = 2
        let before = BackupStatusPresentation(BackupStatus(progress: progress, isScanning: false))
        progress.total = 3
        progress.isRunning = true
        progress.uploading = 1
        let active = BackupStatusPresentation(BackupStatus(progress: progress, isScanning: false))
        progress.isRunning = false
        progress.uploading = 0
        progress.uploaded = 1
        let after = BackupStatusPresentation(BackupStatus(progress: progress, isScanning: false))

        var stabilizer = BackupStatusStabilizer()
        XCTAssertEqual(stabilizer.ingest(before, now: t(0)).display.accessory, .success)
        let upload = stabilizer.ingest(active, now: t(0.1))
        XCTAssertEqual(upload.display.headlineKey, "backup.phase_uploading")
        XCTAssertNil(upload.wakeAt)
        let finished = stabilizer.ingest(after, now: t(0.3))
        XCTAssertEqual(finished.display.accessory, .success)
        XCTAssertEqual(finished.display.backedUp, 3)
        XCTAssertNil(finished.wakeAt)
    }

    func testCompletedStatusClearsWhenAScanHasOnlyFailedRowsToRetry() {
        var progress = BackupSyncProgress()
        progress.isRunning = true
        progress.total = 1
        progress.failed = 1
        progress.relaunchRetries = 1
        let status = BackupStatus(progress: progress, isScanning: true)
        XCTAssertEqual(status.phase, .scanning)
        XCTAssertEqual(status.remainingCount, 0)
        let scan = BackupStatusPresentation(status)
        var stabilizer = BackupStatusStabilizer()
        XCTAssertEqual(stabilizer.ingest(restingCompleted(), now: t(0)).display.accessory, .success)

        let decision = stabilizer.ingest(scan, now: t(0.1))
        XCTAssertEqual(decision.display, scan)
        XCTAssertNil(decision.wakeAt)
    }

    /// A background step with known work replaces an attention or waiting row after the entry delay.
    func testARestingRowGivesWayToCheckingWithWorkAfterAtMostOneSecond() {
        for rest in [restingAttention(), restingWaiting()] {
            let newRows = rest.remainingCount + 3
            for step in [checking(remaining: newRows), scan(value: 0, fraction: 0, remaining: newRows)] {
                var s = BackupStatusStabilizer(dwell: 1.2)
                _ = s.ingest(rest, now: t(0))

                let held = s.ingest(step, now: t(5))
                XCTAssertEqual(held.display.headlineKey, rest.headlineKey, "\(rest.headlineKey): held for the delay")
                XCTAssertEqual(held.display, rest, "the row shows the whole resting state while the step waits")
                XCTAssertEqual(held.wakeAt, t(6), "\(rest.headlineKey) -> \(step.headlineKey): at most 1.0 s")

                let shown = s.wake(now: t(6))
                XCTAssertEqual(shown.display.headlineKey, step.headlineKey)
                XCTAssertNil(shown.wakeAt)
            }
        }
    }

    /// Rows that already wait (for the network, for a retry) are no new work. A re-scan of an unchanged
    /// library reports them in its remaining count; it keeps the resting row for the long delay, so a short re-scan
    /// never shows "Scanning" and reverts. A scan with more rows than the resting row knew shows after 1.0 s.
    func testAShortRescanOverWaitingRowsNeverShowsScanning() {
        var rest = restingWaiting()
        rest.remainingCount = 5
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(rest, now: t(0))

        let held = s.ingest(scan(value: 0, fraction: 0, remaining: 5), now: t(5))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_waiting")
        XCTAssertEqual(held.wakeAt, t(7.5), "the same rows are no new work: the long delay")

        let over = s.ingest(rest, now: t(6.2))
        XCTAssertEqual(over.display.headlineKey, "backup.phase_waiting", "the scan ended before it showed")
        XCTAssertNil(over.wakeAt)

        var s2 = BackupStatusStabilizer(dwell: 1.2)
        _ = s2.ingest(rest, now: t(0))
        let more = s2.ingest(scan(value: 0, fraction: 0, remaining: 6), now: t(5))
        XCTAssertEqual(more.wakeAt, t(6), "one new row is known work")
    }

    /// While uploading keeps arriving without a resting status in between, the entry wait keeps its start, also
    /// across a held step without known work: two seconds of continuous activity show the upload at once. A resting
    /// status ends the wait.
    func testContinuousActivityKeepsTheEntryWaitAcrossAHeldNoWorkStep() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        let rest = restingWaiting()
        _ = s.ingest(rest, now: t(0))
        XCTAssertEqual(s.ingest(uploading(), now: t(0)).wakeAt, t(1))
        XCTAssertEqual(s.ingest(scanning(), now: t(0.3)).display.headlineKey, rest.headlineKey)

        let again = s.ingest(uploading(value: 2), now: t(2))
        XCTAssertEqual(again.display.headlineKey, "backup.phase_uploading", "the wait from 0 s is long over")
        XCTAssertNil(again.wakeAt)
    }

    /// A checking step with no work left (the app only looks) keeps the resting row up to 2.5 s.
    func testARestingRowKeepsItsHeadlineForUpToTwoAndAHalfSecondsWhenNoWorkIsLeft() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(restingCompleted(), now: t(0))

        let held = s.ingest(checking(remaining: 0), now: t(5))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_completed")
        XCTAssertEqual(held.wakeAt, t(7.5))
    }

    /// An upload that follows a held scan with known work keeps the start of the entry wait.
    func testUploadingAfterAHeldScanWithWorkSharesTheEntryDelay() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        let rest = restingWaiting()
        _ = s.ingest(rest, now: t(0))
        _ = s.ingest(scan(value: 0, fraction: 0, remaining: rest.remainingCount + 3), now: t(5))

        let upload = s.ingest(uploading(value: 1, total: 100), now: t(5.6))
        XCTAssertEqual(upload.display, rest)
        XCTAssertEqual(upload.wakeAt, t(6), "the wait started when the work first arrived")

        let shown = s.wake(now: t(6))
        XCTAssertEqual(shown.display.headlineKey, "backup.phase_uploading")
    }

    /// A step without known work does not start the entry wait. A tiny upload that arrives at 0.95 s
    /// and ends at 1.1 s must never show "Uploading": it waits its own full second.
    func testATinyUploadAfterAStepWithoutWorkNeverShows() {
        for step in [checking(remaining: 0), scanning()] {
            var s = BackupStatusStabilizer(dwell: 1.2)
            let rest = restingWaiting()
            _ = s.ingest(rest, now: t(0))
            _ = s.ingest(step, now: t(0))

            let blip = s.ingest(uploading(value: 1, total: 100), now: t(0.95))
            XCTAssertEqual(blip.display.headlineKey, rest.headlineKey)
            XCTAssertEqual(blip.wakeAt, t(1.95), "the upload waits its own full entry delay")

            let over = s.ingest(rest, now: t(1.1))
            XCTAssertEqual(over.display, rest, "\(step.headlineKey): no blip")
            XCTAssertNil(over.wakeAt)
        }
    }

    /// A pause that the system causes can turn into the person's own pause: the user pause is not active, applies at
    /// once and carries its flag, so the next status after Resume leaves it at once.
    func testASystemPauseThatEndsInTheUsersPauseApplies() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(policyPaused(), now: t(0))

        let byPerson = s.ingest(paused(), now: t(0.3))
        XCTAssertTrue(byPerson.display.isUserPaused)
        XCTAssertNil(byPerson.wakeAt)

        let resumed = s.ingest(checking(remaining: 3), now: t(0.4))
        XCTAssertEqual(resumed.display.headlineKey, "backup.phase_checking", "the person's Resume never waits")
    }

    /// A parked shrinking total must not survive a headline swap (#1769): totals 100, 80, 120 at the swap, then 80
    /// again must wait their own quiet period.
    func testAParkedTotalNeverSurvivesAHeadlineSwap() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(uploading(value: 50, total: 100), now: t(0))
        let parked = s.ingest(checking(value: 50, total: 80), now: t(1))
        XCTAssertEqual(parked.display.total, 100)
        XCTAssertEqual(parked.wakeAt, t(3.5))

        let swapped = s.ingest(checking(value: 50, total: 120), now: t(3.5))
        XCTAssertEqual(swapped.display.headlineKey, "backup.phase_checking")
        XCTAssertEqual(swapped.display.total, 120)

        let again = s.ingest(checking(value: 50, total: 80), now: t(3.6))
        XCTAssertEqual(again.display.total, 120, "the 80 waits its own quiet period")
        XCTAssertEqual(again.wakeAt, t(6.1))
    }

    /// A scan can start while a drain uploads. The scan has no speed, so the held uploading row
    /// keeps its last speed; a speed that the incoming status reports still replaces it, and the headline switch
    /// shows the speed of the new headline.
    func testAHeldUploadingRowKeepsItsLastSpeedWhileAScanHasNone() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        var upload = uploading(value: 5, total: 100, fraction: 0.05)
        upload.uploadSpeedBytesPerSecond = 3_200_000
        _ = s.ingest(upload, now: t(0))

        let held = s.ingest(scan(value: 6, fraction: 0.06), now: t(10))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(held.display.uploadSpeedBytesPerSecond, 3_200_000, "the scan has no speed to report")

        var faster = checking(value: 7, total: 100, fraction: 0.07)
        faster.uploadSpeedBytesPerSecond = 4_100_000
        XCTAssertEqual(s.ingest(faster, now: t(11)).display.uploadSpeedBytesPerSecond, 4_100_000)

        let switched = s.wake(now: t(12.5))
        XCTAssertEqual(switched.display.headlineKey, "backup.phase_checking")
        XCTAssertEqual(switched.display.uploadSpeedBytesPerSecond, 4_100_000)
    }

    /// A dropped wake ends the quiet period of a parked total too (#1769): the next shrinking total starts a
    /// fresh quiet period.
    func testACancelledWaitRestartsTheQuietPeriodOfAShrinkingTotal() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(uploading(value: 50, total: 100), now: t(0))
        XCTAssertEqual(s.ingest(uploading(value: 50, total: 80), now: t(1)).wakeAt, t(3.5))

        s.cancelPendingEntry()
        let again = s.ingest(uploading(value: 50, total: 80), now: t(2))

        XCTAssertEqual(again.display.total, 100)
        XCTAssertEqual(again.wakeAt, t(4.5))
    }

    /// A parked total dies with the active state: after a resting state in between, the same shrinking total waits
    /// its full quiet period again.
    func testAParkedTotalNeverSurvivesARestingStateInBetween() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(uploading(value: 50, total: 100), now: t(0))
        XCTAssertEqual(s.ingest(uploading(value: 50, total: 80), now: t(1)).wakeAt, t(3.5))
        _ = s.ingest(completed(value: 100, total: 100), now: t(2))
        _ = s.ingest(uploading(value: 50, total: 100), now: t(10))

        let shrinking = s.ingest(uploading(value: 50, total: 80), now: t(11.5))
        XCTAssertEqual(shrinking.display.total, 100)
        XCTAssertEqual(shrinking.wakeAt, t(14))
    }

    /// A shrinking total during a background hold still waits for its quiet period (latestTotal), and the
    /// quiet deadline does not restart per tick; the headline switch and the new total arrive together.
    func testAShrinkingTotalDuringABackgroundHoldCoalesces() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(uploading(value: 50, total: 100, fraction: 0.5), now: t(0))

        let held = s.ingest(checking(value: 51, total: 80, fraction: 0.6), now: t(10))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(held.display.total, 100, "the shrinking total waits for quiet")
        XCTAssertEqual(held.display.backedUp, 51, "the count stays live")
        XCTAssertEqual(held.wakeAt, t(12.5), "background delay and denominator quiet coincide")

        let again = s.ingest(checking(value: 52, total: 80, fraction: 0.65), now: t(11))
        XCTAssertEqual(again.display.total, 100)
        XCTAssertEqual(again.wakeAt, t(12.5), "the quiet deadline does not restart")

        let shown = s.wake(now: t(12.5))
        XCTAssertEqual(shown.display.headlineKey, "backup.phase_checking")
        XCTAssertEqual(shown.display.total, 80)
        XCTAssertNil(shown.wakeAt)
    }

    /// An active held row takes a growing total at once (98 of 100 -> 250 of 400), while a
    /// shrinking total still waits for quiet. The invariant backedUp <= total is enforced in one place.
    func testAGrowingTotalDuringABackgroundHoldAppliesAtOnce() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(uploading(value: 98, total: 100, fraction: 0.98), now: t(0))

        let held = s.ingest(checking(value: 250, total: 400, fraction: 0.6), now: t(10))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(held.display.total, 400, "a growing total applies at once")
        XCTAssertEqual(held.display.backedUp, 250)
        XCTAssertLessThanOrEqual(held.display.backedUp, held.display.total)
        XCTAssertEqual(held.wakeAt, t(12.5))

        let clamped = s.ingest(checking(value: 450, total: 400, fraction: 0.7), now: t(11))
        XCTAssertEqual(clamped.display.total, 400)
        XCTAssertEqual(clamped.display.backedUp, 400, "never more backed up than the total")
    }

    /// A held resting row never runs the denominator logic, so a parked queue total cannot reach a photo-count row.
    func testARestingRowNeverPicksUpAQueueTotal() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        var rest = BackupStatusPresentation(
            headlineKey: "backup.phase_waiting", isActive: false, accessory: .waiting,
            progressFraction: nil, backedUp: 500, total: 500, waitingCount: 500)
        rest.photoTotalIsKnown = true
        rest.photoGroups = BackupPhotoGroupCounts()
        rest.photoGroups?.waiting = 500
        _ = s.ingest(rest, now: t(0))

        var scan3 = scan(value: 1, fraction: 0.01)
        scan3.total = 3
        let h0 = s.ingest(scan3, now: t(0))
        XCTAssertEqual(h0.display.headlineKey, "backup.phase_waiting")
        XCTAssertEqual(h0.display.total, 500)
        XCTAssertEqual(h0.display.backedUp, 500)
        XCTAssertEqual(h0.wakeAt, t(2.5))

        let h1 = s.ingest(uploading(value: 50, total: 100), now: t(0.5))
        XCTAssertEqual(h1.display.total, 500, "the entry-delay hold keeps the resting total")
        XCTAssertEqual(h1.wakeAt, t(1.5), "a scan without known work starts no entry wait")

        let h2 = s.ingest(scan3, now: t(0.9))
        XCTAssertEqual(h2.display.total, 500)
        XCTAssertEqual(h2.display.backedUp, 500)
        XCTAssertEqual(h2.wakeAt, t(3.4), "the background run restarted at 0.9")

        let w1 = s.wake(now: t(2.5))
        XCTAssertEqual(w1.display.total, 500, "the parked queue total never reaches the resting row")
        XCTAssertEqual(w1.display.backedUp, 500)
        XCTAssertEqual(w1.wakeAt, t(3.4))

        let w2 = s.wake(now: t(3.4))
        XCTAssertEqual(w2.display.headlineKey, "backup.phase_scanning")
        XCTAssertEqual(w2.display.total, 3)
        XCTAssertLessThanOrEqual(w2.display.backedUp, w2.display.total)
    }

    /// The sameSubtitle early return in evaluateBackground: once a background headline is visible, a tick
    /// with the same headline and icon passes its numbers through immediately, with no scheduled wake.
    func testSameBackgroundHeadlinePassesNumbersThroughImmediately() {
        var s = BackupStatusStabilizer(dwell: 1.0, backgroundVisibleAfter: 2.5)
        _ = s.ingest(uploading(), now: t(0))
        _ = s.ingest(checking(), now: t(10))
        let shown = s.wake(now: t(12.5))
        XCTAssertEqual(shown.display.headlineKey, "backup.phase_checking")

        let tick = s.ingest(checking(value: 42, total: 100, fraction: 0.4), now: t(12.6))
        XCTAssertEqual(tick.display.headlineKey, "backup.phase_checking")
        XCTAssertEqual(tick.display.backedUp, 42)
        XCTAssertEqual(tick.display.progressFraction, 0.4)
        XCTAssertNil(tick.wakeAt, "same headline: numbers pass through with no wake")
    }

    /// A screen that closes during a background run drops it: the next background step starts a fresh
    /// full delay instead of reusing the old run start.
    func testACancelledBackgroundRunStartsAFreshDelay() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(attention(), now: t(0))
        _ = s.ingest(scanning(), now: t(10))

        s.cancelPendingEntry()
        let reopened = s.ingest(scanning(), now: t(20))

        XCTAssertEqual(reopened.display.accessory, .attention)
        XCTAssertEqual(reopened.wakeAt, t(22.5), "a fresh full background delay after cancel")
    }

    /// A background step from a resting state shows at the delay itself: with no visible background
    /// headline before it, the dwell guard is nil and adds no time.
    func testABackgroundStepFromRestShowsAtTheDelayWithoutDwell() {
        var s = BackupStatusStabilizer(dwell: 1.0, backgroundVisibleAfter: 2.5)
        _ = s.ingest(attention(), now: t(0))

        let held = s.ingest(scanning(), now: t(10))
        XCTAssertEqual(held.display.accessory, .attention)
        XCTAssertEqual(held.wakeAt, t(12.5))

        let shown = s.wake(now: t(12.5))
        XCTAssertEqual(shown.display.headlineKey, "backup.phase_scanning", "no extra dwell from a resting state")
        XCTAssertNil(shown.wakeAt)
    }

    func testFirstIngestDisplaysImmediately() {
        var s = BackupStatusStabilizer(dwell: 1.0)
        let d = s.ingest(checking(), now: t(0))
        XCTAssertEqual(d.display.headlineKey, "backup.phase_checking")
        XCTAssertNil(d.wakeAt)
    }

    /// The first-backup headline (#275) is a terminal state like the plain completion: it shows at once.
    func testTheFirstBackupHeadlineAppliesImmediatelyAfterAnActivePhase() {
        var s = BackupStatusStabilizer(dwell: 5.0)
        _ = s.ingest(uploading(value: 10, total: 1_200), now: t(0))
        var first = completed(value: 1_200, total: 1_200)
        first.headlineKey = "backup.phase_first_completed"

        let done = s.ingest(first, now: t(0.2))

        XCTAssertEqual(done.display.headlineKey, "backup.phase_first_completed")
        XCTAssertNil(done.wakeAt)
    }

    /// Leaving the active state for a terminal resets every wait (#1769): re-entering with a background step
    /// waits the background delay, and a visible headline change after it still dwells.
    func testLeavingAndReenteringActiveResetsTheWaits() {
        var s = BackupStatusStabilizer(dwell: 1.0)
        _ = s.ingest(checking(), now: t(0))
        _ = s.ingest(completed(), now: t(0.5))  // terminal, immediate

        let background = s.ingest(checking(), now: t(2.0))
        XCTAssertEqual(background.display.headlineKey, "backup.phase_completed")
        XCTAssertEqual(background.wakeAt, t(4.5), "a background step from rest waits backgroundVisibleAfter")

        let entered = s.wake(now: t(4.5))
        XCTAssertEqual(entered.display.headlineKey, "backup.phase_checking")
        XCTAssertNil(entered.wakeAt)

        let held = s.ingest(uploading(), now: t(4.6))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_checking")
        XCTAssertEqual(held.wakeAt, t(5.5), "a visible headline change after the background one dwells")
    }
}
