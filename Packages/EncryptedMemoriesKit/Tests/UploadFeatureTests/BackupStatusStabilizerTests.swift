import Foundation
import XCTest

@testable import UploadCore

/// The row's calm behaviour (#1769): a background step (scanning, checking) becomes the headline only after
/// it ran without a break for 2.5 s; visible states and terminal changes apply immediately; number updates
/// stay live while a headline is held. Clock is injected, so every assertion is deterministic - no sleeps.
final class BackupStatusStabilizerTests: XCTestCase {
    private func t(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    private func checking(value: Int = 0, total: Int = 100, fraction: Double = 0) -> BackupStatusPresentation {
        BackupStatusPresentation(
            headlineKey: "backup.phase_checking", isActive: true, accessory: .activity,
            progressFraction: fraction, backedUp: value, total: total)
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

    private func paused(value: Int = 10, total: Int = 100) -> BackupStatusPresentation {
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
    /// Mutation row: without the background delay the first `checking` ingest already shows its headline.
    func testABackgroundStepNeverReplacesAVisibleStateBeforeTheDelay() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(uploading(value: 5, total: 100, fraction: 0.05), now: t(0))

        let held = s.ingest(checking(value: 6, total: 100, fraction: 0.06), now: t(10))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(held.display.backedUp, 6, "the count stays live while the headline is held")
        XCTAssertEqual(held.display.progressFraction, 0.06, "the progress bar stays live")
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
    /// Mutation row: without the immediate bypass the pause is held for the background delay.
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
