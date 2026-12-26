import AlbumSyncCore
import Foundation
import PhotosCore
import SQLite3
import SQLiteTestSupport
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import UploadCore

/// Consumers of the backup queue decide only from complete reads (#1004 B2). Each case fails one SQLite statement
/// once through the real store.
final class QueueDecisionReadTests: XCTestCase {
    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_720_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("queue-decision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeQueue(_ name: String = "queue.sqlite") throws -> UploadBackupSyncQueueManifestStore {
        try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent(name)))
    }

    private func row(
        _ id: String, state: UploadBackupSyncQueueState, revision: Int64 = 1, lastError: String? = nil,
        updatedAt: Date? = nil
    ) -> UploadBackupSyncQueueEntry {
        UploadBackupSyncQueueEntry(
            source: .init(kind: .photoLibraryAsset, identifier: id), revision: .init(rawValue: revision),
            originalFilename: "\(id).heic", state: state, lastError: lastError, updatedAt: updatedAt ?? now)
    }

    private static let problemSQL = "WHERE state IN ('failed', 'failedPermanent', 'sourceMissing', 'blockedByDraft')"

    func testKeyedReadDistinguishesMissingFromInterruptedAndRecovers() throws {
        let queue = try makeQueue()
        defer { queue.close() }
        let existing = row("existing", state: .discovered)
        let missing = row("missing", state: .discovered)
        XCTAssertTrue(queue.upsert(existing))
        XCTAssertEqual(try queue.entry(for: existing.source, revision: existing.revision), existing)
        XCTAssertNil(try queue.entry(for: missing.source, revision: missing.revision))

        let fault = try SQLiteReadInterrupt(in: queue, matching: "SELECT original_filename, byte_count, state")
        XCTAssertThrowsError(try queue.entry(for: existing.source, revision: existing.revision))
        fault.stop()
        XCTAssertTrue(fault.fired)
        XCTAssertTrue(queue.isOperational())
        XCTAssertEqual(try queue.entry(for: existing.source, revision: existing.revision), existing)
        XCTAssertNil(try queue.entry(for: missing.source, revision: missing.revision))
    }

    /// An unknown due date wakes the drain after a short wait instead of waiting for the next queue write.
    func testAnUnknownDueDateWakesTheDrainAfterThirtySeconds() throws {
        let queue = try makeQueue()
        defer { queue.close() }
        XCTAssertTrue(queue.upsert(row("later", state: .discovered, updatedAt: now.addingTimeInterval(3_600))))
        XCTAssertEqual(PhotoLibraryBackupController.nextDueDelay(in: queue, now: now), 3_600, "a healthy read")
        let fault = try SQLiteReadInterrupt(in: queue, matching: "SELECT MIN(updated_at) FROM backup_sync_queue")
        defer { fault.stop() }
        XCTAssertEqual(PhotoLibraryBackupController.nextDueDelay(in: queue, now: now), 30)
        XCTAssertTrue(fault.fired)
    }

    /// An unknown remote-index backoff keeps automatic passes waiting, as a known one does.
    func testAnUnknownRemoteIndexBackoffHoldsTheAutomaticPass() throws {
        let queue = try makeQueue()
        defer { queue.close() }
        XCTAssertFalse(PhotoLibraryBackupController.remoteIndexBackoffHoldsAutomaticPass(in: queue, now: now))
        let issue = BackupIssueRecord(kind: .remoteService, detail: "index", nextAttemptAt: now.addingTimeInterval(60))
        XCTAssertTrue(queue.setRuntimeIssue(issue, for: .remoteIndexPreparation))
        XCTAssertTrue(PhotoLibraryBackupController.remoteIndexBackoffHoldsAutomaticPass(in: queue, now: now))
        XCTAssertFalse(
            PhotoLibraryBackupController.remoteIndexBackoffHoldsAutomaticPass(
                in: queue, now: now.addingTimeInterval(61)))
        let fault = try SQLiteReadInterrupt(in: queue, matching: "SELECT value FROM backup_sync_runtime_issue")
        defer { fault.stop() }
        XCTAssertTrue(
            PhotoLibraryBackupController.remoteIndexBackoffHoldsAutomaticPass(in: queue, now: now),
            "an unread backoff still holds the automatic pass")
        XCTAssertTrue(fault.fired)
    }

    /// Restoring a notice keeps its stored record when the read of that record fails. A missing photo needs the
    /// record to be checked again when its bytes return.
    #if DEBUG
        @MainActor
        func testAFailedRecordReadKeepsTheDismissedProblemUnchanged() async throws {
            let suite = "queue-decision-dismiss-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: MockUploader())
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            let missing = row(
                "missing", state: .dismissedFailure,
                lastError: BackupIssueRecord(kind: .sourceMissing, detail: "gone").persistedValue)
            XCTAssertTrue(queue.upsert(missing))
            let scope = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue)?.targets(.show))
            let fault = try SQLiteReadInterrupt(in: queue, matching: "WHERE rowid IN (")
            XCTAssertNil(scope.changeNotices(0..<1, hide: false))
            fault.stop()
            XCTAssertTrue(fault.fired)
            let observer = try makeQueue(PhotoLibraryBackupController.queueDatabaseFileName)
            defer { observer.close() }
            XCTAssertEqual(try observer.entry(for: missing.source, revision: missing.revision), missing)
            XCTAssertTrue(queue.isOperational())
            XCTAssertEqual(scope.changeNotices(0..<1, hide: false), 1)
            XCTAssertEqual(try observer.entry(for: missing.source, revision: missing.revision)?.state, .sourceMissing)
            await controller.shutdown()
        }
    #endif

    func testTheProblemVisitorThrowsWhenPreparingItsStatementFails() throws {
        let queue = try makeQueue()
        defer { queue.close() }
        try withDeniedSQLiteSelect(in: queue) {
            XCTAssertThrowsError(
                try queue.decisionForEachProblemEntry { _ in
                    XCTFail("a failed prepare delivers no rows")
                    return true
                })
        }
    }

    func testTheProblemVisitorThrowsForAnUndecodableSourceOrReceipt() throws {
        for column in ["source_kind='invalid'", "remote_commit_reconciliation=X'7B'"] {
            let queue = try makeQueue(column.contains("source_kind") ? "source.sqlite" : "receipt.sqlite")
            defer { queue.close() }
            let rows = [row("valid", state: .failed, revision: 2), row("invalid", state: .failed, revision: 1)]
            XCTAssertTrue(queue.upsertBatch(rows))
            let connection = try storeConnection(queue)
            connection.withLock {
                XCTAssertEqual(
                    sqlite3_exec(
                        connection.database, "UPDATE backup_sync_queue SET \(column) WHERE source_id='invalid';", nil,
                        nil, nil),
                    SQLITE_OK)
            }
            var delivered: [UploadBackupSyncQueueEntry] = []
            XCTAssertThrowsError(
                try queue.decisionForEachProblemEntry {
                    delivered.append($0)
                    return true
                }, column)
            XCTAssertEqual(delivered, [rows[0]], "the valid prefix is not a complete answer: \(column)")
            XCTAssertFalse(queue.isOperational(), "undecodable metadata records a lasting failure: \(column)")
        }
    }

    /// A strict visitor can deliver a prefix, but must throw before its caller accepts it as complete.
    func testAPartialProblemVisitorThrowsAfterDeliveringOneRow() throws {
        let queue = try makeQueue()
        defer { queue.close() }
        let rows = (1...3).map { row("photo-\($0)", state: .failed, revision: Int64($0)) }
        XCTAssertTrue(queue.upsertBatch(rows))
        let fault = try SQLiteReadInterrupt(in: queue, matching: Self.problemSQL, afterRows: 2)
        defer { fault.stop() }
        var delivered: [UploadBackupSyncQueueEntry] = []
        XCTAssertThrowsError(
            try queue.decisionForEachProblemEntry {
                delivered.append($0)
                return true
            })
        XCTAssertTrue(fault.fired)
        XCTAssertEqual(fault.tracedRows, 2)
        XCTAssertEqual(delivered, [rows[2]], "the first row was delivered before the next step failed")
        fault.stop()
        let connection = try storeConnection(queue)
        connection.withLock {
            XCTAssertNil(sqlite3_next_stmt(connection.database, nil), "the failed read finalized its statement")
        }
        var recovered: [UploadBackupSyncQueueEntry] = []
        try queue.decisionForEachProblemEntry {
            recovered.append($0)
            return true
        }
        XCTAssertEqual(recovered, rows.reversed())
        var stopped: [UploadBackupSyncQueueEntry] = []
        try queue.decisionForEachProblemEntry {
            stopped.append($0)
            return false
        }
        XCTAssertEqual(stopped, [rows[2]], "the visitor can stop after its first accepted row")
        connection.withLock {
            XCTAssertNil(sqlite3_next_stmt(connection.database, nil), "early stop finalized its statement")
        }
    }

    #if DEBUG
        @MainActor
        func testTheControllerDoesNotTurnAnUnknownSnapshotIntoAnEmptyList() async throws {
            let suite = "unknown-problem-snapshot-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let controller = PhotoLibraryBackupController(
                configuration: .init(
                    accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults),
                identityResolver: nil, uploader: MockUploader())
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            XCTAssertTrue(queue.upsert(row("failed", state: .failed)))
            let faults = try SQLiteStatementFaults(in: queue) { $0.contains("WHERE rowid IN (") }
            defer { faults.stop() }
            controller.problemListExpectationForTesting = { true }
            let clock = BackupTestClock()
            let captured = await controller.problemSnapshot(clock: clock)
            XCTAssertNil(captured, "unknown storage is not a successful empty snapshot")
            XCTAssertEqual(faults.firedCount, 6, "the first read and all five bounded rereads failed")
            XCTAssertEqual(clock.sleeps, [0.25, 0.5, 1, 2, 4])
            faults.stop()
            let recovered = try await photoBackupProblemItems(controller)
            XCTAssertEqual(recovered.map(\.source), [row("failed", state: .failed).source])
            await controller.shutdown()
        }
    #endif

    /// A problem list that a failed read cut short is no snapshot, also after the failure is forgotten.
    func testAPartialProblemReadYieldsNoSnapshotAfterRecovery() throws {
        let queue = try makeQueue()
        defer { queue.close() }
        for (index, id) in ["a", "b", "c"].enumerated() {
            XCTAssertTrue(
                queue.upsert(
                    row(
                        id, state: .failedPermanent, revision: Int64(index + 1),
                        lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue)))
        }
        XCTAssertEqual(BackupProblemSnapshot.listed(in: queue)?.rows.count, 3)
        #if DEBUG
            queue.onIndexRow = { sqlite3_interrupt($0) }
            XCTAssertNil(BackupProblemSnapshot.listed(in: queue))
            queue.onIndexRow = nil
        #endif
        let fault = try SQLiteReadInterrupt(in: queue, matching: "WHERE rowid IN (", afterRows: 2)
        defer { fault.stop() }
        XCTAssertNil(BackupProblemSnapshot.listed(in: queue), "a cut-short list must not become a bulk target")
        XCTAssertTrue(fault.fired)
    }

    /// The album report does not mistake a cut-short problem list for photos without a problem.
    func testAPartialProblemReadStopsTheAlbumReportAfterRecovery() throws {
        let queue = try makeQueue()
        defer { queue.close() }
        let ids = ["a", "b", "c"]
        for (index, id) in ids.enumerated() {
            XCTAssertTrue(
                queue.upsert(
                    row(
                        id, state: .failed, revision: Int64(index + 1),
                        lastError: BackupIssueRecord(kind: .permission, detail: "denied").persistedValue)))
        }
        XCTAssertEqual(try AlbumSyncBackupReport.read(from: queue, localIdentifiers: ids).problems.count, 3)
        let fault = try SQLiteReadInterrupt(in: queue, matching: Self.problemSQL, afterRows: 2)
        defer { fault.stop() }
        XCTAssertThrowsError(try AlbumSyncBackupReport.read(from: queue, localIdentifiers: ids)) {
            XCTAssertEqual($0 as? AlbumSyncError, .mappingStoreUnavailable)
        }
        XCTAssertTrue(fault.fired)
    }

    /// The album counts come from a complete read of the requested rows, not from a cut-short one.
    func testAPartialRowReadStopsTheAlbumReportAfterRecovery() throws {
        let queue = try makeQueue()
        defer { queue.close() }
        let ids = ["a", "b", "c"]
        for (index, id) in ids.enumerated() {
            XCTAssertTrue(queue.upsert(row(id, state: .completed, revision: Int64(index + 1))))
        }
        let selection = ids + (0..<498).map { "b-\($0)" }
        XCTAssertEqual(try AlbumSyncBackupReport.read(from: queue, localIdentifiers: selection).backedUp, 3)
        // The second page holds c. A successful first page must not become a partial album report.
        let fault = try SQLiteReadInterrupt(
            in: queue, matching: "FROM backup_sync_queue WHERE source_kind=? AND source_id IN (", occurrence: 2)
        defer { fault.stop() }
        XCTAssertThrowsError(try AlbumSyncBackupReport.read(from: queue, localIdentifiers: selection)) {
            XCTAssertEqual($0 as? AlbumSyncError, .mappingStoreUnavailable)
        }
        XCTAssertTrue(fault.fired)
    }
}
