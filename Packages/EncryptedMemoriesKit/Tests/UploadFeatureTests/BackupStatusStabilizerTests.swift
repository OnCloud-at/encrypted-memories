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
