import Foundation
import XCTest

@testable import UploadCore

/// The row's calm behaviour: the active phase headline dwells (switches at most about once per
/// second) while structural/terminal changes and same-phase number updates apply immediately. Clock
/// is injected, so every assertion is deterministic - no sleeps.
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
    /// state, so the warning icon never changes to the spinning arrow and back.
    func testAShortPassWithoutWorkNeverShowsActivityOverARestingState() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(attention(), now: t(0))

        let started = s.ingest(scanning(), now: t(18))
        XCTAssertEqual(started.display.accessory, .attention, "a pass that just started must not show activity")
        XCTAssertFalse(started.display.isActive)
        XCTAssertEqual(started.wakeAt, t(19), "one wake at the end of the entry delay")

        let ended = s.ingest(attention(), now: t(18.4))
        XCTAssertEqual(ended.display.accessory, .attention)
        XCTAssertNil(ended.wakeAt)

        let woken = s.wake(now: t(19))
        XCTAssertEqual(woken.display.accessory, .attention, "the wake finds the pass over and keeps the rest state")
        XCTAssertNil(woken.wakeAt)

        // The next short pass starts its own delay.
        let next = s.ingest(scanning(), now: t(36))
        XCTAssertEqual(next.display.accessory, .attention)
        XCTAssertEqual(next.wakeAt, t(37))
    }

    /// A pass that runs longer than the entry delay shows its activity once the delay ends; leaving it stays immediate.
    func testAPassLongerThanTheEntryDelayShowsActivityAndEndsAtOnce() {
        var s = BackupStatusStabilizer(dwell: 1.2)
        _ = s.ingest(attention(), now: t(0))

        _ = s.ingest(checking(value: 0), now: t(10))
        let running = s.ingest(checking(value: 1), now: t(10.5))
        XCTAssertEqual(running.display.accessory, .attention)
        XCTAssertEqual(running.wakeAt, t(11), "a newer active status keeps the start of the delay")

        let shown = s.wake(now: t(11))
        XCTAssertEqual(shown.display.accessory, .activity)
        XCTAssertEqual(shown.display.headlineKey, "backup.phase_checking")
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
        _ = s.ingest(scanning(), now: t(18))

        s.cancelPendingEntry()
        let reopened = s.ingest(scanning(), now: t(36))

        XCTAssertEqual(reopened.display.accessory, .attention, "a new pass waits again")
        XCTAssertEqual(reopened.wakeAt, t(37))
    }

    func testFirstIngestDisplaysImmediately() {
        var s = BackupStatusStabilizer(dwell: 1.0)
        let d = s.ingest(checking(), now: t(0))
        XCTAssertEqual(d.display.headlineKey, "backup.phase_checking")
        XCTAssertNil(d.wakeAt)
    }

    func testPhotoKnowledgeTransitionsBypassPhaseDwellInBothDirections() {
        var stabilizer = BackupStatusStabilizer(dwell: 1.2)
        var known = uploading(value: 40, total: 100, fraction: 0.4)
        known.photoTotalIsKnown = true
        _ = stabilizer.ingest(known, now: t(0))
        var unknown = BackupStatusPresentation(
            headlineKey: "backup.phase_scanning", isActive: true, accessory: .activity, progressFraction: nil)
        unknown.photoTotalIsKnown = false
        let scanning = stabilizer.ingest(unknown, now: t(0.1))
        XCTAssertEqual(scanning.display.headlineKey, "backup.phase_scanning")
        XCTAssertNil(scanning.display.progressFraction)
        XCTAssertNil(scanning.display.localizedSubtitle)
        XCTAssertNil(scanning.wakeAt)

        known.total = 200
        let succeeded = stabilizer.ingest(known, now: t(0.2))
        XCTAssertEqual(succeeded.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(succeeded.display.progressFraction, 0.4)
        XCTAssertEqual(succeeded.display.total, 200)
        XCTAssertNil(succeeded.wakeAt)
    }

    func testActivePhaseDoesNotFlapWithinTheDwell() {
        var s = BackupStatusStabilizer(dwell: 1.0)
        XCTAssertEqual(s.ingest(checking(), now: t(0)).display.headlineKey, "backup.phase_checking")

        // A flurry of checking and uploading toggles inside the dwell window keeps the checking headline.
        XCTAssertEqual(s.ingest(uploading(), now: t(0.1)).display.headlineKey, "backup.phase_checking")
        XCTAssertEqual(s.ingest(checking(), now: t(0.2)).display.headlineKey, "backup.phase_checking")
        let held = s.ingest(uploading(), now: t(0.3))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_checking", "the phase must not flap")
        XCTAssertEqual(held.wakeAt, t(1.0), "a single deferred wake is scheduled at the dwell boundary")
    }

    func testPhaseSwitchesOnceAfterTheDwellElapses() {
        var s = BackupStatusStabilizer(dwell: 1.0)
        _ = s.ingest(checking(), now: t(0))
        _ = s.ingest(uploading(), now: t(0.3))  // held
        let woken = s.wake(now: t(1.0))  // dwell elapsed to apply the latest
        XCTAssertEqual(woken.display.headlineKey, "backup.phase_uploading")
        XCTAssertNil(woken.wakeAt)

        // And it now dwells again before switching back.
        let backToChecking = s.ingest(checking(), now: t(1.2))
        XCTAssertEqual(
            backToChecking.display.headlineKey, "backup.phase_uploading",
            "switching is rate-limited to about once per dwell")
        XCTAssertEqual(backToChecking.wakeAt, t(2.0))
    }

    func testSamePhaseLetsOverallProgressThroughImmediately() {
        var s = BackupStatusStabilizer(dwell: 1.0)
        _ = s.ingest(uploading(value: 5, fraction: 0.05), now: t(0))
        let updated = s.ingest(uploading(value: 6, fraction: 0.06), now: t(0.1))
        XCTAssertEqual(updated.display.headlineKey, "backup.phase_uploading")
        XCTAssertEqual(updated.display.backedUp, 6, "counts advance without waiting for the dwell")
        XCTAssertEqual(updated.display.progressFraction, 0.06)
        XCTAssertNil(updated.wakeAt)
    }

    func testShrinkingDenominatorWaitsForAQuietPeriodThenUpdatesOnce() {
        var s = BackupStatusStabilizer(dwell: 1.0, denominatorDwell: 2.5)
        _ = s.ingest(checking(value: 10, total: 100), now: t(0))

        let firstCleanup = s.ingest(checking(value: 11, total: 96), now: t(0.5))
        XCTAssertEqual(firstCleanup.display.backedUp, 11, "the proven backed-up count stays live")
        XCTAssertEqual(firstCleanup.display.total, 100, "a shrinking total must not tick visibly")
        XCTAssertEqual(firstCleanup.wakeAt, t(3.0))

        let laterCleanup = s.ingest(checking(value: 12, total: 91), now: t(1.5))
        XCTAssertEqual(laterCleanup.display.backedUp, 12)
        XCTAssertEqual(laterCleanup.display.total, 100)
        XCTAssertEqual(laterCleanup.wakeAt, t(4.0), "each real denominator change restarts the quiet period")

        let settled = s.wake(now: t(4.0))
        XCTAssertEqual(settled.display.total, 91, "the final queue truth appears in one update")
        XCTAssertNil(settled.wakeAt)
    }

    func testGrowingDenominatorRemainsImmediate() {
        var s = BackupStatusStabilizer(dwell: 1.0, denominatorDwell: 2.5)
        _ = s.ingest(checking(value: 10, total: 100), now: t(0))
        let addedPhoto = s.ingest(checking(value: 10, total: 101), now: t(0.2))
        XCTAssertEqual(addedPhoto.display.total, 101)
        XCTAssertNil(addedPhoto.wakeAt)
    }

    func testTerminalStatePublishesFinalDenominatorImmediately() {
        var s = BackupStatusStabilizer(dwell: 1.0, denominatorDwell: 2.5)
        _ = s.ingest(checking(value: 10, total: 100), now: t(0))
        _ = s.ingest(checking(value: 11, total: 91), now: t(0.5))

        let done = s.ingest(completed(value: 91, total: 91), now: t(0.6))
        XCTAssertEqual(done.display.total, 91)
        XCTAssertEqual(done.display.backedUp, 91)
        XCTAssertNil(done.wakeAt, "completion must never wait for display hysteresis")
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

    func testStructuralChangeAppliesImmediatelyEvenWithinDwell() {
        var s = BackupStatusStabilizer(dwell: 5.0)
        _ = s.ingest(checking(), now: t(0))
        // Finishing (active to completed) must never be delayed by the phase dwell.
        let done = s.ingest(completed(), now: t(0.2))
        XCTAssertEqual(done.display.headlineKey, "backup.phase_completed")
        XCTAssertFalse(done.display.isActive)
        XCTAssertNil(done.wakeAt)
    }

    func testLeavingAndReenteringActiveResetsTheDwell() {
        var s = BackupStatusStabilizer(dwell: 1.0)
        _ = s.ingest(checking(), now: t(0))
        _ = s.ingest(completed(), now: t(0.5))  // structural, immediate
        // Re-entering active waits for the entry delay, then starts a fresh dwell; a differing phase holds.
        _ = s.ingest(checking(), now: t(2.0))
        let entered = s.wake(now: t(3.0))
        XCTAssertEqual(entered.display.headlineKey, "backup.phase_checking")
        let held = s.ingest(uploading(), now: t(3.1))
        XCTAssertEqual(held.display.headlineKey, "backup.phase_checking")
        XCTAssertEqual(held.wakeAt, t(4.0))
    }
}
