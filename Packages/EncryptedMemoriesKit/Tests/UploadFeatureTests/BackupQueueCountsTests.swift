import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// The counts of the queue come from two reads: the states that carry no reason, and the waiting and checking states
/// with their source kind and reason. Together they count every row of every state once.
final class BackupQueueCountsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let day: TimeInterval = 24 * 3600

    private func makeStore() throws -> UploadBackupSyncQueueManifestStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-queue-counts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent("q.sqlite")))
        addTeardownBlock {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        return store
    }

    func testSummaryAndCountsTakeEveryRowOfEveryStateOnce() throws {
        let store = try makeStore()
        var number = 0
        var rows: [UploadBackupSyncQueueState: Int] = [:]
        var summary = UploadBackupSyncQueueSummary()
        var reasons: [UploadBackupSyncQueueState: [UploadBackupQueueDiagnostics.CheckReason: Int]] = [:]

        func seed(
            _ state: UploadBackupSyncQueueState, copies: Int, kind: UploadSourceIdentity.Kind = .photoLibraryAsset,
            record: BackupIssueRecord? = nil, reason: UploadBackupQueueDiagnostics.CheckReason = .none,
            countsAs counted: UploadBackupSyncQueueState? = nil
        ) {
            for _ in 0..<copies {
                number += 1
                XCTAssertTrue(
                    store.upsert(
                        UploadBackupSyncQueueEntry(
                            source: UploadSourceIdentity(kind: kind, identifier: "row-\(number)"),
                            revision: UploadBackupRevision(rawValue: 1), originalFilename: "row-\(number).heic",
                            state: state, lastError: record?.persistedValue, updatedAt: now)))
            }
            rows[state, default: 0] += copies
            summary.include(counted ?? state, count: copies)
            if state == .discovered || state == .checking { reasons[state, default: [:]][reason, default: 0] += copies }
        }

        // Every state once or more, in different numbers.
        for (index, state) in UploadBackupSyncQueueState.allCases.enumerated() {
            seed(state, copies: index % 3 + 1)
        }
        // A waiting row with a reason, a row of a folder and a row that the person dismissed: the dismissed recheck
        // counts as a dismissed failure of the photo library only.
        let wait = BackupIssueRecord(
            kind: .remoteService, detail: "busy", automaticRetryAttempt: 3,
            waitingSince: now.addingTimeInterval(-8 * day))
        let missing = BackupIssueRecord(
            kind: .sourceMissing, detail: BackupItemOutcome.sourceUnavailableDetail, automaticRetryAttempt: 3,
            waitingSince: nil)
        seed(.discovered, copies: 2, record: wait, reason: .issue(.remoteService))
        seed(.discovered, copies: 3, record: missing, reason: .issue(.sourceMissing), countsAs: .dismissedFailure)
        seed(.checking, copies: 2, record: missing, reason: .issue(.sourceMissing), countsAs: .dismissedFailure)
        seed(.discovered, copies: 1, kind: .fileURL, record: missing, reason: .issue(.sourceMissing))
        summary.pendingSourceRechecks = 5

        let counted = try XCTUnwrap(store.summary(now: now))
        XCTAssertEqual(counted.total, summary.total)
        XCTAssertEqual(counted.waiting, summary.waiting)
        XCTAssertEqual(counted.queuedForUpload, summary.queuedForUpload)
        XCTAssertEqual(counted.active, summary.active)
        XCTAssertEqual(counted.checkingActive, summary.checkingActive)
        XCTAssertEqual(counted.uploadingActive, summary.uploadingActive)
        XCTAssertEqual(counted.alreadyBackedUp, summary.alreadyBackedUp)
        XCTAssertEqual(counted.uploaded, summary.uploaded)
        XCTAssertEqual(counted.skippedRemoteDeletions, summary.skippedRemoteDeletions)
        XCTAssertEqual(counted.sourceMissing, summary.sourceMissing)
        XCTAssertEqual(counted.blocked, summary.blocked)
        XCTAssertEqual(counted.failed, summary.failed)
        XCTAssertEqual(counted.dismissedFailures, summary.dismissedFailures)
        XCTAssertEqual(counted.paused, summary.paused)
        XCTAssertEqual(counted.pendingSourceRechecks, summary.pendingSourceRechecks)
        XCTAssertEqual(counted.longWaiting, 2)

        let diagnostics = try XCTUnwrap(store.queueCounts())
        XCTAssertEqual(diagnostics.rows, rows)
        XCTAssertEqual(diagnostics.checkReasons, reasons)
    }
}
