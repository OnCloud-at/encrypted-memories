import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import UploadCore

/// The counts of the queue come from two reads: the states that carry no reason, and the waiting and checking states
/// with their source kind and reason. Together they count every row of every state once.
final class BackupQueueCountsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let day: TimeInterval = 24 * 3600

    private var queueURL: URL!

    private func makeStore() throws -> UploadBackupSyncQueueManifestStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-queue-counts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        queueURL = directory.appendingPathComponent("q.sqlite")
        let store = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: queueURL))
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

    // The hooks of the store exist in debug builds only.
    #if DEBUG
        /// The states without a reason are counted from the state index alone: the stored errors of those rows stay
        /// unread and the count needs no sort. A full grouped read of the queue would scan the table. The plan is the
        /// one of the first statement that a count really prepares.
        func testTheStatesWithoutAReasonAreCountedFromTheIndexAlone() throws {
            let store = try makeStore()
            var statements: [String] = []
            store.onAggregateStatement = { statements.append($0) }
            XCTAssertNotNil(store.queueCounts())
            let counted = try XCTUnwrap(statements.first)
            let plan = store.aggregateReadPlan(of: counted)
            XCTAssertTrue(plan.contains("COVERING INDEX"), "counted from an index: \(plan)")
            XCTAssertFalse(plan.contains("TEMP B-TREE"), "no sort: \(plan)")
        }

        /// Another connection commits between the two reads of a count: a row that leaves a counted state for a checked
        /// state still counts once, because both reads see the file as it was at the start. The other connection is a
        /// plain SQLite handle: a store write ends with a full checkpoint, which waits for the open read.
        func testACommitBetweenTheTwoReadsNeitherCountsARowTwiceNorDropsIt() throws {
            func rowsCounted(by count: (UploadBackupSyncQueueManifestStore) -> Int?) throws -> Int? {
                let store = try makeStore()
                func entry(_ id: String, _ state: UploadBackupSyncQueueState) -> UploadBackupSyncQueueEntry {
                    UploadBackupSyncQueueEntry(
                        source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: id),
                        revision: UploadBackupRevision(rawValue: 1), originalFilename: "\(id).heic", state: state,
                        updatedAt: now)
                }
                XCTAssertTrue(store.upsertBatch([entry("moving", .queuedForUpload), entry("staying", .completed)]))
                var other: OpaquePointer?
                XCTAssertEqual(sqlite3_open_v2(queueURL.path, &other, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
                defer { sqlite3_close(other) }
                store.betweenAggregateReads = {
                    let moved = "UPDATE backup_sync_queue SET state='discovered' WHERE source_id='moving';"
                    XCTAssertEqual(sqlite3_exec(other, moved, nil, nil, nil), SQLITE_OK)
                }
                return count(store)
            }
            XCTAssertEqual(try rowsCounted { $0.summary(now: self.now)?.total }, 2)
            XCTAssertEqual(try rowsCounted { $0.queueCounts()?.rows.values.reduce(0, +) }, 2)
        }

        /// SQLite ends the whole transaction of a connection when a statement fails with an I/O or memory error, a read
        /// included. The count then returns nothing, and the queue answers again once the database does: the failed
        /// statement is a transient failure and a commit of the ended transaction adds no lasting one.
        func testACountWhoseTransactionSqliteEndedLeavesTheQueueRecoverable() throws {
            let store = try makeStore()
            XCTAssertTrue(
                store.upsert(
                    UploadBackupSyncQueueEntry(
                        source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "known"),
                        revision: UploadBackupRevision(rawValue: 1), originalFilename: "known.heic",
                        state: .discovered, updatedAt: now)))
            let connection = try storeConnection(store)
            let fault = try SQLiteReadInterrupt(in: store, matching: "last_error, COUNT(*)")
            defer { fault.stop() }
            // The hook ends the transaction as SQLite does after the error; the interrupt then fails the second read.
            store.betweenAggregateReads = {
                _ = connection.database.map { sqlite3_exec($0, "ROLLBACK;", nil, nil, nil) }
            }

            XCTAssertNil(store.queueCounts())
            XCTAssertTrue(fault.fired)
            XCTAssertTrue(store.isOperational(), "the transient failure is forgotten once the database answers")
            store.betweenAggregateReads = nil
            XCTAssertEqual(store.queueCounts()?.rows[.discovered], 1)
        }
    #endif
}
