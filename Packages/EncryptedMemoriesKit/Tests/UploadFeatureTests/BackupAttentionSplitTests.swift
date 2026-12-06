import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// Only a parked row whose cause only the person can fix makes the status a warning (#1706). A deletion decision, a
/// final row and a photo that is no longer on the device are calm; a failed row that the next launch runs again keeps
/// the status waiting.
final class BackupAttentionSplitTests: XCTestCase {
    private var directory: URL!
    private var store: UploadBackupSyncQueueManifestStore!
    private let refusalStart = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-attention-split-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("queue.sqlite")))
    }

    override func tearDownWithError() throws {
        store?.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func seed(
        _ prefix: String, count: Int, state: UploadBackupSyncQueueState, record: BackupIssueRecord?,
        distinctDetail: Bool = true
    ) {
        for index in 0..<count {
            var stored = record
            if distinctDetail { stored?.detail = "\(prefix) detail \(index)" }
            XCTAssertTrue(
                store.upsert(
                    .init(
                        source: .init(kind: .photoLibraryAsset, identifier: "\(prefix)-\(index)"),
                        revision: .init(rawValue: 1), originalFilename: "\(prefix)-\(index).heic", state: state,
                        lastError: stored?.persistedValue, updatedAt: refusalStart)))
        }
    }

    private var stoppedRefusal: BackupIssueRecord {
        BackupIssueRecord(
            kind: .remoteService, detail: "refused",
            serviceRejection: .init(
                rounds: 3, firstRoundAt: refusalStart, lastRoundAt: refusalStart.addingTimeInterval(72 * 3600)))
    }

    // MARK: - Queue summary

    func testTheSummaryCountsOnlyPersonFixableParkedRowsAsAttention() throws {
        // Every group gets its own count, so a swapped mapping cannot pass.
        seed("permission", count: 1, state: .failed, record: .init(kind: .permission, detail: ""))
        seed("deleted", count: 2, state: .failedPermanent, record: .init(kind: .deletedElsewhere, detail: ""))
        seed("local", count: 3, state: .failed, record: .init(kind: .localState, detail: ""))
        seed("service", count: 4, state: .failed, record: .init(kind: .remoteService, detail: ""))
        seed("stopped", count: 5, state: .failedPermanent, record: stoppedRefusal)
        seed("missing", count: 7, state: .sourceMissing, record: .init(kind: .sourceMissing, detail: ""))
        seed("device", count: 8, state: .failed, record: .init(kind: .deviceStorage, detail: ""))
        // Runnable rows never count as parked attention, also a full Proton storage and a dismissed photo's recheck.
        seed("account", count: 9, state: .discovered, record: .init(kind: .accountStorage, detail: ""))
        seed("recheck", count: 10, state: .discovered, record: .init(kind: .sourceMissing, detail: ""))
        seed("legacy", count: 11, state: .failed, record: nil)

        let summary = try XCTUnwrap(store.summary())
        XCTAssertEqual(summary.failed, 1 + 2 + 3 + 4 + 5 + 8 + 11)
        XCTAssertEqual(summary.sourceMissing, 7)
        XCTAssertEqual(summary.attention, 1 + 8, "a deletion decision and a failure of the app's own state are calm")
        XCTAssertEqual(summary.attentionIssue, .deviceStorage, "a full device is named before Photos access")
        XCTAssertEqual(summary.relaunchRetries, 3 + 4 + 11, "failed rows run again at the next launch")
        XCTAssertEqual(summary.listedParked, 2 + 5, "deletion choices and final rows; missing photos are not listed")
        XCTAssertEqual(summary.finalParked, 5, "the final rows without a deletion choice")
        XCTAssertEqual(summary.dismissedFailures, 10)
        XCTAssertEqual(summary.waiting, 9)
        XCTAssertEqual(try XCTUnwrap(store.summary()), summary, "a second read gives the same split")

        let status = BackupStatus(progress: BackupSyncProgress(summary: summary), isScanning: false)
        XCTAssertEqual(status.needsAttentionCount, 9)
        XCTAssertEqual(status.phase, .needsAttention)
        XCTAssertTrue(status.hasPhotosNotBackedUp)

        let groups = try XCTUnwrap(store.photoGroupCounts())
        XCTAssertEqual(groups.needsPerson, 1 + 8 + 9)
        XCTAssertEqual(groups.waiting, 3 + 4 + 11)
        XCTAssertEqual(groups.deletedInProton, 2)
        XCTAssertEqual(groups.other, 5)
        XCTAssertEqual(groups.notAvailable, 7 + 10)
        XCTAssertEqual(groups.backedUp, 0)
    }

    func testTheSameStoredErrorInAnotherStateIsJudgedByThatState() throws {
        let permission = BackupIssueRecord(kind: .permission, detail: "same")
        seed("failed", count: 1, state: .failed, record: permission, distinctDetail: false)
        XCTAssertEqual(try XCTUnwrap(store.summary()).attention, 1)
        // The identical text parked as final: no further attempt, so nothing for the person to fix.
        seed("final", count: 2, state: .failedPermanent, record: permission, distinctDetail: false)
        let summary = try XCTUnwrap(store.summary())
        XCTAssertEqual(summary.attention, 1)
        XCTAssertEqual(summary.failed, 3)
    }

    func testAParkedRowThatTurnsFixableIsCountedOnTheNextRead() throws {
        seed("row", count: 1, state: .failed, record: .init(kind: .remoteService, detail: "first"))
        XCTAssertEqual(try XCTUnwrap(store.summary()).attention, 0)
        seed("row", count: 1, state: .failed, record: .init(kind: .permission, detail: "second"), distinctDetail: false)
        XCTAssertEqual(try XCTUnwrap(store.summary()).attention, 1)
    }

    /// The split needs the second read of the parked rows; when that read fails, the whole summary is unknown rather
    /// than a count that calls every parked row calm.
    func testAFailedParkedReadLeavesTheSummaryUnknown() throws {
        seed("permission", count: 1, state: .failed, record: .init(kind: .permission, detail: ""))
        let fault = try SQLiteReadInterrupt(
            in: store!, matching: "SELECT parked.state, parked.last_error, parked.source_kind")
        defer { fault.stop() }
        XCTAssertNil(store.summary())
        XCTAssertTrue(fault.fired)
    }

    /// A folder that could not be read has no queue row; the status still asks the person, also next to calm rows.
    func testAFolderReadFailureAsksThePerson() {
        let calm = BackupStatus(progress: progress(total: 10, uploaded: 7, failed: 3), isScanning: false)
        XCTAssertEqual(calm.needsAttentionCount, 0)
        let failed = calm.afterFolderEnumerationFailure()
        XCTAssertEqual(failed.phase, .needsAttention)
        XCTAssertEqual(failed.needsAttentionCount, 1)
        XCTAssertEqual(failed.afterFolderEnumerationFailure(), failed, "a second failure report adds nothing")
        XCTAssertNil(failed.fractionCompleted)
        let empty = BackupStatus().afterFolderEnumerationFailure()
        XCTAssertEqual(empty.failed, 1)
        XCTAssertEqual(empty.needsAttentionCount, 1)
        XCTAssertEqual(BackupStatusPresentation(empty).accessory, .attention)
    }

    /// A pass that checks photos while their total is unknown reads "Checking" and shows no info yet.
    func testAStatusThatChecksPhotosShowsNoInfo() {
        var status = BackupStatus(progress: progress(total: 10, uploaded: 7, failed: 2), isScanning: false)
        status.photoGroups = groups(backedUp: 7, other: 2)
        status.photoDisplayProgress = BackupPhotoDisplayProgress(isTotalKnown: false, isChecking: true, fraction: nil)
        let display = BackupStatusPresentation(status)
        XCTAssertTrue(display.isActive)
        XCTAssertTrue(display.infoLines.isEmpty)
    }

    private func groups(
        backedUp: Int, notAvailable: Int = 0, deleted: Int = 0, other: Int = 0
    ) -> BackupPhotoGroupCounts {
        var counts = BackupPhotoGroupCounts()
        counts.backedUp = backedUp
        counts.notAvailable = notAvailable
        counts.deletedInProton = deleted
        counts.other = other
        return counts
    }

    /// The skipped-file line names the file type, never Proton, and shows only when the scan skipped a file.
    func testTheSkippedFileLineShowsOnlyForSkippedFiles() {
        var status = BackupStatus()
        XCTAssertNil(status.localizedSkippedUnsupportedFiles)
        status.skippedUnsupportedFiles = 1
        XCTAssertEqual(status.localizedSkippedUnsupportedFiles, L10n.string("backup.folder_skipped_unsupported \(1)"))
        status.skippedUnsupportedFiles = 3
        let text = status.localizedSkippedUnsupportedFiles
        XCTAssertEqual(text, L10n.string("backup.folder_skipped_unsupported \(3)"))
        XCTAssertFalse(text?.contains("Proton") ?? true)
        XCTAssertNotEqual(text, "backup.folder_skipped_unsupported %lld", "the key has a catalog entry")
    }

    /// The plural forms of the skipped-file line in each language.
    func testTheSkippedFileLineHasItsPluralFormsInEnglishAndGerman() throws {
        let key = "backup.folder_skipped_unsupported %lld"
        func line(_ language: String, _ count: Int) throws -> String {
            let bundle = L10n.resourceBundle
            if let path = bundle.path(forResource: language, ofType: "lproj"), let localized = Bundle(path: path) {
                let format = localized.localizedString(forKey: key, value: nil, table: nil)
                return String(format: format, locale: Locale(identifier: language), arguments: [count])
            }
            // SwiftPM can copy the catalog as data; Xcode compiles it into language bundles.
            let url = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "xcstrings"))
            let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let entry = (catalog["strings"] as? [String: Any])?[key] as? [String: Any]
            let localization = (entry?["localizations"] as? [String: Any])?[language] as? [String: Any]
            let plural = (localization?["variations"] as? [String: Any])?["plural"] as? [String: Any]
            let unit = (plural?[count == 1 ? "one" : "other"] as? [String: Any])?["stringUnit"] as? [String: Any]
            return String(format: try XCTUnwrap(unit?["value"] as? String, language), count)
        }
        XCTAssertEqual(try line("en", 1), "1 file skipped: file type not supported")
        XCTAssertEqual(try line("en", 3), "3 files skipped: file type not supported")
        XCTAssertEqual(try line("de", 1), "1 Datei übersprungen: Dateityp nicht unterstützt")
        XCTAssertEqual(try line("de", 3), "3 Dateien übersprungen: Dateityp nicht unterstützt")
    }

    func testAPausedStatusShowsNoInfo() {
        var raw = progress(total: 10, uploaded: 5, waiting: 3, failed: 2)
        raw.isRunning = true
        raw.isPausedByPolicy = true
        var status = BackupStatus(progress: raw, isScanning: false)
        status.photoGroups = groups(backedUp: 5, other: 2)
        XCTAssertEqual(status.phase, .paused)
        XCTAssertTrue(BackupStatusPresentation(status).infoLines.isEmpty)
    }

    /// A stored error is free text, so ten thousand parked rows are ten thousand groups. Both reads must count them
    /// all; the log keeps the durations for the packet.
    func testTenThousandParkedRowsKeepAnExactSplit() throws {
        seed("service", count: 9_000, state: .failed, record: .init(kind: .remoteService, detail: ""))
        seed("permission", count: 1_000, state: .failed, record: .init(kind: .permission, detail: ""))
        let clock = ContinuousClock()
        var first: UploadBackupSyncQueueSummary?
        let firstDuration = clock.measure { first = store.summary() }
        var second: UploadBackupSyncQueueSummary?
        let secondDuration = clock.measure { second = store.summary() }
        XCTAssertEqual(try XCTUnwrap(first).attention, 1_000)
        XCTAssertEqual(try XCTUnwrap(first).failed, 10_000)
        XCTAssertEqual(second, first)
        print("BENCHMARK parked=10000 firstRead=\(firstDuration) secondRead=\(secondDuration)")
    }

    // MARK: - Status and presentation

    private func progress(
        total: Int, uploaded: Int, waiting: Int = 0, failed: Int = 0, sourceMissing: Int = 0, attention: Int = 0,
        isRunning: Bool = false
    ) -> BackupSyncProgress {
        var progress = BackupSyncProgress()
        progress.total = total
        progress.uploaded = uploaded
        progress.waiting = waiting
        progress.failed = failed
        progress.sourceMissing = sourceMissing
        progress.attention = attention
        progress.isRunning = isRunning
        return progress
    }

    /// #1706: photos that the backup leaves out calmly end in "All backed up" with one total and an info, never a
    /// warning or "x of y".
    func testCalmRowsEndInAFinishedBackupWithOneTotalAndAnInfo() throws {
        var raw = progress(total: 10, uploaded: 7, failed: 2, sourceMissing: 1)
        raw.listedParked = 2
        var status = BackupStatus(progress: raw, isScanning: false)
        status.photoGroups = groups(backedUp: 7, notAvailable: 1, deleted: 1, other: 1)
        XCTAssertEqual(status.phase, .completed)
        XCTAssertEqual(status.needsAttentionCount, 0)
        XCTAssertEqual(
            status.titleKey, "backup.phase_completed_with_omissions",
            "the folder row and the manual check have no info")

        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.localizedHeadline, L10n.string("backup.phase_completed"))
        XCTAssertEqual(display.accessory, .success)
        XCTAssertNil(display.localizedReviewAction)
        XCTAssertEqual(display.localizedSubtitle, L10n.string("backup.detail_photos \(7)"))
        XCTAssertEqual(display.infoLines.map(\.group), [.notAvailable, .deletedInProton, .other])
        XCTAssertEqual(display.infoLines.map(\.opensList), [false, true, false], "no listed final row yet")
        var withFinalRow = status
        withFinalRow.finalParked = 1
        XCTAssertEqual(
            BackupStatusPresentation(withFinalRow).infoLines.map(\.opensList), [false, true, true],
            "a final row keeps its visible reason in the list")
        XCTAssertEqual(
            display.infoLines.map(\.text),
            [
                L10n.string("backup.info_not_available \(1)"), L10n.string("backup.info_deleted_in_proton \(1)"),
                L10n.string("backup.info_other \(1)"),
            ])
        XCTAssertEqual(
            BackupSettingsSummary(isAvailable: true, isEnabled: true, isUserPaused: false, display: display), .on)
    }

    /// A failed row that the next launch runs again keeps the backup waiting: never "All backed up" while a retry is due.
    func testAFailedRowThatRunsAgainKeepsTheBackupWaiting() {
        var raw = progress(total: 10, uploaded: 9, failed: 1)
        raw.relaunchRetries = 1
        let status = BackupStatus(progress: raw, isScanning: false)
        XCTAssertEqual(status.phase, .waiting)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.accessory, .waiting)
        XCTAssertNotEqual(display.headlineKey, "backup.phase_completed")
        XCTAssertNil(display.localizedReviewAction)
        XCTAssertEqual(
            display.localizedWaitingDetail, L10n.string("backup.detail_waiting \(1)"),
            "the waiting line opens the list with the failed photo")
    }

    func testCalmRowsNextToWaitingWorkKeepTheWaitingHeadline() {
        let status = BackupStatus(progress: progress(total: 10, uploaded: 7, waiting: 2, failed: 1), isScanning: false)
        XCTAssertEqual(status.phase, .waiting)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.accessory, .waiting)
        XCTAssertNil(display.localizedReviewAction)
    }

    func testAttentionRowsWarnWithOneActionAndNoCount() {
        var status = BackupStatus(
            progress: progress(total: 10, uploaded: 5, failed: 4, sourceMissing: 1, attention: 2), isScanning: false)
        status.photoGroups = groups(backedUp: 5, notAvailable: 1)
        status.photoGroups?.needsPerson = 2
        XCTAssertEqual(status.phase, .needsAttention)
        XCTAssertEqual(status.needsAttentionCount, 2)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.accessory, .attention)
        XCTAssertEqual(display.attentionCount, 2)
        XCTAssertEqual(display.localizedReviewAction, L10n.string("backup.action_review"))
        XCTAssertEqual(display.localizedSubtitle, L10n.string("counts.backed_up \(L10n.ofTotal(5, of: 7))"))
        XCTAssertEqual(display.infoLines.map(\.group), [.notAvailable])
        XCTAssertEqual(
            BackupSettingsSummary(isAvailable: true, isEnabled: true, isUserPaused: false, display: display),
            .incomplete)
    }

    func testAnAttentionCountAboveTheParkedRowsIsCappedAtThem() {
        let status = BackupStatus(progress: progress(total: 4, uploaded: 3, failed: 1, attention: 5), isScanning: false)
        XCTAssertEqual(status.needsAttentionCount, 1)
    }

    func testARunningPassShowsNoInfoBeforeTheSummarySortsTheRows() {
        var status = BackupStatus(
            progress: progress(total: 10, uploaded: 5, waiting: 3, failed: 2, isRunning: true), isScanning: false)
        status.photoGroups = groups(backedUp: 5, other: 2)
        XCTAssertTrue(status.isActive)
        var display = BackupStatusPresentation(status)
        XCTAssertTrue(display.infoLines.isEmpty)
        display.photoGroups = groups(backedUp: 5, other: 2)
        XCTAssertTrue(display.infoLines.isEmpty, "an active status shows no info, also with photo counts")
    }

    /// #1706: with no backed-up photo, the finished status has no count line, but the info still offers the list.
    func testAFinishedBackupWithoutBackedUpPhotosKeepsTheInfo() {
        var raw = progress(total: 3, uploaded: 0, failed: 3)
        raw.listedParked = 3
        var status = BackupStatus(progress: raw, isScanning: false)
        status.photoGroups = groups(backedUp: 0, deleted: 3)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.headlineKey, "backup.phase_completed")
        XCTAssertNil(display.localizedSubtitle)
        XCTAssertEqual(display.infoLines.map(\.group), [.deletedInProton])
        XCTAssertEqual(display.infoLines.first?.opensList, true)
    }

    func testAFullProtonStorageAsksThePersonWhileItsRowsWait() {
        var raw = progress(total: 10, uploaded: 7, waiting: 3)
        raw.outstanding = BackupOutstandingSnapshot(count: 3, issue: .accountStorage)
        let display = BackupStatusPresentation(BackupStatus(progress: raw, isScanning: false))
        XCTAssertEqual(display.headlineKey, "backup.phase_waiting_account_storage")
        XCTAssertEqual(display.accessory, .attention)
        XCTAssertEqual(
            BackupSettingsSummary(isAvailable: true, isEnabled: true, isUserPaused: false, display: display),
            .incomplete)

        raw.outstanding = BackupOutstandingSnapshot(count: 3, issue: .deviceStorage)
        let device = BackupStatusPresentation(BackupStatus(progress: raw, isScanning: false))
        XCTAssertEqual(device.headlineKey, "backup.phase_waiting_storage")
        XCTAssertEqual(device.accessory, .attention, "only the person can free space on the device")

        // At rest the waiting line counts photos; photos that wait for the person keep it as the way into the list.
        var resting = BackupStatus(progress: raw, isScanning: false)
        var counted = groups(backedUp: 7)
        counted.needsPerson = 3
        resting.photoGroups = counted
        resting.outstandingIssue = .accountStorage
        let full = BackupStatusPresentation(resting)
        XCTAssertEqual(full.headlineKey, "backup.phase_waiting_account_storage")
        XCTAssertEqual(full.localizedWaitingDetail, L10n.string("backup.detail_waiting \(3)"))

        raw.outstanding = BackupOutstandingSnapshot(count: 3, issue: .permission)
        let access = BackupStatusPresentation(BackupStatus(progress: raw, isScanning: false))
        XCTAssertEqual(access.headlineKey, "backup.phase_photo_access")
        XCTAssertEqual(access.accessory, .attention, "only the person can allow access to the photos")
    }

    func testTheWaitingLineNamesProtonOnlyForATemporaryProtonWait() {
        var raw = progress(total: 10, uploaded: 7, waiting: 3)
        raw.outstanding = BackupOutstandingSnapshot(count: 3, issue: .remoteService)
        let proton = BackupStatusPresentation(BackupStatus(progress: raw, isScanning: false))
        XCTAssertEqual(proton.headlineKey, "backup.phase_waiting_proton")
        XCTAssertEqual(proton.localizedWaitingDetail, L10n.string("backup.progress_waiting \(3)"))

        for issue in [BackupIssueKind.network, .deviceStorage, .unknown] {
            raw.outstanding = BackupOutstandingSnapshot(count: 3, issue: issue)
            let other = BackupStatusPresentation(BackupStatus(progress: raw, isScanning: false))
            XCTAssertEqual(other.localizedWaitingDetail, L10n.string("backup.detail_waiting \(3)"), "\(issue)")
        }
    }

    // MARK: - Index preparation

    func testAnIndexFailureIsAProtonWaitOnlyForATemporaryProtonFailure() {
        let cases: [(UploadError, BackupIssueKind)] = [
            (.retryableBackend(code: 503, message: "busy"), .remoteService),
            (.backend("local"), .unknown),
            (.serviceRejected(code: 422), .unknown),
            (.transport(code: -1009, message: "offline"), .network),
            (.accountStorageFull("full", requiredBytes: 2, availableBytes: 1), .accountStorage),
        ]
        for (error, kind) in cases {
            XCTAssertEqual(BackupSyncRunner.indexPreparationIssueKind(for: error), kind, "\(error)")
        }
    }
}
