import Foundation
import PhotosCore
import SQLite3

/// Only queue recovery can reserve a catalog replay or mark it complete.
package protocol BackupCatalogReplayStore: Sendable {
    func isOperational() -> Bool
    func count() -> Int?
    func catalogReplayState() -> UploadBackupCatalogReplayState?
    func setCatalogReplayState(_ state: UploadBackupCatalogReplayState) -> Bool
}

extension UploadBackupSyncQueueManifestStore: BackupCatalogReplayStore {}

/// Persistent sync work queue (`upload-backup-sync-queue-v1.sqlite`). The queue stores source
/// identities and revisions, not temporary export URLs; platform adapters rematerialize resources
/// when work resumes after a launch, background wake, or extension invocation.
public final class UploadBackupSyncQueueManifestStore: UploadBackupSyncQueueStore, @unchecked Sendable {
    #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
        enum ProblemReadEvent { case healthProbe, willLock, didLock, statement, step, row, didUnlock }
        var onProblemReadEvent: ((ProblemReadEvent) -> Void)?
        var onIndexRow: ((OpaquePointer?) -> Void)?
    #endif
    #if DEBUG
        /// Runs between the two statements of a whole-queue count, with the connection lock held. A test commits
        /// through another connection here.
        var betweenAggregateReads: (() -> Void)?
        /// Receives the text of each statement of a whole-queue count before it is prepared.
        var onAggregateStatement: ((String) -> Void)?
    #endif
    public static let databaseFileName = "upload-backup-sync-queue-v1.sqlite"

    private static let schemaVersion = 2
    private static let schemaVersionRow = SQLiteInfoTableVersion(
        table: "backup_sync_queue_info", version: schemaVersion, stampReplacesExistingRow: true)
    private static let catalogReplayStateKey = "catalog_replay_state"
    private let connection: SQLiteStoreConnection
    private var db: OpaquePointer? { connection.database }
    private let observerLock = NSLock()
    let decisionLock = NSLock()
    private let legacyObserverID = UUID()
    private var changeObservers: [UUID: @Sendable (UploadBackupSyncQueueChange) -> Void] = [:]
    private let supportTrail: SupportEventTrail
    /// True while `temp.backup_local_read_failure` holds the list that background claims read (#274). The list lives
    /// with this connection only; the queue file and its schema never contain it. Read and write under the lock.
    private var localReadFailureHintsLoaded = false
    /// True while `temp.backup_held_upload` lists rows that no runnable-set query returns. Same lifetime and lock.
    private var listsHeldUploads = false

    public init?(
        url: URL, policy: LibraryDatabasePolicy = .conservative, supportTrail: SupportEventTrail = .shared
    ) {
        self.supportTrail = supportTrail
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // This queue can contain the only durable receipt for a remotely committed upload.
        // Open failures must therefore fail closed and leave the database untouched for a
        // compatible future build or explicit recovery. Never replace it with an empty queue.
        guard let handle = Self.openOnce(url: url, policy: policy) else { return nil }
        // An automatic checkpoint can copy frames before `synchronizeToDisk()` runs; they need the same sync.
        SQLiteStoreSchemaGate.enableFullSyncCheckpoints(handle)
        connection = SQLiteStoreConnection(database: handle)
        SupportDiagnosticsSources.shared.registerQueue(self, key: url.standardizedFileURL.path)
    }

    deinit { close() }

    /// A transient failure stops the store only until the database answers again. Every read of the rows is complete
    /// and throws `SQLiteStoreUnknownReadError` when it cannot run, so a forgotten failure never turns a failed read
    /// into a decision or into an answer of no row (#1004).
    public func isOperational() -> Bool {
        #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
            onProblemReadEvent?(.healthProbe)
        #endif
        return connection.isOperationalAfterTransientFailure()
    }

    public func recordedFailureCount() -> UInt64 { connection.recordedFailureCount() }

    /// Starts a read under `connection.withLock`. A read refuses an open transaction or a lasting failure.
    private func beginReadLocked() throws {
        if !readerMayProceedLocked() { throw SQLiteStoreUnknownReadError() }
    }

    /// Complete decision reads refuse an open transaction or a lasting failure. Call under `connection.withLock`.
    private func readerMayProceedLocked() -> Bool {
        guard let db else { return false }
        guard sqlite3_get_autocommit(db) != 0 else { return false }
        guard !connection.operationFailed || connection.failuresAreTransient else { return false }
        return true
    }

    /// Records a predicate under `withLock`, with the extended code of the failed SQLite call. A busy, locked, full,
    /// interrupted, out-of-memory or I/O failure stops the store until `isOperational()` finds the database answering
    /// again. Any other failure, and an I/O failure that reports damaged data (SQLITE_IOERR_DATA,
    /// SQLITE_IOERR_CORRUPTFS), stops it until the store is opened again.
    @discardableResult
    private func requireOperational(_ condition: Bool) -> Bool {
        connection.requireOperationalRecordingSQLiteError(condition)
    }

    /// Marks the store failed only when no failure was recorded yet. A `withDurableCommits` body that failed already
    /// recorded its own extended code; a second mark with a stale code could turn a transient failure into a lasting
    /// one (#1004).
    private func markFailedOnceUnrecorded() {
        if !connection.operationFailed {
            connection.markFailed(resultCode: db.map { sqlite3_extended_errcode($0) })
        }
    }

    /// Runs `body` with durable commits. When the setup cannot raise durability, the body never runs and the setup's
    /// own code is recorded, also after an earlier failure: a lasting PRAGMA refusal must not hide behind an earlier
    /// transient one. A body that ran records its own failures (#1004, row 9).
    private func withDurableCommitsRecordingSetup<T>(_ body: () -> T) -> T? {
        var bodyRan = false
        let result = SQLiteStoreSchemaGate.withDurableCommits(db) { () -> T in
            bodyRan = true
            return body()
        }
        if !bodyRan { markFailedWithFreshStepCode() }
        return result
    }

    /// Marks the store failed with the failed step's own extended code, replacing any earlier recorded failure. The
    /// caller invokes it right after a failed `sqlite3_step`, so the code is fresh. A lasting code must survive even
    /// when a transient failure was recorded earlier and no health check ran in between (#1004).
    private func markFailedWithFreshStepCode() {
        connection.markFailed(resultCode: db.map { sqlite3_extended_errcode($0) })
    }

    /// A full checkpoint moves every committed transaction from the WAL into the database file and syncs that file;
    /// `checkpoint_fullfsync`, set when the store opens, makes the sync an `F_FULLFSYNC`. A busy or partial checkpoint
    /// returns false.
    public func synchronizeToDisk() -> Bool {
        connection.withLock {
            SQLiteStoreSchemaGate.synchronizeToDisk(db, operationFailed: connection.operationFailed)
        }
    }

    public func close() { connection.close() }

    /// A new queue row survives a power loss once its commit returns. A catalog row written after it marks the photo
    /// as seen, so a lost queue row would leave the photo out of the backup (#352).
    /// Classifies new work inside the same transaction that commits the upserts. An offered runnable state alone
    /// is not an enqueue: an advanced row can keep its state, and an unchanged waiting row adds no work.
    private func upsertBatchUnobserved(_ entries: [UploadBackupSyncQueueEntry]) -> UploadBackupSyncQueueChange? {
        connection.withLock {
            let change =
                withDurableCommitsRecordingSetup { () -> UploadBackupSyncQueueChange? in
                    var write: OpaquePointer?
                    var prior: OpaquePointer?
                    guard
                        requireOperational(
                            sqlite3_prepare_v2(db, Self.upsertSQL, -1, &write, nil) == SQLITE_OK),
                        requireOperational(
                            sqlite3_prepare_v2(
                                db,
                                """
                                SELECT state IN (\(Self.runnableStateList)), updated_at,
                                       state IN (\(Self.upsertReplaceableStateList)), state, last_error,
                                       remote_commit_reconciliation IS NOT NULL
                                FROM backup_sync_queue
                                WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=?;
                                """, -1, &prior, nil) == SQLITE_OK)
                    else {
                        sqlite3_finalize(write)
                        sqlite3_finalize(prior)
                        return nil
                    }
                    defer {
                        sqlite3_finalize(write)
                        sqlite3_finalize(prior)
                    }

                    var enqueued = false
                    let committed = connection.immediateTransaction {
                        for entry in entries {
                            sqlite3_reset(prior)
                            sqlite3_clear_bindings(prior)
                            // A failed bind is recorded on the connection; the batch rolls back (#1194).
                            guard connection.bindUploadSource(entry.source, to: prior, from: 1) else { return false }
                            sqlite3_bind_int64(prior, 4, entry.revision.rawValue)
                            let result = sqlite3_step(prior)
                            if result == SQLITE_ROW {
                                // Only a guarded reopen can replace a settled file's size. A stale scan must
                                // neither settle reopened work nor change a claim or receipt.
                                let wasReplaceable = sqlite3_column_int(prior, 2) != 0
                                if entry.source.kind == .fileURL,
                                    !wasReplaceable || entry.state == .alreadyBackedUp
                                        || sqlite3_column_int(prior, 5) != 0
                                {
                                    sqlite3_reset(prior)
                                    continue
                                }
                                let priorState = columnText(prior, 3).flatMap(
                                    UploadBackupSyncQueueState.init(rawValue:))
                                if let priorState,
                                    UploadBackupSyncQueueEntry.isDismissedSourceRecheck(
                                        sourceKind: entry.source.kind, state: priorState,
                                        lastError: columnText(prior, 4))
                                {
                                    sqlite3_reset(prior)
                                    continue
                                }
                                if Self.runnableStates.contains(entry.state.rawValue) {
                                    let wasRunnable = sqlite3_column_int(prior, 0) != 0
                                    let becomesEarlier =
                                        entry.updatedAt.timeIntervalSince1970 < sqlite3_column_double(prior, 1)
                                    enqueued = enqueued || (wasReplaceable && (!wasRunnable || becomesEarlier))
                                }
                            } else if result == SQLITE_DONE {
                                enqueued = enqueued || Self.runnableStates.contains(entry.state.rawValue)
                            } else {
                                // The step just failed, so its extended code is fresh. Record it even when an earlier
                                // transient failure is already recorded: a lasting code must not be dropped by it (#1004).
                                markFailedWithFreshStepCode()
                                return false
                            }
                            sqlite3_reset(prior)
                            sqlite3_reset(write)
                            sqlite3_clear_bindings(write)
                            guard (try? bind(entry, to: write)) != nil,
                                requireOperational(sqlite3_step(write) == SQLITE_DONE)
                            else { return false }
                        }
                        return true
                    }
                    guard committed else { return nil }
                    return UploadBackupSyncQueueChange(sources: entries.map(\.source), enqueued: enqueued)
                } ?? nil
            if change == nil { markFailedOnceUnrecorded() }
            return change
        }
    }

    /// Reads one row. A closed store, a failed bind, a failed statement and a row that does not decode answer unknown
    /// (#1004). A lasting failure with successful SQL still answers the row, as
    /// `testQueueDecodeFailureStaysStickyAfterSuccessfulSQLAndRefusesDurability` pins.
    public func decisionEntry(
        for source: UploadSourceIdentity, revision: UploadBackupRevision
    ) throws -> StoreLookup<UploadBackupSyncQueueEntry> {
        connection.withLock {
            guard let db else { return .unknown }
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        SELECT original_filename, byte_count, state, attempts, last_error, updated_at,
                               remote_commit_reconciliation
                        FROM backup_sync_queue
                        WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=?;
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return .unknown }
            defer { sqlite3_finalize(stmt) }
            // A bind that fails leaves its parameter unset: the query would match no row and answer absent.
            guard connection.bindUploadSource(source, to: stmt, from: 1) else { return .unknown }
            do {
                try connection.requireReadableBinding(resultCode: sqlite3_bind_int64(stmt, 4, revision.rawValue))
            } catch {
                return .unknown
            }
            let result = sqlite3_step(stmt)
            if result == SQLITE_ROW {
                // A row whose stored receipt does not decode is unknown, never an absent row (#1004 B2).
                guard let entry = row(stmt, source: source, revision: revision) else { return .unknown }
                return .found(entry)
            }
            if result != SQLITE_DONE {
                connection.markFailed(resultCode: sqlite3_extended_errcode(db))
                return .unknown
            }
            return .absent
        }
    }

    public func entriesWithRemoteCommitReconciliation(limit: Int) throws -> [UploadBackupSyncQueueEntry] {
        try connection.withLock {
            guard db != nil, !connection.operationFailed else {
                throw UploadRemoteCommitRecoveryError.storeUnavailable
            }
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        SELECT \(Self.entryColumns)
                        FROM backup_sync_queue
                        WHERE remote_commit_reconciliation IS NOT NULL
                        ORDER BY updated_at ASC
                        LIMIT ?;
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { throw UploadRemoteCommitRecoveryError.storeUnavailable }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(clamping: max(1, limit)))

            var entries: [UploadBackupSyncQueueEntry] = []
            var result = sqlite3_step(stmt)
            while result == SQLITE_ROW {
                guard let source = sourceFromColumns(stmt, kindColumn: 0, idColumn: 1, resourceColumn: 2) else {
                    connection.markFailed()
                    throw UploadRemoteCommitRecoveryError.storeUnavailable
                }
                let revision = UploadBackupRevision(rawValue: sqlite3_column_int64(stmt, 3))
                guard let reconciliation = reconciliation(stmt, column: 10) else {
                    connection.markFailed()
                    throw UploadRemoteCommitRecoveryError.malformedReceipt(source, revision)
                }
                // A state this build does not know is unknown, never a failed row (#1583).
                guard let state = columnText(stmt, 6).flatMap(UploadBackupSyncQueueState.init(rawValue:)) else {
                    connection.markFailed()
                    throw UploadRemoteCommitRecoveryError.storeUnavailable
                }
                entries.append(
                    UploadBackupSyncQueueEntry(
                        source: source,
                        revision: revision,
                        originalFilename: columnText(stmt, 4) ?? "",
                        byteCount: sqlite3_column_type(stmt, 5) == SQLITE_NULL
                            ? nil : sqlite3_column_int64(stmt, 5),
                        state: state,
                        attempts: Int(sqlite3_column_int(stmt, 7)),
                        lastError: columnText(stmt, 8),
                        remoteCommitReconciliation: reconciliation,
                        updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9))
                    ))
                result = sqlite3_step(stmt)
            }
            guard requireOperational(result == SQLITE_DONE) else {
                throw UploadRemoteCommitRecoveryError.storeUnavailable
            }
            return entries
        }
    }

    /// The album executor owns this queue while it starts a selection. Retain the unsettled receipts and park
    /// their rows so this selection can drain its own work without replaying those receipts again.
    package func clearAlbumScratchKeepingReceipts() -> Bool {
        connection.withLock {
            let committed = withDurableCommitsRecordingSetup {
                connection.immediateTransaction {
                    requireOperational(
                        sqlite3_exec(
                            db,
                            """
                            DELETE FROM backup_sync_queue WHERE remote_commit_reconciliation IS NULL;
                            UPDATE backup_sync_queue SET state='paused' WHERE remote_commit_reconciliation IS NOT NULL;
                            """, nil, nil, nil) == SQLITE_OK)
                }
            }
            if committed == nil { markFailedOnceUnrecorded() }
            return committed ?? false
        }
    }

    public func decisionNextRunnableDate(
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?
    ) throws -> Date? {
        let exclusion = SourceExclusion(excludedSources, admittingFiles: files, leavesOutHeld: holdsUploads)
        return try connection.withLock {
            try beginReadLocked()
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        "SELECT MIN(updated_at) FROM backup_sync_queue "
                            + "WHERE state IN (\(Self.runnableStateList))\(exclusion.clause);",
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { throw SQLiteStoreUnknownReadError() }
            defer { sqlite3_finalize(stmt) }
            _ = try bind(exclusion, to: stmt, from: 1)
            let result = sqlite3_step(stmt)
            guard requireOperational(result == SQLITE_ROW) else {
                throw SQLiteStoreUnknownReadError()
            }
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
                return nil
            }
            return Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
        }
    }

    /// Internal, not private: test reads of the runnable rows use this same list.
    static let runnableStates: [String] = ["discovered", "queuedForUpload", "needsRemoteReconciliation"]
    /// SQL literal of `runnableStates`; every runnable-set query interpolates this one list.
    private static let runnableStateList = runnableStates.map { "'\($0)'" }.joined(separator: ", ")

    private static let entryColumns = """
        source_kind, source_id, resource, revision_us, original_filename, byte_count,
               state, attempts, last_error, updated_at, remote_commit_reconciliation
        """

    private static func earliestEntrySQL(forState state: String, filter: String = "") -> String {
        "SELECT \(entryColumns) FROM backup_sync_queue WHERE state='\(state)'\(filter) ORDER BY updated_at ASC LIMIT 1"
    }

    public func decisionEarliestRunnableEntry(
        admittingFiles files: BackupFileClaimFilter?
    ) throws -> UploadBackupSyncQueueEntry? {
        let exclusion = SourceExclusion([], admittingFiles: files, leavesOutHeld: holdsUploads)
        let perState = Self.runnableStates
            .map { "SELECT * FROM (\(Self.earliestEntrySQL(forState: $0, filter: exclusion.clause)))" }
            .joined(separator: " UNION ALL ")
        return try earliestEntry(sql: "SELECT * FROM (\(perState)) ORDER BY updated_at ASC LIMIT 1;") { stmt in
            var parameter: Int32 = 1
            for _ in Self.runnableStates { parameter = try bind(exclusion, to: stmt, from: parameter) }
        }
    }

    /// True when any row carries one of `states`. False is a real answer only after a successful read; a read that
    /// could not run throws `SQLiteStoreUnknownReadError`, because the recovering health probe cannot recheck a false
    /// afterwards (#1004). The answer gates scans and "queue drained" claims.
    public func containsAny(in states: [UploadBackupSyncQueueState]) throws -> Bool {
        guard !states.isEmpty else { return false }
        let values = states.map { "'\($0.rawValue)'" }.joined(separator: ",")
        return try connection.withLock {
            guard let db else { throw SQLiteStoreUnknownReadError() }
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db, "SELECT 1 FROM backup_sync_queue WHERE state IN (\(values)) LIMIT 1;", -1, &stmt, nil
                    ) == SQLITE_OK)
            else { throw SQLiteStoreUnknownReadError() }
            defer { sqlite3_finalize(stmt) }
            let result = sqlite3_step(stmt)
            if result == SQLITE_ROW { return true }
            if result != SQLITE_DONE {
                connection.markFailed(resultCode: sqlite3_extended_errcode(db))
                throw SQLiteStoreUnknownReadError()
            }
            return false
        }
    }

    /// Selects and moves runnable rows to `checking` in one transaction. With `ordersLocalReadFailuresLast` and a loaded
    /// list, rows of listed photos come last, and each row says whether its photo is listed; otherwise the order is the
    /// normal one, and every answer is `unknown`.
    private func claimRunnableUnobserved(
        limit: Int, claimedAt: Date, excludedSources: [UploadSourceIdentity], files: BackupFileClaimFilter?,
        ordersLocalReadFailuresLast: Bool = false
    ) -> [UploadBackupClaimedEntry]? {
        let exclusion = SourceExclusion(excludedSources, admittingFiles: files, leavesOutHeld: holdsUploads)
        return connection.withLock {
            guard ordersLocalReadFailuresLast, localReadFailureHintsLoaded else {
                return claimRunnableLocked(limit: limit, claimedAt: claimedAt, exclusion: exclusion).rows
            }
            let ordered = claimRunnableLocked(
                limit: limit, claimedAt: claimedAt, exclusion: exclusion, readsList: true)
            guard ordered.listReadFailed else { return ordered.rows }
            // The list is a cache of this connection: a failed read of it drops the list and never marks the queue
            // failed. The claim then runs again in a new transaction, in the normal order.
            localReadFailureHintsLoaded = false
            return claimRunnableLocked(limit: limit, claimedAt: claimedAt, exclusion: exclusion).rows
        }
    }

    /// Call inside `withLock`. One claim transaction. With `readsList`, a failed prepare or step of the select ends the
    /// transaction without a change and without marking the queue failed, and `listReadFailed` is true.
    private func claimRunnableLocked(
        limit: Int, claimedAt: Date, exclusion: SourceExclusion, readsList: Bool = false
    ) -> (rows: [UploadBackupClaimedEntry]?, listReadFailed: Bool) {
        let clampedLimit = max(1, limit)
        var claimed: [UploadBackupClaimedEntry] = []
        var listReadFailed = false
        var updateStmt: OpaquePointer?
        // The update statement ends after the transaction, as before.
        defer { sqlite3_finalize(updateStmt) }
        let committed = connection.immediateTransaction {
            let selected: [UploadBackupClaimedEntry]
            if readsList {
                let sql = Self.claimSelectSQL(
                    stateFilter: "state IN (\(Self.runnableStateList))", dueTerm: "updated_at", exclusion: exclusion,
                    readsList: true)
                switch readClaimRows(
                    sql: sql, claimedAt: claimedAt, exclusion: exclusion, limit: clampedLimit, readsList: true)
                {
                case .rows(let rows): selected = rows
                case .listReadFailed:
                    listReadFailed = true
                    return false
                case .failed: return false
                }
            } else {
                guard let rows = selectRunnable(limit: clampedLimit, claimedAt: claimedAt, exclusion: exclusion)
                else { return false }
                selected = rows
            }

            guard !selected.isEmpty else { return true }

            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        UPDATE backup_sync_queue
                        SET state='checking', updated_at=?
                        WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=?
                          AND state IN (\(Self.runnableStateList));
                        """,
                        -1, &updateStmt, nil
                    ) == SQLITE_OK)
            else {
                return false
            }
            for selection in selected {
                let entry = selection.entry
                sqlite3_reset(updateStmt)
                sqlite3_clear_bindings(updateStmt)
                sqlite3_bind_double(updateStmt, 1, claimedAt.timeIntervalSince1970)
                guard connection.bindUploadSource(entry.source, to: updateStmt, from: 2) else {
                    return false
                }
                sqlite3_bind_int64(updateStmt, 5, entry.revision.rawValue)
                guard requireOperational(sqlite3_step(updateStmt) == SQLITE_DONE),
                    requireOperational(sqlite3_changes(db) > 0)
                else {
                    return false
                }
                claimed.append(selection)
            }

            return true
        }
        return (committed ? claimed : nil, listReadFailed)
    }

    /// The most due rows that one claim sorts. More due rows are read state by state in index order instead.
    static let sortedClaimDueLimit = 256

    private enum ClaimRead {
        case rows([UploadBackupClaimedEntry])
        /// The read of a list-ordered claim failed; only the list is dropped, the queue is not marked failed.
        case listReadFailed
        case failed
    }

    /// Every read of claim candidates matches the revision, update time and source order in `inClaimOrder`.
    static let claimOrderSQL = "revision_us DESC, updated_at ASC, source_kind ASC, source_id ASC, resource ASC"

    /// The claim order is newest revision first, then the oldest update. `dueTerm` is `updated_at` or `+updated_at`: the
    /// unary plus keeps the due test from choosing the `updated_at` index, so the read of one state follows
    /// `backup_sync_queue_priority_idx` and stops after `LIMIT` due rows instead of sorting every due row.
    private static func claimSelectSQL(
        stateFilter: String, dueTerm: String, exclusion: SourceExclusion, readsList: Bool
    ) -> String {
        let listColumn =
            readsList
            ? """
            ,
                   EXISTS(SELECT 1 FROM temp.backup_local_read_failure h
                          WHERE h.source_kind = backup_sync_queue.source_kind
                            AND h.source_id = backup_sync_queue.source_id) AS local_read_failed
            """ : ""
        return """
            SELECT \(entryColumns)\(listColumn)
            FROM backup_sync_queue
            WHERE \(stateFilter)
              AND \(dueTerm) <= ?\(exclusion.clause)
            ORDER BY \(readsList ? "local_read_failed ASC, " : "")\(claimOrderSQL)
            LIMIT ?;
            """
    }

    /// Call inside the claim transaction. One select of claim candidates; a failure marks the queue failed, except
    /// that a failed list-ordered read only reports `listReadFailed`.
    private func readClaimRows(
        sql: String, claimedAt: Date, exclusion: SourceExclusion, limit: Int, readsList: Bool
    ) -> ClaimRead {
        var selectStmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, sql, -1, &selectStmt, nil) == SQLITE_OK
        if readsList, !prepared {
            sqlite3_finalize(selectStmt)
            return .listReadFailed
        }
        guard requireOperational(prepared) else { return .failed }
        sqlite3_bind_double(selectStmt, 1, claimedAt.timeIntervalSince1970)
        // An exclusion that does not bind must not hide every row of its kind (#1194).
        guard let limitParameter = try? bind(exclusion, to: selectStmt, from: 2) else {
            sqlite3_finalize(selectStmt)
            return .failed
        }
        sqlite3_bind_int(selectStmt, limitParameter, Int32(clamping: limit))
        var selected: [UploadBackupClaimedEntry] = []
        var selectResult = sqlite3_step(selectStmt)
        while selectResult == SQLITE_ROW {
            guard let source = sourceFromColumns(selectStmt, kindColumn: 0, idColumn: 1, resourceColumn: 2)
            else {
                connection.markFailed()
                sqlite3_finalize(selectStmt)
                return .failed
            }
            let revision = UploadBackupRevision(rawValue: sqlite3_column_int64(selectStmt, 3))
            guard let entry = row(selectStmt, source: source, revision: revision, offset: 4) else {
                sqlite3_finalize(selectStmt)
                return .failed
            }
            let localReadFailure: StoreLookup<Void> =
                readsList ? (sqlite3_column_int(selectStmt, 11) != 0 ? .found(()) : .absent) : .unknown
            selected.append(UploadBackupClaimedEntry(entry: entry, localReadFailure: localReadFailure))
            selectResult = sqlite3_step(selectStmt)
        }
        sqlite3_finalize(selectStmt)
        if readsList, selectResult != SQLITE_DONE { return .listReadFailed }
        guard requireOperational(selectResult == SQLITE_DONE) else { return .failed }
        return .rows(selected)
    }

    /// How one claim reads its candidates, chosen from capped counts of the due rows.
    enum ClaimReadPlan: Equatable {
        /// No row is due.
        case none
        /// One select over the three runnable states: at most `sortedClaimDueLimit` rows are due, so sorting them is
        /// cheap, or a file claim filter is present and the claim keeps the read of before.
        case single
        /// One select per state, merged in claim order. A state in `walking` follows the revision index, which already
        /// holds the order; every other state is sorted as `single` does.
        case byState(walking: [String])
    }

    /// Call inside the claim transaction. The claim takes the first `limit` due rows of the three runnable states in claim
    /// order. Nil when a read failed.
    private func selectRunnable(
        limit: Int, claimedAt: Date, exclusion: SourceExclusion
    ) -> [UploadBackupClaimedEntry]? {
        guard let plan = claimReadPlanLocked(claimedAt: claimedAt, admittingFiles: exclusion.files) else { return nil }
        switch plan {
        case .none:
            return []
        case .single:
            let sql = Self.claimSelectSQL(
                stateFilter: "state IN (\(Self.runnableStateList))", dueTerm: "updated_at", exclusion: exclusion,
                readsList: false)
            guard
                case .rows(let rows) = readClaimRows(
                    sql: sql, claimedAt: claimedAt, exclusion: exclusion, limit: limit, readsList: false)
            else { return nil }
            return rows
        case .byState(let walking):
            // Each state is read alone, in claim order, with its own `LIMIT`; the first `limit` rows of the merged
            // answers are the first `limit` rows of the union.
            var candidates: [UploadBackupClaimedEntry] = []
            for state in Self.runnableStates {
                let sql = Self.runnableStateSQL(state: state, walking: walking.contains(state), exclusion: exclusion)
                guard
                    case .rows(let rows) = readClaimRows(
                        sql: sql, claimedAt: claimedAt, exclusion: exclusion, limit: limit, readsList: false)
                else { return nil }
                candidates += rows
            }
            return Array(UploadBackupSyncQueueEntry.inClaimOrder(candidates, entry: \.entry).prefix(limit))
        }
    }

    /// Which read a claim uses, and what each read costs:
    /// - With a file claim filter (the macOS folder queue) the claim keeps the one select that sorts every due row, and
    ///   runs no count. The filter can refuse many due rows (a blocked volume), and a walk of the revision index would
    ///   look up each refused row one by one. This read costs what it cost before.
    /// - Up to `sortedClaimDueLimit` due rows run the same select. The count that tells this reads at most
    ///   `sortedClaimDueLimit + 1` index entries.
    /// - More due rows would sort a long first backup on every claim, so each state is read in revision order instead.
    ///   A state follows the revision index only when at most `sortedClaimDueLimit` of its rows are not due yet: the
    ///   walk passes those rows, and a state with more of them keeps the sorted read.
    ///
    /// Both counts read index entries only and ignore the excluded sources: the sources that the exclusion names are
    /// the few that run now, so they change a count by a handful of rows at most.
    private func claimReadPlanLocked(claimedAt: Date, admittingFiles files: BackupFileClaimFilter?) -> ClaimReadPlan? {
        if files != nil { return .single }
        let cap = Self.sortedClaimDueLimit + 1
        guard
            let due = cappedCount(
                """
                SELECT COUNT(*) FROM (
                  SELECT 1 FROM backup_sync_queue WHERE state IN (\(Self.runnableStateList))
                    AND updated_at <= ? LIMIT \(cap));
                """, claimedAt: claimedAt)
        else { return nil }
        if due == 0 { return ClaimReadPlan.none }
        if due <= Self.sortedClaimDueLimit { return .single }
        var walking: [String] = []
        for state in Self.runnableStates {
            guard
                let later = cappedCount(
                    "SELECT COUNT(*) FROM (SELECT 1 FROM backup_sync_queue WHERE state='\(state)' AND updated_at > ? LIMIT \(cap));",
                    claimedAt: claimedAt)
            else { return nil }
            if later <= Self.sortedClaimDueLimit { walking.append(state) }
        }
        return .byState(walking: walking)
    }

    /// The read of one runnable state. `+updated_at` keeps the due test from choosing the `updated_at` index, so the
    /// read follows `backup_sync_queue_priority_idx` and stops after `LIMIT` due rows.
    private static func runnableStateSQL(state: String, walking: Bool, exclusion: SourceExclusion) -> String {
        claimSelectSQL(
            stateFilter: "state='\(state)'", dueTerm: walking ? "+updated_at" : "updated_at", exclusion: exclusion,
            readsList: false)
    }

    /// The read plan of a claim at `claimedAt`, as the claim would choose it now. For tests.
    func claimReadPlan(claimedAt: Date, admittingFiles files: BackupFileClaimFilter? = nil) -> ClaimReadPlan? {
        connection.withLock { claimReadPlanLocked(claimedAt: claimedAt, admittingFiles: files) }
    }

    /// The SQLite plan of the read of one runnable state. For tests.
    func runnableReadPlan(of state: String, walking: Bool) -> String {
        connection.withLock {
            SQLiteBinding.queryPlan(
                of: Self.runnableStateSQL(
                    state: state, walking: walking, exclusion: SourceExclusion([], leavesOutHeld: listsHeldUploads)),
                in: db)
        }
    }

    /// The count of a `COUNT(*)` read with `claimedAt` as its one parameter. Nil when the read failed.
    private func cappedCount(_ sql: String, claimedAt: Date) -> Int? {
        var stmt: OpaquePointer?
        guard requireOperational(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK) else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, claimedAt.timeIntervalSince1970)
        guard requireOperational(sqlite3_step(stmt) == SQLITE_ROW) else { return nil }
        return Int(sqlite3_column_int(stmt, 0))
    }

    /// Streams the rows that keep the backup incomplete, newest revision first, until `body` returns false.
    /// A waiting row counts only when its text is an issue record; an older build's message is no problem.
    /// `body` runs under the store's lock and must not call the store.
    /// After a throw the caller must discard every row it received.
    public func decisionForEachProblemEntry(_ body: (UploadBackupSyncQueueEntry) -> Bool) throws {
        #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
            onProblemReadEvent?(.willLock)
            defer { onProblemReadEvent?(.didUnlock) }
        #endif
        try connection.withLock {
            try beginReadLocked()
            #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
                onProblemReadEvent?(.didLock)
                onProblemReadEvent?(.statement)
            #endif
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        SELECT \(Self.entryColumns)
                        FROM backup_sync_queue
                        WHERE state IN ('failed', 'failedPermanent', 'sourceMissing', 'blockedByDraft')
                           OR (state IN ('discovered', 'queuedForUpload') AND substr(last_error, 1, ?) = ?)
                        ORDER BY revision_us DESC, updated_at ASC;
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { throw SQLiteStoreUnknownReadError() }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(BackupIssueRecord.storagePrefix.count))
            try connection.bindText(stmt, 2, BackupIssueRecord.storagePrefix)
            #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
                onProblemReadEvent?(.step)
            #endif
            var stepResult = sqlite3_step(stmt)
            while stepResult == SQLITE_ROW {
                #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
                    onProblemReadEvent?(.row)
                #endif
                guard let source = sourceFromColumns(stmt, kindColumn: 0, idColumn: 1, resourceColumn: 2) else {
                    connection.markFailed()
                    throw SQLiteStoreUnknownReadError()
                }
                let revision = UploadBackupRevision(rawValue: sqlite3_column_int64(stmt, 3))
                guard let entry = row(stmt, source: source, revision: revision, offset: 4) else {
                    throw SQLiteStoreUnknownReadError()
                }
                if !entry.isDismissedSourceRecheck, !body(entry) { return }
                #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
                    onProblemReadEvent?(.step)
                #endif
                stepResult = sqlite3_step(stmt)
            }
            guard requireOperational(stepResult == SQLITE_DONE) else {
                throw SQLiteStoreUnknownReadError()
            }
        }
    }

    private static let latestProblem = """
        state NOT IN ('completed','alreadyBackedUp') AND NOT EXISTS (
          SELECT 1 FROM backup_sync_queue AS newer
          WHERE newer.source_kind = backup_sync_queue.source_kind AND newer.source_id = backup_sync_queue.source_id
            AND newer.revision_us > backup_sync_queue.revision_us)
        """

    /// Decode on a short-lived reader. Neither the queue writer nor a main-thread health check waits for the scan.
    func problemIndex() -> BackupProblemSnapshot.Index? {
        guard isOperational() else { return nil }
        #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
            onProblemReadEvent?(.willLock)
        #endif
        guard
            let path = connection.withLock({ db.flatMap { sqlite3_db_filename($0, "main").map(String.init(cString:)) } }
            )
        else { return nil }
        var reader: OpaquePointer?
        defer { sqlite3_close(reader) }
        guard sqlite3_open_v2(path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        let result = scanProblems(reader)
        return isOperational() ? result : nil
    }

    /// Fresh choices use the list winner. A replay checks each recorded revision before grouping.
    private func scanProblems(
        _ reader: OpaquePointer?, source target: UploadSourceIdentity? = nil, keys: [ProblemKey]? = nil,
        replay: (choice: DeletionDecisionRow.Choice, revisions: Set<Int64>)? = nil,
        winner: ((UploadBackupSyncQueueEntry, ProblemKey) -> Void)? = nil
    ) -> BackupProblemSnapshot.Index? {
        let filter =
            keys.map {
                " AND (source_kind, source_id) IN (SELECT source_kind, source_id FROM backup_sync_queue WHERE rowid IN ("
                    + $0.map { String($0.row) }.joined(separator: ",") + "))"
            } ?? (target == nil ? "" : " AND source_kind=? AND source_id=?")
        let sql = """
            SELECT source_kind, source_id, resource, revision_us, state, last_error, updated_at, rowid,
                   (\(Self.latestProblem)) AS latest, remote_commit_reconciliation
            FROM backup_sync_queue
            WHERE state NOT IN ('completed','alreadyBackedUp')\(filter)
            ORDER BY source_kind DESC, source_id DESC, resource DESC, revision_us DESC
            """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(reader, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        if let target {
            guard SQLiteBinding.text(stmt, 1, target.kind.rawValue) == SQLITE_OK,
                SQLiteBinding.text(stmt, 2, target.identifier) == SQLITE_OK
            else { return nil }
        }
        typealias Cause = BackupProblemSnapshot.Cause
        struct Failure: Hashable {
            let kind: UploadSourceIdentity.Kind
            let state: UploadBackupSyncQueueState
            let error: String?
            let receipt: Bool
        }
        final class Group {
            var keys: [BackupProblemSnapshot.Key] = []
            var earliest: Date?
        }
        var groups: [Cause: Group] = [:]
        struct Detail {
            let group: BackupPhotoGroup
            let destination: Group?
            let retry: BackupIssueRecord?
        }
        // Decode repeated causes once per scan. Unique diagnostic strings must not grow with the library.
        let now = Date()
        var cache: [Failure: Detail] = [:]
        var result = BackupProblemSnapshot.Index()
        var last: (entry: UploadBackupSyncQueueEntry, detail: Detail, key: BackupProblemSnapshot.Key)?
        func reconciliationDetail(_ entry: UploadBackupSyncQueueEntry) -> Detail {
            let item = BackupFailedItem(entry: entry, record: nil, now: now, forList: true, receipt: true)
            let cause = Cause(item, reason: .waiting)
            let destination = groups[cause] ?? Group()
            groups[cause] = destination
            return Detail(group: .waiting, destination: destination, retry: nil)
        }
        func append() {
            guard let last, let destination = last.detail.destination else { return }
            winner?(last.entry, last.key)
            destination.keys.append(last.key)
            if let date = BackupFailedItem.effectiveNextAttempt(last.detail.retry, entry: last.entry) {
                destination.earliest = min(destination.earliest ?? date, date)
            }
        }
        #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
            onProblemReadEvent?(.statement)
        #endif
        while true {
            #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
                onProblemReadEvent?(.step)
            #endif
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW, !Task.isCancelled,
                let kind = columnText(stmt, 0).flatMap(UploadSourceIdentity.Kind.init(rawValue:)),
                let id = columnText(stmt, 1), let resource = columnText(stmt, 2),
                let state = columnText(stmt, 4).flatMap(UploadBackupSyncQueueState.init(rawValue:))
            else { return nil }
            #if DEBUG || ENCRYPTED_MEMORIES_PROBLEM_LIST_BENCHMARK
                onProblemReadEvent?(.row)
                onIndexRow?(reader)
            #endif
            let source = UploadSourceIdentity(kind: kind, identifier: id, resource: .init(rawValue: resource))
            let revision = sqlite3_column_int64(stmt, 3)
            let error = columnText(stmt, 5)
            let entry = UploadBackupSyncQueueEntry(
                source: source, revision: .init(rawValue: revision), originalFilename: "", state: state,
                lastError: error, updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6)))
            let receipt = sqlite3_column_type(stmt, 9) != SQLITE_NULL
            if target != nil, receipt, reconciliation(stmt, column: 9) == nil { return nil }
            let key = ProblemKey(
                sqlite3_column_int64(stmt, 7), source: source, revision: revision,
                state: state, error: error, receipt: receipt)
            if let replay {
                guard source == target, replay.revisions.contains(revision), entry.acceptsDeletionChoice(replay.choice)
                else { continue }
                guard !receipt else { return nil }
                result.siblings[source, default: [:]][entry.revision] = key
                continue
            }
            if sqlite3_column_int(stmt, 8) == 0 {
                if let current = last?.entry, current.source == source,
                    current.endedDeletedInProton
                        ? entry.acceptsDeletionChoice(.backUpAgain)
                        : current.waitsForDeletionQuestion && entry.waitsForDeletionQuestion
                {
                    if receipt { last?.detail = reconciliationDetail(current) }
                    if let currentKey = last?.key {
                        result.siblings[source, default: [current.revision: currentKey]][entry.revision] = key
                    }
                }
                continue
            }
            let failure = Failure(kind: kind, state: state, error: error, receipt: receipt)
            let detail: Detail
            if let known = cache[failure] {
                detail = known
            } else {
                let record = BackupIssueRecord.decode(error)
                let group = BackupPhotoGroup.of(state: state, record: record, sourceKind: kind)
                let item = BackupFailedItem(entry: entry, record: record, now: now, forList: true, receipt: receipt)
                var destination: Group?
                if let reason = item.listReason {
                    let cause = Cause(item, reason: reason)
                    destination = groups[cause] ?? Group()
                    groups[cause] = destination
                }
                detail = Detail(
                    group: receipt ? .waiting : group, destination: destination,
                    retry: item.category == .automatic ? record : nil)
                if cache.count < 256 { cache[failure] = detail }
            }
            guard detail.destination != nil else { continue }
            let group = detail.group
            if let prior = last, prior.entry.source.kind == kind, prior.entry.source.identifier == id {
                if BackupPhotoGroup.merged(prior.detail.group, group) != group
                    || (prior.detail.group == group && prior.entry.waitsForDeletionQuestion)
                {
                    continue
                }
            } else {
                append()
            }
            last = (entry, detail, key)
        }
        append()
        // Reading the primary key backwards keeps revisions newest first without a per-photo SQL sort.
        for (cause, group) in groups where !group.keys.isEmpty {
            group.keys.reverse()
            result.keys[cause] = group.keys
            result.retry[cause] = group.earliest
        }
        return result
    }

    private typealias ProblemKey = BackupProblemSnapshot.Key

    /// Nil is an unreadable photo. An empty answer proves this question is no longer open.
    private func decisionLocked(
        _ source: UploadSourceIdentity, _ choice: DeletionDecisionRow.Choice, recorded: Set<Int64>? = nil
    )
        -> BackupProblemSnapshot.Proof?
    {
        var match: (UploadBackupRevision, ProblemKey)?
        guard
            let index = scanProblems(
                db, source: source, replay: recorded.map { (choice, $0) },
                winner: { entry, key in
                    if entry.source == source, entry.acceptsDeletionChoice(choice) { match = (entry.revision, key) }
                })
        else { return nil }
        if recorded != nil { return index.siblings[source] ?? [:] }
        guard let (revision, key) = match, index.causes.contains(where: { $0.actions.contains(.backUpAgain) })
        else { return [:] }
        return index.siblings[source] ?? [revision: key]
    }

    func decision(
        _ source: UploadSourceIdentity, _ choice: DeletionDecisionRow.Choice, recorded: Set<Int64>? = nil
    ) throws -> BackupProblemSnapshot.Proof {
        guard isOperational(),
            let proof = connection.withLock({
                readerMayProceedLocked() ? decisionLocked(source, choice, recorded: recorded) : nil
            })
        else { throw UploadError.internalFailure(.localStateUnavailable) }
        return proof
    }

    func replayDecision(_ rows: [DeletionDecisionRow], at date: Date) throws {
        guard let first = rows.first, isOperational() else { throw UploadError.internalFailure(.localStateUnavailable) }
        let count = updateStatesUnobserved(of: first.source, updatedAt: date) {
            let recorded = Set(rows.map(\.revision))
            guard let pending = decisionLocked(first.source, first.choice, recorded: recorded) else { return nil }
            return rows.compactMap { pending[.init(rawValue: $0.revision)] == nil ? nil : $0.update }
        }
        guard let count else { throw UploadError.internalFailure(.localStateUnavailable) }
        if count > 0 { notifyDecisions([first.source]) }
    }

    /// The file intent and SQLite cannot commit together. Repeat the check under BEGIN IMMEDIATE.
    func applyDecision(
        _ rows: [DeletionDecisionRow], expected: BackupProblemSnapshot.Proof?, at date: Date
    ) throws -> Bool {
        guard let first = rows.first, isOperational() else { throw UploadError.internalFailure(.localStateUnavailable) }
        var stale = false
        let updates = rows.map(\.update)
        let count = updateStatesUnobserved(of: first.source, updatedAt: date) {
            guard let actual = decisionLocked(first.source, first.choice) else { return nil }
            stale = Set(actual.keys) != Set(updates.map(\.revision)) || (expected != nil && expected != actual)
            return stale ? nil : updates
        }
        if stale { return false }
        guard count != nil else { throw UploadError.internalFailure(.localStateUnavailable) }
        return true
    }

    func notifyDecisions(_ sources: [UploadSourceIdentity]) {
        if !sources.isEmpty { notify(.init(sources: sources)) }
    }

    /// Confirmed anchors are checked in the same transaction before reading their history in bounded pages.
    private func problemEntriesLocked(
        _ keys: [ProblemKey], historyAfter: Int64? = nil
    ) -> [(key: ProblemKey, entry: UploadBackupSyncQueueEntry)]? {
        let ids = keys.map { String($0.row) }.joined(separator: ",")
        let sql: String
        if let historyAfter {
            // Start with the selected row IDs. Starting with state would revisit every failed photo for each page.
            sql = """
                SELECT \(Self.entryColumns), backup_sync_queue.rowid FROM (
                    SELECT source_kind AS k, source_id AS i, resource AS r, revision_us AS latest
                    FROM backup_sync_queue WHERE rowid IN (\(ids))
                ) CROSS JOIN backup_sync_queue ON source_kind=k AND source_id=i AND resource=r AND revision_us < latest
                WHERE backup_sync_queue.rowid > \(historyAfter) AND remote_commit_reconciliation IS NULL
                  AND state IN ('failedPermanent','sourceMissing','failed')
                ORDER BY backup_sync_queue.rowid LIMIT 200
                """
        } else {
            sql = """
                SELECT \(Self.entryColumns), rowid FROM backup_sync_queue
                WHERE rowid IN (\(ids)) AND \(Self.latestProblem)
                """
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard requireOperational(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK) else { return nil }
        let expected = Set(keys)
        var entries: [(ProblemKey, UploadBackupSyncQueueEntry)] = []
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            let revision = UploadBackupRevision(rawValue: sqlite3_column_int64(stmt, 3))
            guard !Task.isCancelled,
                let source = sourceFromColumns(stmt, kindColumn: 0, idColumn: 1, resourceColumn: 2),
                let entry = row(stmt, source: source, revision: revision, offset: 4)
            else { return nil }
            let key = ProblemKey(
                sqlite3_column_int64(stmt, 11), source: source, revision: revision.rawValue,
                state: entry.state, error: entry.lastError, receipt: entry.remoteCommitReconciliation != nil)
            if historyAfter != nil || expected.contains(key) { entries.append((key, entry)) }
            step = sqlite3_step(stmt)
        }
        guard requireOperational(step == SQLITE_DONE) else { return nil }
        return entries
    }

    func problemRows(_ keys: [BackupProblemSnapshot.Key]) -> [BackupProblemSnapshot.Row]? {
        if keys.isEmpty { return [] }
        let entries = connection.withLock { readerMayProceedLocked() ? problemEntriesLocked(keys) : nil }
        guard let entries else { return nil }
        var rows: [ProblemKey: BackupProblemSnapshot.Row] = [:]
        for (key, entry) in entries {
            let item = BackupFailedItem(entry: entry, forList: true)
            rows[key] = .init(
                id: item.offersKeepDeleted ? .decision(entry.source) : .item(item.id), item: item, key: key)
        }
        return keys.compactMap { rows[$0] }
    }

    func changeNotices(_ keys: [BackupProblemSnapshot.Key], hide: Bool) -> Int? {
        var changed: [UploadBackupSyncQueueEntry] = []
        let now = Date()
        let committed = connection.withLock {
            guard readerMayProceedLocked() else { return false }
            return withDurableCommitsRecordingSetup {
                connection.immediateTransaction {
                    let sql = """
                        UPDATE backup_sync_queue SET state=?, updated_at=?
                        WHERE rowid=? AND remote_commit_reconciliation IS NULL
                        """
                    var stmt: OpaquePointer?
                    defer { sqlite3_finalize(stmt) }
                    guard let current = scanProblems(db, keys: keys),
                        requireOperational(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
                    else { return false }
                    let eligible = current.keys.filter { $0.key.actions.contains(hide ? .hide : .show) }
                    let anchors = Array(Set(keys).intersection(eligible.values.joined()))
                    guard !anchors.isEmpty else { return true }
                    var cursor: Int64?
                    repeat {
                        guard let entries = problemEntriesLocked(anchors, historyAfter: cursor) else { return false }
                        let latest = cursor == nil
                        for (key, entry) in entries where entry.remoteCommitReconciliation == nil {
                            let state: UploadBackupSyncQueueState
                            if hide {
                                guard [.failedPermanent, .sourceMissing, .failed].contains(entry.state),
                                    BackupFailedItem(entry: entry, forList: latest).isDismissable
                                else { continue }
                                state = .dismissedFailure
                            } else {
                                guard entry.state == .dismissedFailure,
                                    let restored = BackupFailedItem.noticeState(
                                        BackupIssueRecord.decode(entry.lastError))
                                else { continue }
                                state = restored
                            }
                            sqlite3_reset(stmt)
                            guard (try? connection.bindText(stmt, 1, state.rawValue)) != nil else { return false }
                            sqlite3_bind_double(stmt, 2, (hide ? now : entry.updatedAt).timeIntervalSince1970)
                            sqlite3_bind_int64(stmt, 3, key.row)
                            guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE), sqlite3_changes(db) == 1
                            else { return false }
                            if latest { changed.append(entry) }
                        }
                        if !hide || (!latest && entries.count < 200) { break }
                        cursor = latest ? Int64.min : entries.last?.key.row
                    } while cursor != nil
                    return true
                }
            } ?? false
        }
        guard committed else { return nil }
        if hide {
            for entry in changed {
                recordSupportEvent(source: entry.source, state: .dismissedFailure, lastError: entry.lastError)
            }
        }
        if !changed.isEmpty { notify(.init(sources: changed.map(\.source), enqueued: false)) }
        return changed.count
    }

    public func updateDismissedSourceRecheck(
        _ entry: UploadBackupSyncQueueEntry, matchingState: UploadBackupSyncQueueState, matchingLastError: String?
    ) -> Bool? {
        let changed: Int? = connection.withLock {
            let changed =
                withDurableCommitsRecordingSetup { () -> Int? in
                    var stmt: OpaquePointer?
                    guard
                        requireOperational(
                            sqlite3_prepare_v2(
                                db,
                                """
                                UPDATE backup_sync_queue
                                SET original_filename=?, byte_count=?, state=?, attempts=?, last_error=?, updated_at=?
                                WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=?
                                  AND state=? AND last_error IS ? AND remote_commit_reconciliation IS NULL;
                                """, -1, &stmt, nil) == SQLITE_OK)
                    else { return nil }
                    defer { sqlite3_finalize(stmt) }
                    do {
                        try connection.bindText(stmt, 1, entry.originalFilename)
                        if let byteCount = entry.byteCount {
                            sqlite3_bind_int64(stmt, 2, byteCount)
                        } else {
                            sqlite3_bind_null(stmt, 2)
                        }
                        try connection.bindText(stmt, 3, entry.state.rawValue)
                        sqlite3_bind_int(stmt, 4, Int32(clamping: entry.attempts))
                        try connection.bindText(stmt, 5, entry.lastError)
                        sqlite3_bind_double(stmt, 6, entry.updatedAt.timeIntervalSince1970)
                        guard connection.bindUploadSource(entry.source, to: stmt, from: 7) else {
                            throw SQLiteStoreUnknownReadError()
                        }
                        sqlite3_bind_int64(stmt, 10, entry.revision.rawValue)
                        try connection.bindText(stmt, 11, matchingState.rawValue)
                        try connection.bindText(stmt, 12, matchingLastError)
                    } catch {
                        return nil
                    }
                    guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return nil }
                    return Int(sqlite3_changes(db))
                } ?? nil
            if changed == nil { markFailedOnceUnrecorded() }
            return changed
        }
        guard let changed else { return nil }
        if changed > 0 {
            // A dismissal enters the support trail as it did through `updateState`. The transitions of a dismissed
            // photo's check stay out of it, as before (#1583).
            if entry.state == .dismissedFailure {
                recordSupportEvent(source: entry.source, state: entry.state, lastError: entry.lastError)
            }
            notify(
                UploadBackupSyncQueueChange(
                    sources: [entry.source], enqueued: Self.runnableStates.contains(entry.state.rawValue)))
        }
        return changed > 0
    }

    public func restoreClaimed(
        _ entry: UploadBackupSyncQueueEntry, whileIn state: UploadBackupSyncQueueState
    ) -> Bool? {
        let changed: Int? = connection.withLock {
            let changed =
                withDurableCommitsRecordingSetup { () -> Int? in
                    var stmt: OpaquePointer?
                    guard
                        requireOperational(
                            sqlite3_prepare_v2(
                                db,
                                """
                                UPDATE backup_sync_queue
                                SET state=?, attempts=?, last_error=?, updated_at=?
                                WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=?
                                  AND state=? AND (remote_commit_reconciliation IS NULL) = ?;
                                """, -1, &stmt, nil) == SQLITE_OK)
                    else { return nil }
                    defer { sqlite3_finalize(stmt) }
                    do {
                        try connection.bindText(stmt, 1, entry.state.rawValue)
                        sqlite3_bind_int(stmt, 2, Int32(clamping: entry.attempts))
                        try connection.bindText(stmt, 3, entry.lastError)
                        sqlite3_bind_double(stmt, 4, entry.updatedAt.timeIntervalSince1970)
                        guard connection.bindUploadSource(entry.source, to: stmt, from: 5) else {
                            throw SQLiteStoreUnknownReadError()
                        }
                        sqlite3_bind_int64(stmt, 8, entry.revision.rawValue)
                        try connection.bindText(stmt, 9, state.rawValue)
                        // A row that gained or lost a receipt since the claim moved on: it is never written back.
                        sqlite3_bind_int(stmt, 10, entry.remoteCommitReconciliation == nil ? 1 : 0)
                    } catch {
                        return nil
                    }
                    guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return nil }
                    return Int(sqlite3_changes(db))
                } ?? nil
            if changed == nil { markFailedOnceUnrecorded() }
            return changed
        }
        guard let changed else { return nil }
        // The claim told observers that the row runs; they hear that it waits again. The trail records nothing.
        if changed > 0 { notify(UploadBackupSyncQueueChange(sources: [entry.source])) }
        return changed > 0
    }

    /// Makes one row due now only while it still has the state and reason the caller saw, so a row that the
    /// runner claimed or changed meanwhile is left alone. Returns whether the row was reopened.
    public func reopenForUserRetry(
        _ entry: UploadBackupSyncQueueEntry, attempts: Int, updatedAt: Date
    ) -> Bool {
        let changed: Int? = connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        UPDATE backup_sync_queue SET state = 'discovered', attempts = ?, updated_at = ?
                        WHERE source_kind = ? AND source_id = ? AND resource = ? AND revision_us = ?
                          AND state = ? AND last_error IS ?;
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(attempts))
            sqlite3_bind_double(stmt, 2, updatedAt.timeIntervalSince1970)
            do {
                guard connection.bindUploadSource(entry.source, to: stmt, from: 3) else {
                    throw SQLiteStoreUnknownReadError()
                }
                sqlite3_bind_int64(stmt, 6, entry.revision.rawValue)
                try connection.bindText(stmt, 7, entry.state.rawValue)
                try connection.bindText(stmt, 8, entry.lastError)
            } catch {
                return nil
            }
            guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return nil }
            return Int(sqlite3_changes(db))
        }
        guard let changed else { return false }
        if changed > 0 { notify(UploadBackupSyncQueueChange(sources: [entry.source])) }
        return changed > 0
    }

    public var restoredCompoundReopener: (@Sendable (UploadBackupSyncQueueEntry, Date) -> Bool?)? {
        { [self] observed, date in reopenRestoredCompound(observed, at: date) }
    }

    /// Reopens exactly the terminal row that the restore recheck saw. A receipt or a newer revision owns its work.
    public func reopenRestoredCompound(_ observed: UploadBackupSyncQueueEntry, at date: Date) -> Bool? {
        let changed: Int? = connection.withLock {
            guard observed.state.isTerminalSuccess, observed.remoteCommitReconciliation == nil else { return 0 }
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        UPDATE backup_sync_queue SET state='discovered', attempts=0, last_error=NULL, updated_at=?
                        WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=? AND state=?
                          AND updated_at=? AND last_error IS ? AND remote_commit_reconciliation IS NULL
                          AND NOT EXISTS (SELECT 1 FROM backup_sync_queue q
                            WHERE q.source_kind=backup_sync_queue.source_kind AND q.source_id=backup_sync_queue.source_id
                              AND q.revision_us>backup_sync_queue.revision_us);
                        """, -1, &stmt, nil) == SQLITE_OK)
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
            do {
                guard connection.bindUploadSource(observed.source, to: stmt, from: 2) else {
                    throw SQLiteStoreUnknownReadError()
                }
                sqlite3_bind_int64(stmt, 5, observed.revision.rawValue)
                try connection.bindText(stmt, 6, observed.state.rawValue)
                sqlite3_bind_double(stmt, 7, observed.updatedAt.timeIntervalSince1970)
                try connection.bindText(stmt, 8, observed.lastError)
            } catch {
                return nil
            }
            guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return nil }
            return Int(sqlite3_changes(db))
        }
        guard let changed else { return nil }
        if changed > 0 { notify(UploadBackupSyncQueueChange(sources: [observed.source], enqueued: true)) }
        return changed > 0
    }

    /// Reopens every photo-library row whose stored record says Photos counted the photo as missing after its
    /// checks (#1607). Those rows ended before the backup could leave out an edit recipe that Photos cannot serve,
    /// so the pass gives each of them a fresh round of checks. The sweep runs once per store: a photo that ends as
    /// a missing photo again keeps that end, except that the one-time pass of #1615 makes it due once more.
    /// A dismissed row, a row that holds an upload receipt, and a row whose source owns a newer revision stay as
    /// they are. Nil after a failed write.
    public func reopenPhotosThatPhotosCountedMissingOnce(at date: Date) -> Int? {
        sweepOnce(
            markerKey: "reported_missing_photo_reopen_pass",
            select: """
                SELECT rowid, last_error, remote_commit_reconciliation,
                    EXISTS (SELECT 1 FROM backup_sync_queue q
                        WHERE q.source_kind=backup_sync_queue.source_kind
                          AND q.source_id=backup_sync_queue.source_id
                          AND q.revision_us>backup_sync_queue.revision_us)
                    FROM backup_sync_queue
                    WHERE state='sourceMissing' AND source_kind='photoLibraryAsset';
                """,
            update: """
                UPDATE backup_sync_queue
                SET state='discovered', attempts=0, last_error=NULL, updated_at=?
                WHERE rowid=?;
                """
        ) { row, update in
            let holdsReceipt = columnText(row, 2) != nil
            let ownsNewerRevision = sqlite3_column_int(row, 3) == 1
            guard !holdsReceipt, !ownsNewerRevision, let record = BackupIssueRecord.decode(columnText(row, 1)),
                record.kind == .sourceMissing, record.detail == BackupItemOutcome.sourceReportedMissingDetail,
                record.automaticRetryAttempt >= BackupSyncRunner.reportedMissingRechecks
            else { return false }
            sqlite3_bind_double(update, 1, date.timeIntervalSince1970)
            sqlite3_bind_int64(update, 2, sqlite3_column_int64(row, 0))
            return true
        }
    }

    /// Makes every photo-library row that ended (`sourceMissing`) or waits (`discovered`) with the reason
    /// `reported_missing` due now, once per store (#1615). The backup now leaves out an edit recipe that Photos lists
    /// without its file earlier, so such a row must not sit out a planned check hours away. The pass keeps the checks
    /// that the row used and drops only the planned wait: a row at its third check gets its last check now, where the
    /// recipe rule of #1607 applies, and a row whose original is truly missing ends again after that one check. A
    /// row at its first or second check runs its next check now. The row keeps its item attempts. A dismissed row,
    /// a row that holds an upload receipt, and a row whose source owns a newer revision stay as they are. Nil after a
    /// failed write.
    public func reopenPhotosThatPhotosReportedMissingOnce(at date: Date) -> Int? {
        sweepOnce(
            markerKey: "reported_missing_recipe_pass",
            select: """
                SELECT rowid, state, last_error, remote_commit_reconciliation,
                    EXISTS (SELECT 1 FROM backup_sync_queue q
                        WHERE q.source_kind=backup_sync_queue.source_kind
                          AND q.source_id=backup_sync_queue.source_id
                          AND q.revision_us>backup_sync_queue.revision_us)
                    FROM backup_sync_queue
                    WHERE source_kind='photoLibraryAsset'
                      AND (state='sourceMissing' OR state='discovered');
                """,
            update: """
                UPDATE backup_sync_queue
                SET state='discovered', last_error=?, updated_at=?
                WHERE rowid=?;
                """
        ) { row, update in
            let holdsReceipt = columnText(row, 3) != nil
            let ownsNewerRevision = sqlite3_column_int(row, 4) == 1
            guard !holdsReceipt, !ownsNewerRevision, let record = BackupIssueRecord.decode(columnText(row, 2)),
                record.detail == BackupItemOutcome.sourceReportedMissingDetail
            else { return false }
            // A waiting row of this reason carries the unknown kind; a dismissed source recheck keeps the
            // sourceMissing kind and stays dismissed. An ended row must have used its checks, like the #1607 sweep.
            let isSweepRow =
                columnText(row, 1) == "sourceMissing"
                ? record.kind == .sourceMissing
                    && record.automaticRetryAttempt >= BackupSyncRunner.reportedMissingRechecks
                : record.kind == .unknown
            guard isSweepRow else { return false }
            // The waiting record of the runner, with the used checks and without a planned wait: the next check is
            // due now.
            let due = BackupIssueRecord(
                kind: .unknown, detail: record.detail, automaticRetryAttempt: record.automaticRetryAttempt,
                waitingSince: record.waitingSince)
            try connection.bindText(update, 1, due.persistedValue)
            sqlite3_bind_double(update, 2, date.timeIntervalSince1970)
            sqlite3_bind_int64(update, 3, sqlite3_column_int64(row, 0))
            return true
        }
    }

    /// Runs `update` once for each row of `select` that `reopen` binds, and writes `markerKey`, unless that marker
    /// exists already. `reopen` returns false to leave a row as it is, and throws when a text bind of the update
    /// fails; the number binds of the update are not checked.
    /// The updates and the marker commit in one transaction: a failed write rolls every update back, so an
    /// interrupted sweep stays owed and the marker never marks a partial pass as done. Returns the changed row
    /// count, or nil after a failed write.
    ///
    /// `reopen` decodes the stored record instead of comparing its text: the encoder's key order is not fixed, so
    /// two records with the same meaning can differ in text.
    private func sweepOnce(
        markerKey: String, select selectSQL: String, update updateSQL: String,
        reopen: (_ row: OpaquePointer?, _ update: OpaquePointer?) throws -> Bool
    ) -> Int? {
        let reopened: Int? = connection.withLock {
            let result =
                withDurableCommitsRecordingSetup { () -> Int? in
                    var stmt: OpaquePointer?
                    guard
                        requireOperational(
                            sqlite3_prepare_v2(
                                db, "SELECT value FROM backup_sync_queue_info WHERE key=?;", -1, &stmt, nil
                            ) == SQLITE_OK)
                    else { return nil }
                    defer { sqlite3_finalize(stmt) }
                    guard (try? connection.bindText(stmt, 1, markerKey)) != nil else { return nil }
                    if sqlite3_step(stmt) == SQLITE_ROW { return 0 }

                    var changed = 0
                    let committed = connection.immediateTransaction { () -> Bool in
                        var update: OpaquePointer?
                        guard requireOperational(sqlite3_prepare_v2(db, updateSQL, -1, &update, nil) == SQLITE_OK)
                        else { return false }
                        defer { sqlite3_finalize(update) }
                        var select: OpaquePointer?
                        guard requireOperational(sqlite3_prepare_v2(db, selectSQL, -1, &select, nil) == SQLITE_OK)
                        else { return false }
                        defer { sqlite3_finalize(select) }
                        var stepResult = sqlite3_step(select)
                        while stepResult == SQLITE_ROW {
                            sqlite3_reset(update)
                            sqlite3_clear_bindings(update)
                            guard let isSweepRow = try? reopen(select, update) else { return false }
                            // A failed step fails the whole sweep: a half-done reopen would strand the rest.
                            if isSweepRow {
                                guard requireOperational(sqlite3_step(update) == SQLITE_DONE) else { return false }
                                changed += Int(sqlite3_changes(db))
                            }
                            stepResult = sqlite3_step(select)
                        }
                        guard requireOperational(stepResult == SQLITE_DONE) else { return false }

                        var marker: OpaquePointer?
                        guard
                            requireOperational(
                                sqlite3_prepare_v2(
                                    db,
                                    "INSERT INTO backup_sync_queue_info(key, value) VALUES(?, 1) "
                                        + "ON CONFLICT(key) DO UPDATE SET value=excluded.value;",
                                    -1, &marker, nil
                                ) == SQLITE_OK)
                        else { return false }
                        defer { sqlite3_finalize(marker) }
                        guard (try? connection.bindText(marker, 1, markerKey)) != nil,
                            requireOperational(sqlite3_step(marker) == SQLITE_DONE)
                        else { return false }
                        return true
                    }
                    return committed ? changed : nil
                } ?? nil
            if result == nil { markFailedOnceUnrecorded() }
            return result
        }
        if let reopened, reopened > 0 { notify(.all) }
        return reopened
    }

    public func decisionEntries(
        in state: UploadBackupSyncQueueState, updatedBefore: Date, limit: Int,
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?
    ) throws -> [UploadBackupSyncQueueEntry] {
        let clampedLimit = max(1, limit)
        let exclusion = SourceExclusion(excludedSources, admittingFiles: files, leavesOutHeld: holdsUploads)
        return try connection.withLock {
            try beginReadLocked()
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        SELECT \(Self.entryColumns)
                        FROM backup_sync_queue
                        WHERE state = ? AND updated_at < ?\(exclusion.clause)
                        ORDER BY \(Self.claimOrderSQL)
                        LIMIT ?;
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { throw SQLiteStoreUnknownReadError() }
            defer { sqlite3_finalize(stmt) }
            try connection.bindText(stmt, 1, state.rawValue)
            sqlite3_bind_double(stmt, 2, updatedBefore.timeIntervalSince1970)
            let limitParameter = try bind(exclusion, to: stmt, from: 3)
            sqlite3_bind_int(stmt, limitParameter, Int32(clamping: clampedLimit))
            var entries: [UploadBackupSyncQueueEntry] = []
            var stepResult = sqlite3_step(stmt)
            while stepResult == SQLITE_ROW {
                guard let source = sourceFromColumns(stmt, kindColumn: 0, idColumn: 1, resourceColumn: 2) else {
                    connection.markFailed()
                    throw SQLiteStoreUnknownReadError()
                }
                let revision = UploadBackupRevision(rawValue: sqlite3_column_int64(stmt, 3))
                guard let entry = row(stmt, source: source, revision: revision, offset: 4) else {
                    throw SQLiteStoreUnknownReadError()
                }
                entries.append(entry)
                stepResult = sqlite3_step(stmt)
            }
            guard requireOperational(stepResult == SQLITE_DONE) else {
                throw SQLiteStoreUnknownReadError()
            }
            return entries
        }
    }

    @discardableResult
    private func requeueStaleActiveUnobserved(before cutoff: Date, updatedAt: Date) -> Int? {
        connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        UPDATE backup_sync_queue SET
                          state = CASE state
                            WHEN 'checking' THEN CASE
                              WHEN remote_commit_reconciliation IS NOT NULL THEN 'needsRemoteReconciliation'
                              ELSE 'discovered'
                            END
                            WHEN 'hashing' THEN 'discovered'
                            WHEN 'duplicateChecking' THEN 'discovered'
                            WHEN 'uploading' THEN 'queuedForUpload'
                            WHEN 'finalizing' THEN 'queuedForUpload'
                            ELSE state
                          END,
                          updated_at = ?
                        WHERE updated_at < ?
                          AND state IN ('checking', 'hashing', 'duplicateChecking', 'uploading', 'finalizing');
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, updatedAt.timeIntervalSince1970)
            sqlite3_bind_double(stmt, 2, cutoff.timeIntervalSince1970)
            guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return nil }
            return Int(sqlite3_changes(db))
        }
    }

    /// The automatic run of failed rows: resets every parked `.failed` row back to runnable with `attempts` already
    /// used (the runs of #1715 leave one). A row whose copy at Proton ended its week stays parked: each check reads the
    /// whole original, and only Back Up Now or a new revision checks it again (#1732). The reason stays, so the photo
    /// keeps its place in the problem list until the runner tries it again.
    @discardableResult
    private func requeueFailedUnobserved(updatedAt: Date, attempts: Int) -> Int {
        connection.withLock {
            // The failed rows whose wait for a copy at Proton ended after a week (#1712).
            guard
                let ended = rowIDsLocked(
                    "SELECT rowid, last_error FROM backup_sync_queue WHERE state = 'failed';",
                    whereRecord: { $0.remoteCopyUnavailable == true })
            else { return 0 }
            let exclusion =
                ended.isEmpty ? "" : "AND rowid NOT IN (\(ended.map(String.init).joined(separator: ",")))"
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        UPDATE backup_sync_queue
                        SET state = 'discovered', attempts = ?, updated_at = ?
                        WHERE state = 'failed' \(exclusion);
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return 0 }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(max(0, attempts)))
            sqlite3_bind_double(stmt, 2, updatedAt.timeIntervalSince1970)
            guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return 0 }
            return Int(sqlite3_changes(db))
        }
    }

    /// The rowids of the rows that `sql` reads as `rowid, last_error` and whose stored record matches; nil when the
    /// read could not run. Call it with the connection lock held.
    private func rowIDsLocked(_ sql: String, whereRecord matches: (BackupIssueRecord) -> Bool) -> [Int64]? {
        var stmt: OpaquePointer?
        guard requireOperational(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK) else { return nil }
        defer { sqlite3_finalize(stmt) }
        var rowIDs: [Int64] = []
        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            if let record = BackupIssueRecord.decode(columnText(stmt, 1)), matches(record) {
                rowIDs.append(sqlite3_column_int64(stmt, 0))
            }
            stepResult = sqlite3_step(stmt)
        }
        guard requireOperational(stepResult == SQLITE_DONE) else { return nil }
        return rowIDs
    }

    /// Atomic manual retry: failed work receives a fresh retry budget, also a failed row that an automatic run already
    /// made runnable with one attempt left (#1715): a runnable row whose record shows a failure that spent an attempt.
    /// Draft and network or Proton waits keep their attempt history but become due now. Successful and non-retryable
    /// rows never move.
    @discardableResult
    private func makeRetryableWorkEligibleUnobserved(updatedAt: Date) -> Int {
        connection.withLock {
            let changed =
                withDurableCommitsRecordingSetup { () -> Int? in
                    var count = 0
                    let committed = connection.immediateTransaction {
                        guard let markers = dismissedSourceRecheckRowIDsLocked(),
                            // Runnable rows whose record shows a failure that spent an attempt.
                            let spent = rowIDsLocked(
                                """
                                SELECT rowid, last_error FROM backup_sync_queue
                                WHERE state IN ('discovered', 'queuedForUpload') AND attempts > 0;
                                """,
                                whereRecord: \.spentAnAttempt)
                        else { return false }
                        let exclusion =
                            markers.isEmpty
                            ? "" : "AND rowid NOT IN (\(markers.map(String.init).joined(separator: ",")))"
                        let freshBudget =
                            spent.isEmpty
                            ? "" : "WHEN rowid IN (\(spent.map(String.init).joined(separator: ","))) THEN 0"
                        var stmt: OpaquePointer?
                        guard
                            requireOperational(
                                sqlite3_prepare_v2(
                                    db,
                                    """
                                    UPDATE backup_sync_queue SET
                                      state = CASE
                                        WHEN state IN ('failed', 'blockedByDraft') THEN 'discovered'
                                        ELSE state
                                      END,
                                      attempts = CASE WHEN state = 'failed' THEN 0 \(freshBudget) ELSE attempts END,
                                      updated_at = ?
                                    WHERE state IN (
                                      'failed', 'blockedByDraft', 'discovered', 'queuedForUpload',
                                      'needsRemoteReconciliation'
                                    ) \(exclusion);
                                    """, -1, &stmt, nil) == SQLITE_OK)
                        else { return false }
                        defer { sqlite3_finalize(stmt) }
                        sqlite3_bind_double(stmt, 1, updatedAt.timeIntervalSince1970)
                        guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return false }
                        count = Int(sqlite3_changes(db))
                        return true
                    }
                    return committed ? count : nil
                } ?? nil
            if changed == nil { markFailedOnceUnrecorded() }
            return changed ?? 0
        }
    }

    /// Decode the existing reason under the caller's write transaction. Raw discovered/checking states also
    /// contain real pending uploads, so SQL cannot identify acknowledged-source checks from state alone.
    private func dismissedSourceRecheckRowIDsLocked(
        matching scope: String = "1", bindScope: (OpaquePointer?) throws -> Void = { _ in }
    ) -> [Int64]? {
        var stmt: OpaquePointer?
        guard
            requireOperational(
                sqlite3_prepare_v2(
                    db,
                    """
                    SELECT rowid, state, last_error FROM backup_sync_queue
                    WHERE source_kind='photoLibraryAsset' AND state IN ('discovered','checking')
                      AND last_error IS NOT NULL AND (\(scope));
                    """, -1, &stmt, nil) == SQLITE_OK)
        else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard (try? bindScope(stmt)) != nil else { return nil }
        var result: [Int64] = []
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return result }
            guard requireOperational(step == SQLITE_ROW) else { return nil }
            guard let state = columnText(stmt, 1).flatMap(UploadBackupSyncQueueState.init(rawValue:)) else {
                // The step delivered a row that the reader cannot decode. The step succeeded, so its result code
                // says nothing about the cause; an undecodable row is a lasting failure (#1004).
                connection.markFailed()
                return nil
            }
            if UploadBackupSyncQueueEntry.isDismissedSourceRecheck(
                sourceKind: .photoLibraryAsset, state: state, lastError: columnText(stmt, 2))
            {
                result.append(sqlite3_column_int64(stmt, 0))
            }
        }
    }

    @discardableResult
    private func updateStateUnobserved(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        state: UploadBackupSyncQueueState,
        attempts: Int?,
        lastError: String?,
        updatedAt: Date
    ) -> Bool {
        connection.withLock {
            var stmt: OpaquePointer?
            guard requireOperational(sqlite3_prepare_v2(db, Self.updateStateSQL, -1, &stmt, nil) == SQLITE_OK)
            else { return false }
            defer { sqlite3_finalize(stmt) }
            guard
                (try? bindStateUpdate(
                    stmt, source: source, revision: revision, state: state, attempts: attempts, lastError: lastError,
                    updatedAt: updatedAt)) != nil,
                requireOperational(sqlite3_step(stmt) == SQLITE_DONE)
            else { return false }
            return sqlite3_changes(db) > 0
        }
    }

    /// Select and write in one transaction. Zero is a proven no-op. Nil means the entire write failed.
    private func updateStatesUnobserved(
        of source: UploadSourceIdentity, updatedAt: Date, select: () -> [StateUpdate]?
    ) -> Int? {
        var updates: [StateUpdate] = []
        let committed = connection.withLock {
            var stmt: OpaquePointer?
            guard requireOperational(sqlite3_prepare_v2(db, Self.updateStateSQL, -1, &stmt, nil) == SQLITE_OK)
            else { return false }
            defer { sqlite3_finalize(stmt) }
            return connection.immediateTransaction {
                guard let selected = select() else { return false }
                updates = selected
                for update in updates {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    guard
                        (try? bindStateUpdate(
                            stmt, source: source, revision: update.revision, state: update.state, attempts: nil,
                            lastError: update.lastError, updatedAt: updatedAt)) != nil,
                        requireOperational(sqlite3_step(stmt) == SQLITE_DONE), sqlite3_changes(db) == 1
                    else {
                        sqlite3_reset(stmt)
                        return false
                    }
                }
                sqlite3_reset(stmt)
                return true
            }
        }
        guard committed else { return nil }
        for update in updates { recordSupportEvent(source: source, state: update.state, lastError: update.lastError) }
        return updates.count
    }

    private static let updateStateSQL = """
        UPDATE backup_sync_queue SET
          state=?,
          attempts=COALESCE(?, attempts),
          last_error=?,
          remote_commit_reconciliation=CASE
            WHEN ?='needsRemoteReconciliation' THEN remote_commit_reconciliation
            ELSE NULL
          END,
          updated_at=?
        WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=?;
        """

    private func bindStateUpdate(
        _ stmt: OpaquePointer?, source: UploadSourceIdentity, revision: UploadBackupRevision,
        state: UploadBackupSyncQueueState, attempts: Int?, lastError: String?, updatedAt: Date
    ) throws {
        try connection.bindText(stmt, 1, state.rawValue)
        if let attempts {
            sqlite3_bind_int(stmt, 2, Int32(max(0, attempts)))
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        try connection.bindText(stmt, 3, lastError)
        try connection.bindText(stmt, 4, state.rawValue)
        sqlite3_bind_double(stmt, 5, updatedAt.timeIntervalSince1970)
        guard connection.bindUploadSource(source, to: stmt, from: 6) else {
            throw SQLiteStoreUnknownReadError()
        }
        sqlite3_bind_int64(stmt, 9, revision.rawValue)
    }

    @discardableResult
    private func markNeedsRemoteReconciliationUnobserved(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        reconciliation: UploadRemoteCommitReconciliation,
        lastError: String?,
        updatedAt: Date
    ) -> Bool {
        guard let payload = try? JSONEncoder().encode(reconciliation) else { return false }
        return connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        UPDATE backup_sync_queue SET
                          state='needsRemoteReconciliation',
                          last_error=?,
                          remote_commit_reconciliation=?,
                          updated_at=?
                        WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=?;
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return false }
            defer { sqlite3_finalize(stmt) }
            do {
                try connection.bindText(stmt, 1, lastError)
                // A receipt that does not bind must fail the write: the row would lose its upload receipt (#1194).
                try connection.bindBlob(stmt, 2, payload)
                sqlite3_bind_double(stmt, 3, updatedAt.timeIntervalSince1970)
                guard connection.bindUploadSource(source, to: stmt, from: 4) else {
                    throw SQLiteStoreUnknownReadError()
                }
                sqlite3_bind_int64(stmt, 7, revision.rawValue)
            } catch {
                return false
            }
            guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return false }
            return sqlite3_changes(db) > 0
        }
    }

    @discardableResult
    private func removeUnobserved(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        connection.withLock { removeLocked(source: source, revision: revision) }
    }

    private func removeLocked(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        var stmt: OpaquePointer?
        guard
            requireOperational(
                sqlite3_prepare_v2(
                    db,
                    """
                    DELETE FROM backup_sync_queue
                    WHERE source_kind=? AND source_id=? AND resource=? AND revision_us=?;
                    """,
                    -1, &stmt, nil
                ) == SQLITE_OK)
        else { return false }
        defer { sqlite3_finalize(stmt) }
        guard connection.bindUploadSource(source, to: stmt, from: 1) else { return false }
        sqlite3_bind_int64(stmt, 4, revision.rawValue)
        guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return false }
        return sqlite3_changes(db) > 0
    }

    private func removeSettledRevisionsUnobserved(
        of source: UploadSourceIdentity, except revision: UploadBackupRevision
    ) -> Bool {
        connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        DELETE FROM backup_sync_queue
                        WHERE source_kind=? AND source_id=? AND resource=? AND revision_us<>?
                          AND state IN ('alreadyBackedUp','completed');
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return false }
            defer { sqlite3_finalize(stmt) }
            guard connection.bindUploadSource(source, to: stmt, from: 1) else { return false }
            sqlite3_bind_int64(stmt, 4, revision.rawValue)
            return requireOperational(sqlite3_step(stmt) == SQLITE_DONE)
        }
    }

    private struct ObsoleteRevisionScope {
        let source: UploadSourceIdentity
        let through: UploadBackupRevision
        let kept: UploadBackupRevision
    }

    /// Returns changed sources only after the whole cleanup batch commits, or nil on failure.
    private func removeUnsavedEarlierRevisionsUnobserved(
        _ scopes: [ObsoleteRevisionScope]
    ) -> Set<UploadSourceIdentity>? {
        guard !scopes.isEmpty else { return [] }
        return connection.withLock {
            let changed =
                withDurableCommitsRecordingSetup { () -> Set<UploadSourceIdentity>? in
                    var changed: Set<UploadSourceIdentity> = []
                    let committed = connection.immediateTransaction {
                        for cleanup in scopes {
                            let scope = """
                                source_kind=? AND source_id=? AND resource=? AND revision_us<=? AND revision_us<>?
                                AND remote_commit_reconciliation IS NULL
                                """
                            let bindScope: (OpaquePointer?) throws -> Void = { stmt in
                                guard self.connection.bindUploadSource(cleanup.source, to: stmt, from: 1) else {
                                    throw SQLiteStoreUnknownReadError()
                                }
                                sqlite3_bind_int64(stmt, 4, cleanup.through.rawValue)
                                sqlite3_bind_int64(stmt, 5, cleanup.kept.rawValue)
                            }
                            guard
                                let markers = dismissedSourceRecheckRowIDsLocked(matching: scope, bindScope: bindScope)
                            else {
                                return false
                            }
                            let markerMatch =
                                markers.isEmpty ? "0" : "rowid IN (\(markers.map(String.init).joined(separator: ",")))"
                            var stmt: OpaquePointer?
                            guard
                                requireOperational(
                                    sqlite3_prepare_v2(
                                        db,
                                        """
                                        DELETE FROM backup_sync_queue WHERE \(scope)
                                          AND (state IN ('skippedRemoteDeletion','sourceMissing','failedPermanent','dismissedFailure')
                                               OR \(markerMatch));
                                        """, -1, &stmt, nil) == SQLITE_OK)
                            else { return false }
                            defer { sqlite3_finalize(stmt) }
                            guard (try? bindScope(stmt)) != nil,
                                requireOperational(sqlite3_step(stmt) == SQLITE_DONE)
                            else { return false }
                            if sqlite3_changes(db) > 0 { changed.insert(cleanup.source) }
                        }
                        return true
                    }
                    return committed ? changed : nil
                } ?? nil
            if changed == nil { markFailedOnceUnrecorded() }
            return changed
        }
    }

    @discardableResult
    private func removeSourcesUnobserved(kind: UploadSourceIdentity.Kind, identifiers: [String]) -> Int {
        let identifiers = Array(Set(identifiers))
        guard !identifiers.isEmpty else { return 0 }
        return connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        "DELETE FROM backup_sync_queue WHERE source_kind=? AND source_id=?;",
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else {
                sqlite3_finalize(stmt)
                return 0
            }
            defer { sqlite3_finalize(stmt) }

            var removed = 0
            let committed = connection.immediateTransaction {
                for identifier in identifiers {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    guard (try? connection.bindText(stmt, 1, kind.rawValue)) != nil,
                        (try? connection.bindText(stmt, 2, identifier)) != nil,
                        requireOperational(sqlite3_step(stmt) == SQLITE_DONE)
                    else { return false }
                    removed += Int(sqlite3_changes(db))
                }
                return true
            }
            return committed ? removed : 0
        }
    }

    /// Removes folder-backup rows that no longer belong to any registered folder root.
    /// Photo-library rows use a different source kind and are never affected.
    @discardableResult
    private func removeFileSourcesUnobserved(outsideRootPaths rootPaths: [String]) -> Int {
        let roots = Array(
            Set(
                rootPaths.map {
                    URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.path
                }))
        if roots.contains("/") { return 0 }

        return connection.withLock {
            var sql = "DELETE FROM backup_sync_queue WHERE source_kind=?"
            if !roots.isEmpty {
                let retainedRootClauses = Array(
                    repeating: "(source_id=? OR substr(source_id, 1, length(?)+1)=? || '/')",
                    count: roots.count
                )
                sql += " AND NOT (\(retainedRootClauses.joined(separator: " OR ")))"
            }
            sql += ";"

            var stmt: OpaquePointer?
            guard requireOperational(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK) else {
                return 0
            }
            defer { sqlite3_finalize(stmt) }

            do {
                try connection.bindText(stmt, 1, UploadSourceIdentity.Kind.fileURL.rawValue)
                var binding: Int32 = 2
                for root in roots {
                    try connection.bindText(stmt, binding, root)
                    try connection.bindText(stmt, binding + 1, root)
                    try connection.bindText(stmt, binding + 2, root)
                    binding += 3
                }
            } catch {
                return 0
            }
            guard requireOperational(sqlite3_step(stmt) == SQLITE_DONE) else { return 0 }
            return Int(sqlite3_changes(db))
        }
    }

    /// The rows per state, and per check reason for the check states, for the background log. It reads the whole
    /// queue, so it must not run on the main actor. Nil when the store cannot be read.
    public func queueCounts() -> UploadBackupQueueDiagnostics? {
        connection.withLock {
            // One snapshot: a commit of another connection between the two reads cannot count a row twice or not at all.
            connection.readTransaction {
                var counts = UploadBackupQueueDiagnostics()
                // An unknown state ends the read with no counts and records no failure.
                let completed = aggregateRowsLocked { row in
                    guard let raw = row.state, let state = UploadBackupSyncQueueState(rawValue: raw) else {
                        return false
                    }
                    counts.rows[state, default: 0] += row.count
                    if state == .discovered || state == .checking {
                        let reason = UploadBackupQueueDiagnostics.checkReason(lastError: row.checkReason)
                        counts.checkReasons[state, default: [:]][reason, default: 0] += row.count
                    }
                    return true
                }
                return completed == true ? counts : nil
            }
        }
    }

    /// Photos per `BackupPhotoGroup`, each photo (source kind and identifier, over all its resources) counted once by
    /// the rows of its newest revision. Nil when the read could not run completely: a caller never shows a partial
    /// count. The rows come in primary-key order, so the read needs no sort.
    public func photoGroupCounts() -> BackupPhotoGroupCounts? {
        typealias PhotoRow = (
            kind: UploadSourceIdentity.Kind, id: String, revision: Int64, state: UploadBackupSyncQueueState,
            error: String?
        )
        // The rows are copied under the lock and judged after it: their stored errors are decoded one by one.
        let rows: [PhotoRow]? = connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        SELECT source_kind, source_id, revision_us, state,
                               CASE WHEN state IN ('alreadyBackedUp','completed') THEN NULL ELSE last_error END
                        FROM backup_sync_queue ORDER BY source_kind, source_id, resource, revision_us;
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            var rows: [PhotoRow] = []
            var stepResult = sqlite3_step(stmt)
            while stepResult == SQLITE_ROW {
                guard let kind = columnText(stmt, 0).flatMap(UploadSourceIdentity.Kind.init(rawValue:)),
                    let id = columnText(stmt, 1),
                    let state = columnText(stmt, 3).flatMap(UploadBackupSyncQueueState.init(rawValue:))
                else {
                    connection.markFailed()
                    return nil
                }
                rows.append((kind, id, sqlite3_column_int64(stmt, 2), state, columnText(stmt, 4)))
                stepResult = sqlite3_step(stmt)
            }
            guard requireOperational(stepResult == SQLITE_DONE) else { return nil }
            return rows
        }
        guard let rows else { return nil }
        var counts = BackupPhotoGroupCounts()
        var photo: (kind: UploadSourceIdentity.Kind, id: String, revision: Int64, group: BackupPhotoGroup, kept: Bool)?
        func countPhoto() {
            guard let photo else { return }
            counts[photo.group] += 1
            if photo.group == .deletedInProton && photo.kept { counts.keptDeleted += 1 }
        }
        for row in rows {
            let group = BackupPhotoGroup.of(
                state: row.state, record: BackupIssueRecord.decode(row.error), sourceKind: row.kind)
            let kept = group == .backedUp || row.state == .skippedRemoteDeletion
            if let current = photo, current.kind == row.kind, current.id == row.id {
                if row.revision > current.revision {
                    photo = (row.kind, row.id, row.revision, group, kept)
                } else if row.revision == current.revision {
                    photo = (
                        row.kind, row.id, row.revision, BackupPhotoGroup.merged(current.group, group),
                        current.kept && kept
                    )
                }
            } else {
                countPhoto()
                photo = (row.kind, row.id, row.revision, group, kept)
            }
        }
        countPhoto()
        return counts
    }

    /// A group of waiting rows that share one stored error, copied out of the lock to be judged after it.
    private typealias WaitingGroup = (state: UploadBackupSyncQueueState, count: Int, lastError: String)
    /// What `summary(now:)` reads under the lock: the counts, the parked rows and the groups of waiting rows.
    private typealias ParkedRow = (
        state: UploadBackupSyncQueueState, lastError: String?, sourceKind: UploadSourceIdentity.Kind
    )
    private typealias SummaryRead = (UploadBackupSyncQueueSummary, [ParkedRow], [WaitingGroup])

    public func summary() -> UploadBackupSyncQueueSummary? { summary(now: Date()) }

    /// `now` decides which waits already lasted a week.
    public func summary(now: Date) -> UploadBackupSyncQueueSummary? {
        // The parked rows and the groups of waiting rows are copied under the lock and judged after it: their stored
        // errors are decoded one by one, and the lock also serves the health probe that the views read.
        let read: SummaryRead? = connection.withLock {
            // One snapshot for the counts and the parked rows: a commit of another connection between the reads cannot
            // count a row twice or not at all.
            connection.readTransaction { () -> SummaryRead? in
                var summary = UploadBackupSyncQueueSummary()
                var waiting: [WaitingGroup] = []
                // An unknown state is a lasting failure at once; the read stops at that row.
                let completed = aggregateRowsLocked { row in
                    guard let raw = row.state, let state = UploadBackupSyncQueueState(rawValue: raw) else {
                        connection.markFailed()
                        return false
                    }
                    if let kind = row.sourceKind.flatMap(UploadSourceIdentity.Kind.init(rawValue:)),
                        UploadBackupSyncQueueEntry.isDismissedSourceRecheck(
                            sourceKind: kind, state: state, lastError: row.checkReason)
                    {
                        // A dismissed recheck counts as a dismissed failure and never as a long wait.
                        summary.include(.dismissedFailure, count: row.count)
                        summary.pendingSourceRechecks += row.count
                    } else {
                        summary.include(state, count: row.count)
                        // The stored error of a waiting or checking row is part of the group, so each group is one wait.
                        if let lastError = row.checkReason { waiting.append((state, row.count, lastError)) }
                    }
                    return true
                }
                guard completed == true else { return nil }
                guard summary.failed + summary.sourceMissing > 0 else { return (summary, [], waiting) }
                guard let parked = parkedRowsLocked() else { return nil }
                return (summary, parked, waiting)
            }
        }
        guard var (summary, parked, waiting) = read else { return nil }
        summary.longWaiting = waiting.reduce(0) { count, group in
            let record = BackupIssueRecord.decode(group.lastError)
            let isLong = BackupItemOutcome.isLongWait(state: group.state, record: record, now: now)
            return isLong ? count + group.count : count
        }
        var attentionKinds: [BackupIssueKind: Int] = [:]
        for (state, lastError, sourceKind) in parked {
            let record = BackupIssueRecord.decode(lastError)
            switch BackupPhotoGroup.of(state: state, record: record, sourceKind: sourceKind) {
            case .needsPerson:
                summary.attention += 1
                if let kind = record?.kind { attentionKinds[kind, default: 0] += 1 }
            case .waiting:
                summary.relaunchRetries += 1
            case .notAvailable, .backedUp:
                break
            case .deletedInProton, .incompleteInProton:
                summary.listedParked += 1
            case .other:
                summary.listedParked += 1
                summary.finalParked += 1
            }
        }
        summary.attentionIssue = UploadBackupSyncQueueSummary.attentionIssue(of: attentionKinds)
        return summary
    }

    /// The state, stored error and source kind of every parked row (failed, final, missing) that is the newest
    /// revision of its photo; nil when the read could not run. A newer revision decides for the photo, as in
    /// `photoGroupCounts()`: an older failed row of a photo whose edit is backed up keeps nothing waiting. The errors are
    /// free text, so they are read row by row: grouping the whole-queue count by that text costs more than the count
    /// itself. Call it with the connection lock held.
    private func parkedRowsLocked() -> [ParkedRow]? {
        var stmt: OpaquePointer?
        guard
            requireOperational(
                sqlite3_prepare_v2(
                    db,
                    """
                    SELECT parked.state, parked.last_error, parked.source_kind FROM backup_sync_queue AS parked
                    WHERE parked.state IN ('failed','failedPermanent','sourceMissing')
                      AND NOT EXISTS (
                        SELECT 1 FROM backup_sync_queue AS newer
                        WHERE newer.source_kind = parked.source_kind AND newer.source_id = parked.source_id
                          AND newer.revision_us > parked.revision_us);
                    """,
                    -1, &stmt, nil
                ) == SQLITE_OK)
        else { return nil }
        defer { sqlite3_finalize(stmt) }
        var rows: [ParkedRow] = []
        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            guard let state = columnText(stmt, 0).flatMap(UploadBackupSyncQueueState.init(rawValue:)),
                let sourceKind = columnText(stmt, 2).flatMap(UploadSourceIdentity.Kind.init(rawValue:))
            else {
                connection.markFailed()
                return nil
            }
            rows.append((state, columnText(stmt, 1), sourceKind))
            stepResult = sqlite3_step(stmt)
        }
        guard requireOperational(stepResult == SQLITE_DONE) else { return nil }
        return rows
    }

    /// One row of the whole-queue count: state, source kind, the stored error of a waiting or checking row, count.
    private struct AggregateRow {
        let state: String?
        let sourceKind: String?
        let checkReason: String?
        let count: Int
    }

    /// The states whose rows carry a stored reason and a source kind that the counts keep apart: a waiting or checking row.
    private static let checkStateList =
        "'\(UploadBackupSyncQueueState.discovered.rawValue)', "
        + "'\(UploadBackupSyncQueueState.checking.rawValue)'"

    /// Counts every row of the queue and hands each row to `visit`, which `summary()` and `queueCounts()` both use.
    /// The rows of a waiting or checking state are grouped by source kind and stored reason. The counts of every other
    /// state need neither, so they come from the state index alone and the stored errors of the rest of the queue stay
    /// unread. A visit that returns false ends the read at that row (false); nil when the read could not run; true
    /// after the last row. Call it with the connection lock held, inside `connection.readTransaction`, so that both
    /// statements read one snapshot.
    private func aggregateRowsLocked(_ visit: (AggregateRow) -> Bool) -> Bool? {
        guard let countsCompleted = aggregateRowsLocked(sql: Self.aggregateCountsSQL, visit) else { return nil }
        guard countsCompleted else { return false }
        #if DEBUG
            betweenAggregateReads?()
        #endif
        return aggregateRowsLocked(sql: Self.aggregateChecksSQL, visit)
    }

    /// The states that carry no reason: counted from the state index alone.
    static let aggregateCountsSQL = """
        SELECT state, NULL, NULL, COUNT(*) FROM backup_sync_queue
        WHERE state NOT IN (\(checkStateList)) GROUP BY state;
        """

    /// The waiting and checking states, grouped by source kind and stored reason.
    static let aggregateChecksSQL = """
        SELECT state, source_kind, last_error, COUNT(*) FROM backup_sync_queue
        WHERE state IN (\(checkStateList)) GROUP BY state, source_kind, last_error;
        """

    /// The SQLite plan of a whole-queue count read. For tests.
    func aggregateReadPlan(of sql: String) -> String {
        connection.withLock { SQLiteBinding.queryPlan(of: sql, in: db) }
    }

    private func aggregateRowsLocked(sql: String, _ visit: (AggregateRow) -> Bool) -> Bool? {
        #if DEBUG
            onAggregateStatement?(sql)
        #endif
        var stmt: OpaquePointer?
        guard requireOperational(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK) else { return nil }
        defer { sqlite3_finalize(stmt) }
        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            let row = AggregateRow(
                state: columnText(stmt, 0), sourceKind: columnText(stmt, 1), checkReason: columnText(stmt, 2),
                count: Int(sqlite3_column_int(stmt, 3)))
            guard visit(row) else { return false }
            stepResult = sqlite3_step(stmt)
        }
        guard requireOperational(stepResult == SQLITE_DONE) else { return nil }
        return true
    }

    public func changeToken() -> UploadBackupSyncQueueChangeToken? {
        connection.withLock {
            guard let db, !connection.operationFailed else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA data_version;", -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return UploadBackupSyncQueueChangeToken(
                changesOfThisConnection: sqlite3_total_changes64(db),
                commitsOfOtherConnections: sqlite3_column_int64(stmt, 0))
        }
    }

    /// The folder files below any of `roots` that are not backed up yet (#1643): every state but a backup, a respected
    /// remote deletion and a dismissed failure. Each root is a folder path; the count uses it with a trailing slash. Nil
    /// after a failed read.
    public func notBackedUpFileCount(underRoots roots: [String]) -> Int? {
        let prefixes = roots.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        guard !prefixes.isEmpty else { return 0 }
        let anyPrefix = Array(repeating: "substr(source_id, 1, length(?))=?", count: prefixes.count)
            .joined(separator: " OR ")
        return connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        SELECT COUNT(*) FROM backup_sync_queue
                        WHERE source_kind=? AND state NOT IN ('alreadyBackedUp','completed','skippedRemoteDeletion',
                          'dismissedFailure') AND (\(anyPrefix));
                        """,
                        -1, &stmt, nil) == SQLITE_OK)
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            do {
                try connection.bindText(stmt, 1, UploadSourceIdentity.Kind.fileURL.rawValue)
                var parameter: Int32 = 2
                for prefix in prefixes {
                    try connection.bindText(stmt, parameter, prefix)
                    try connection.bindText(stmt, parameter + 1, prefix)
                    parameter += 2
                }
            } catch {
                return nil
            }
            guard requireOperational(sqlite3_step(stmt) == SQLITE_ROW) else { return nil }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }

    public func count() -> Int? {
        connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM backup_sync_queue;", -1, &stmt, nil) == SQLITE_OK
                )
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            guard requireOperational(sqlite3_step(stmt) == SQLITE_ROW) else { return nil }
            return Int(sqlite3_column_int(stmt, 0))
        }
    }

    /// State of the one-time catalog replay used only when this queue DB was reset independently of
    /// the durable photo catalog. Stored in the queue DB itself: a reset naturally clears the marker
    /// and requests another rebuild, while ordinary row removal does not.
    /// A nil state is an unknown read. Callers must not treat it as `.notStarted`: `.notStarted` with a non-empty
    /// queue marks an interrupted replay completed, and the remaining catalog entries are then never replayed (#1004).
    public func catalogReplayState() -> UploadBackupCatalogReplayState? {
        connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db, "SELECT value FROM backup_sync_queue_info WHERE key=?;", -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            // A failed bind would read as "never started" and complete an interrupted replay. The fixed key is shorter
            // than any length limit, so only out-of-memory can fail it.
            guard (try? connection.bindText(stmt, 1, Self.catalogReplayStateKey)) != nil else { return nil }
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return .notStarted }
            guard requireOperational(result == SQLITE_ROW) else { return nil }
            return UploadBackupCatalogReplayState(rawValue: Int(sqlite3_column_int(stmt, 0))) ?? .notStarted
        }
    }

    @discardableResult
    public func setCatalogReplayState(_ state: UploadBackupCatalogReplayState) -> Bool {
        connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        "INSERT INTO backup_sync_queue_info(key, value) VALUES(?, ?) "
                            + "ON CONFLICT(key) DO UPDATE SET value=excluded.value;",
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { return false }
            defer { sqlite3_finalize(stmt) }
            guard (try? connection.bindText(stmt, 1, Self.catalogReplayStateKey)) != nil else { return false }
            sqlite3_bind_int(stmt, 2, Int32(state.rawValue))
            return requireOperational(sqlite3_step(stmt) == SQLITE_DONE)
        }
    }

    public func missingSourceDiscardGeneration() -> Int64? {
        connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        "SELECT value FROM backup_sync_queue_info WHERE key='missing_source_discard_generation';",
                        -1, &stmt, nil) == SQLITE_OK)
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { return 0 }
            guard requireOperational(step == SQLITE_ROW) else { return nil }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    public func sourcesWithEntries(
        _ sources: [UploadSourceIdentity], outside excludedStates: [UploadBackupSyncQueueState]
    ) -> Set<UploadSourceIdentity>? {
        let stateFilter =
            excludedStates.isEmpty
            ? "" : " AND state NOT IN (\(excludedStates.map { "'\($0.rawValue)'" }.joined(separator: ", ")))"
        return connection.withLock {
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        "SELECT 1 FROM backup_sync_queue WHERE source_kind=? AND source_id=?\(stateFilter) LIMIT 1;",
                        -1, &stmt, nil) == SQLITE_OK)
            else { return nil }
            defer { sqlite3_finalize(stmt) }
            var result: Set<UploadSourceIdentity> = []
            for source in sources {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                // A key that does not bind is no proof that the source has no rows (#1194).
                guard (try? connection.bindText(stmt, 1, source.kind.rawValue)) != nil,
                    (try? connection.bindText(stmt, 2, source.identifier)) != nil
                else { return nil }
                let step = sqlite3_step(stmt)
                guard requireOperational(step == SQLITE_ROW || step == SQLITE_DONE) else { return nil }
                if step == SQLITE_ROW { result.insert(source) }
            }
            return result
        }
    }

    public func insertMissingSources(_ entries: [UploadBackupSyncQueueEntry]) -> Bool {
        guard !entries.isEmpty else { return true }
        var enqueued = false
        let result = connection.withLock { () -> Bool in
            let committed =
                withDurableCommitsRecordingSetup { () -> Bool in
                    var stmt: OpaquePointer?
                    guard
                        requireOperational(
                            sqlite3_prepare_v2(
                                db,
                                """
                                INSERT INTO backup_sync_queue(
                                    source_kind, source_id, resource, revision_us, original_filename,
                                    byte_count, state, attempts, last_error, updated_at, remote_commit_reconciliation
                                ) SELECT ?,?,?,?,?,?,?,?,?,?,? WHERE NOT EXISTS (
                                    SELECT 1 FROM backup_sync_queue WHERE source_kind=? AND source_id=?
                                );
                                """, -1, &stmt, nil) == SQLITE_OK)
                    else {
                        sqlite3_finalize(stmt)
                        return false
                    }
                    defer { sqlite3_finalize(stmt) }
                    return connection.immediateTransaction {
                        for entry in entries {
                            sqlite3_reset(stmt)
                            sqlite3_clear_bindings(stmt)
                            guard (try? bind(entry, to: stmt)) != nil,
                                (try? connection.bindText(stmt, 12, entry.source.kind.rawValue)) != nil,
                                (try? connection.bindText(stmt, 13, entry.source.identifier)) != nil,
                                requireOperational(sqlite3_step(stmt) == SQLITE_DONE)
                            else { return false }
                            if sqlite3_changes(db) > 0, Self.runnableStates.contains(entry.state.rawValue) {
                                enqueued = true
                            }
                        }
                        return true
                    }
                }
            if committed == nil { markFailedOnceUnrecorded() }
            let result = committed ?? false
            return result
        }
        if result { notify(UploadBackupSyncQueueChange(sources: entries.map(\.source), enqueued: enqueued)) }
        return result
    }

    public func removeMissingSource(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        guard source.kind == .photoLibraryAsset else { return remove(source: source, revision: revision) }
        let result = connection.withLock { () -> Bool in
            let committed =
                withDurableCommitsRecordingSetup { () -> Bool in
                    connection.immediateTransaction {
                        removeLocked(source: source, revision: revision)
                            && requireOperational(
                                sqlite3_exec(
                                    db,
                                    """
                                    INSERT INTO backup_sync_queue_info(key, value) VALUES('missing_source_discard_generation', 1)
                                    ON CONFLICT(key) DO UPDATE SET value=value+1;
                                    """, nil, nil, nil) == SQLITE_OK)
                    }
                }
            // A body result of false can mean an absent discard, which is not a failure; only a wrapper that could not
            // run records a failure (#1004).
            if committed == nil { markFailedOnceUnrecorded() }
            return committed ?? false
        }
        if result { notify(UploadBackupSyncQueueChange(sources: [source])) }
        return result
    }

    /// An undecodable stored value answers nil: that is a fact about the value, not a failed read.
    public func decisionRuntimeIssue(for key: BackupRuntimeIssueKey) throws -> BackupIssueRecord? {
        try connection.withLock {
            try beginReadLocked()
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db, "SELECT value FROM backup_sync_runtime_issue WHERE key=?;", -1, &stmt, nil
                    ) == SQLITE_OK)
            else { throw SQLiteStoreUnknownReadError() }
            defer { sqlite3_finalize(stmt) }
            try connection.bindText(stmt, 1, key.rawValue)
            let result = sqlite3_step(stmt)
            if result == SQLITE_ROW { return BackupIssueRecord.decode(columnText(stmt, 0)) }
            if result != SQLITE_DONE {
                connection.markFailed(resultCode: sqlite3_extended_errcode(db))
                throw SQLiteStoreUnknownReadError()
            }
            return nil
        }
    }

    @discardableResult
    public func setRuntimeIssue(_ issue: BackupIssueRecord?, for key: BackupRuntimeIssueKey) -> Bool {
        connection.withLock {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            if let issue {
                guard
                    requireOperational(
                        sqlite3_prepare_v2(
                            db,
                            "INSERT INTO backup_sync_runtime_issue(key, value) VALUES(?, ?) "
                                + "ON CONFLICT(key) DO UPDATE SET value=excluded.value;",
                            -1, &stmt, nil
                        ) == SQLITE_OK)
                else { return false }
                guard (try? connection.bindText(stmt, 1, key.rawValue)) != nil,
                    (try? connection.bindText(stmt, 2, issue.persistedValue)) != nil
                else { return false }
            } else {
                guard
                    requireOperational(
                        sqlite3_prepare_v2(
                            db, "DELETE FROM backup_sync_runtime_issue WHERE key=?;", -1, &stmt, nil
                        ) == SQLITE_OK)
                else { return false }
                guard (try? connection.bindText(stmt, 1, key.rawValue)) != nil else { return false }
            }
            return requireOperational(sqlite3_step(stmt) == SQLITE_DONE)
        }
    }

    private static let upsertReplaceableStateList =
        "'discovered','queuedForUpload','failed','paused','sourceMissing','blockedByDraft','skippedRemoteDeletion'"

    /// A claimed row (`checking`) keeps its receipt like a reconciliation row: the claim carries the receipt of an
    /// upload that already reached Proton, and stale recovery resumes from it.
    private static let upsertSQL = """
        INSERT INTO backup_sync_queue(
          source_kind, source_id, resource, revision_us, original_filename,
          byte_count, state, attempts, last_error, updated_at, remote_commit_reconciliation
        ) VALUES(?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(source_kind, source_id, resource, revision_us) DO UPDATE SET
          original_filename=excluded.original_filename,
          byte_count=excluded.byte_count,
          state=CASE
            WHEN backup_sync_queue.state IN (\(upsertReplaceableStateList)) THEN excluded.state
            ELSE backup_sync_queue.state
          END,
          attempts=CASE
            WHEN backup_sync_queue.state IN (\(upsertReplaceableStateList)) THEN excluded.attempts
            ELSE backup_sync_queue.attempts
          END,
          last_error=CASE
            WHEN backup_sync_queue.state IN (\(upsertReplaceableStateList)) THEN excluded.last_error
            ELSE backup_sync_queue.last_error
          END,
          remote_commit_reconciliation=CASE
            WHEN backup_sync_queue.state IN ('needsRemoteReconciliation','checking')
              THEN backup_sync_queue.remote_commit_reconciliation
            ELSE excluded.remote_commit_reconciliation
          END,
          updated_at=CASE
            WHEN backup_sync_queue.state='needsRemoteReconciliation'
              THEN backup_sync_queue.updated_at
            ELSE excluded.updated_at
          END;
        """

    private static func openOnce(url: URL, policy: LibraryDatabasePolicy) -> OpaquePointer? {
        let schema = """
            CREATE TABLE IF NOT EXISTS backup_sync_queue_info(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS backup_sync_runtime_issue(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS backup_sync_queue(
              source_kind       TEXT NOT NULL,
              source_id         TEXT NOT NULL,
              resource          TEXT NOT NULL,
              revision_us       INTEGER NOT NULL,
              original_filename TEXT NOT NULL,
              byte_count        INTEGER,
              state             TEXT NOT NULL,
              attempts          INTEGER NOT NULL,
              last_error        TEXT,
              updated_at        REAL NOT NULL,
              remote_commit_reconciliation BLOB,
              PRIMARY KEY(source_kind, source_id, resource, revision_us)
            );
            CREATE INDEX IF NOT EXISTS backup_sync_queue_runnable_idx
              ON backup_sync_queue(state, updated_at);
            CREATE INDEX IF NOT EXISTS backup_sync_queue_priority_idx
              ON backup_sync_queue(state, revision_us DESC);
            CREATE INDEX IF NOT EXISTS backup_sync_queue_source_idx
              ON backup_sync_queue(source_kind, source_id, resource);
            """

        return SQLiteStoreSchemaGate.openCurrentStore(
            at: url,
            schemaSQL: schema,
            policy: policy,
            verifyVersion: schemaVersionRow.verify,
            stampVersion: schemaVersionRow.stamp
        )
    }

    /// Binds every column of one row. A failed bind throws; the caller must not step the statement (#1194).
    private func bind(_ entry: UploadBackupSyncQueueEntry, to stmt: OpaquePointer?) throws {
        guard connection.bindUploadSource(entry.source, to: stmt, from: 1) else {
            throw SQLiteStoreUnknownReadError()
        }
        sqlite3_bind_int64(stmt, 4, entry.revision.rawValue)
        try connection.bindText(stmt, 5, entry.originalFilename)
        if let byteCount = entry.byteCount {
            sqlite3_bind_int64(stmt, 6, byteCount)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        try connection.bindText(stmt, 7, entry.state.rawValue)
        sqlite3_bind_int(stmt, 8, Int32(entry.attempts))
        try connection.bindText(stmt, 9, entry.lastError)
        sqlite3_bind_double(stmt, 10, entry.updatedAt.timeIntervalSince1970)
        // A receipt that does not bind must fail the write: the row would lose its upload receipt.
        try connection.bindBlob(
            stmt, 11, entry.remoteCommitReconciliation.flatMap { try? JSONEncoder().encode($0) })
    }

    private func row(
        _ stmt: OpaquePointer?,
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        offset: Int32 = 0
    ) -> UploadBackupSyncQueueEntry? {
        let reconciliationColumn = offset + 6
        let hasReconciliation = sqlite3_column_type(stmt, reconciliationColumn) != SQLITE_NULL
        let decodedReconciliation = reconciliation(stmt, column: reconciliationColumn)
        // A receipt that does not decode and a state this build does not know make the row unknown, never a failed
        // row (#1583), as in `summary()`.
        guard !hasReconciliation || decodedReconciliation != nil,
            let state = columnText(stmt, offset + 2).flatMap(UploadBackupSyncQueueState.init(rawValue:))
        else {
            connection.markFailed()
            return nil
        }
        return UploadBackupSyncQueueEntry(
            source: source,
            revision: revision,
            originalFilename: columnText(stmt, offset) ?? "",
            byteCount: sqlite3_column_type(stmt, offset + 1) == SQLITE_NULL
                ? nil : sqlite3_column_int64(stmt, offset + 1),
            state: state,
            attempts: Int(sqlite3_column_int(stmt, offset + 3)),
            lastError: columnText(stmt, offset + 4),
            remoteCommitReconciliation: decodedReconciliation,
            updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, offset + 5))
        )
    }

    private func sourceFromColumns(
        _ stmt: OpaquePointer?,
        kindColumn: Int32,
        idColumn: Int32,
        resourceColumn: Int32
    ) -> UploadSourceIdentity? {
        guard let kindRaw = columnText(stmt, kindColumn),
            let kind = UploadSourceIdentity.Kind(rawValue: kindRaw),
            let id = columnText(stmt, idColumn),
            let resourceRaw = columnText(stmt, resourceColumn)
        else {
            return nil
        }
        let resource = UploadSourceIdentity.Resource(rawValue: resourceRaw)
        return UploadSourceIdentity(kind: kind, identifier: id, resource: resource)
    }

    /// A failed bind throws before the step (#1194).
    private func earliestEntry(
        sql: String, bind: (OpaquePointer?) throws -> Void = { _ in }
    ) throws -> UploadBackupSyncQueueEntry? {
        try connection.withLock {
            try beginReadLocked()
            var stmt: OpaquePointer?
            guard requireOperational(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK) else {
                throw SQLiteStoreUnknownReadError()
            }
            defer { sqlite3_finalize(stmt) }
            try bind(stmt)
            let result = sqlite3_step(stmt)
            guard result == SQLITE_ROW else {
                if result != SQLITE_DONE {
                    connection.markFailed(resultCode: sqlite3_extended_errcode(db))
                    throw SQLiteStoreUnknownReadError()
                }
                return nil
            }
            guard let source = sourceFromColumns(stmt, kindColumn: 0, idColumn: 1, resourceColumn: 2) else {
                connection.markFailed()
                throw SQLiteStoreUnknownReadError()
            }
            guard
                let entry = row(
                    stmt,
                    source: source,
                    revision: UploadBackupRevision(rawValue: sqlite3_column_int64(stmt, 3)),
                    offset: 4
                )
            else { throw SQLiteStoreUnknownReadError() }
            return entry
        }
    }

    // MARK: - Observed writes

    @discardableResult
    public func upsert(_ entry: UploadBackupSyncQueueEntry) -> Bool {
        upsertBatch([entry])
    }

    @discardableResult
    public func upsertBatch(_ entries: [UploadBackupSyncQueueEntry]) -> Bool {
        guard !entries.isEmpty else { return true }
        guard let change = upsertBatchUnobserved(entries) else { return false }
        notify(change)
        return true
    }

    public func claimRunnable(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?
    ) -> [UploadBackupSyncQueueEntry]? {
        claimNotifying(limit: limit, claimedAt: claimedAt, excludedSources: excludedSources, files: files)?.map(\.entry)
    }

    public func claimRunnableOrderingLocalReadFailuresLast(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?
    ) -> [UploadBackupClaimedEntry]? {
        claimNotifying(
            limit: limit, claimedAt: claimedAt, excludedSources: excludedSources, files: files,
            ordersLocalReadFailuresLast: true)
    }

    private func claimNotifying(
        limit: Int, claimedAt: Date, excludedSources: [UploadSourceIdentity], files: BackupFileClaimFilter?,
        ordersLocalReadFailuresLast: Bool = false
    ) -> [UploadBackupClaimedEntry]? {
        let claimed = claimRunnableUnobserved(
            limit: limit, claimedAt: claimedAt, excludedSources: excludedSources, files: files,
            ordersLocalReadFailuresLast: ordersLocalReadFailuresLast)
        if let claimed, !claimed.isEmpty { notify(UploadBackupSyncQueueChange(sources: claimed.map(\.entry.source))) }
        return claimed
    }

    /// Replaces the list in one write on this connection's temporary database. A failure drops the list and leaves the
    /// queue state untouched: the list is only a cache of the hint file, so it never marks the queue failed.
    public func loadLocalReadFailureHints(_ sources: [UploadSourceIdentity]) -> Bool {
        connection.withLock {
            localReadFailureHintsLoaded = false
            guard let db,
                sqlite3_exec(
                    db,
                    """
                    CREATE TEMP TABLE IF NOT EXISTS backup_local_read_failure(
                      source_kind TEXT NOT NULL, source_id TEXT NOT NULL, PRIMARY KEY(source_kind, source_id)
                    ) WITHOUT ROWID;
                    DELETE FROM temp.backup_local_read_failure;
                    """, nil, nil, nil) == SQLITE_OK
            else { return false }
            guard insertLocalReadFailureHintsLocked(sources, db: db) else {
                sqlite3_exec(db, "DELETE FROM temp.backup_local_read_failure;", nil, nil, nil)
                return false
            }
            localReadFailureHintsLoaded = true
            return true
        }
    }

    public func addLocalReadFailureHints(_ sources: [UploadSourceIdentity]) -> Bool {
        connection.withLock {
            guard localReadFailureHintsLoaded, let db else { return false }
            guard insertLocalReadFailureHintsLocked(sources, db: db) else {
                localReadFailureHintsLoaded = false
                return false
            }
            return true
        }
    }

    public func dropLocalReadFailureHints() {
        connection.withLock {
            localReadFailureHintsLoaded = false
            if let db { sqlite3_exec(db, "DELETE FROM temp.backup_local_read_failure;", nil, nil, nil) }
        }
    }

    public var holdsUploads: Bool { connection.withLock { listsHeldUploads } }

    public func holdUpload(of source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        connection.withLock {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard let db,
                sqlite3_exec(
                    db,
                    """
                    CREATE TEMP TABLE IF NOT EXISTS backup_held_upload(
                      source_kind TEXT NOT NULL, source_id TEXT NOT NULL, revision_us INTEGER NOT NULL,
                      PRIMARY KEY(source_kind, source_id, revision_us)
                    ) WITHOUT ROWID;
                    """, nil, nil, nil) == SQLITE_OK,
                sqlite3_prepare_v2(
                    db, "INSERT OR IGNORE INTO temp.backup_held_upload VALUES(?, ?, ?);", -1, &stmt, nil) == SQLITE_OK,
                SQLiteBinding.text(stmt, 1, source.kind.rawValue) == SQLITE_OK,
                SQLiteBinding.text(stmt, 2, source.identifier) == SQLITE_OK,
                sqlite3_bind_int64(stmt, 3, revision.rawValue) == SQLITE_OK,
                sqlite3_step(stmt) == SQLITE_DONE
            else { return false }
            listsHeldUploads = true
            return true
        }
    }

    public func releaseHeldUploads() {
        connection.withLock {
            guard listsHeldUploads else { return }
            listsHeldUploads = false
            if let db { sqlite3_exec(db, "DELETE FROM temp.backup_held_upload;", nil, nil, nil) }
        }
    }

    /// Inserts photo keys into the temporary list. Binds with `SQLiteBinding`, not `connection.bindText`, because a
    /// failure here must not count as a queue failure. Call under the lock.
    private func insertLocalReadFailureHintsLocked(_ sources: [UploadSourceIdentity], db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                db, "INSERT OR IGNORE INTO temp.backup_local_read_failure(source_kind, source_id) VALUES(?, ?);", -1,
                &stmt, nil) == SQLITE_OK
        else {
            sqlite3_finalize(stmt)
            return false
        }
        defer { sqlite3_finalize(stmt) }
        for source in sources {
            sqlite3_reset(stmt)
            guard SQLiteBinding.text(stmt, 1, source.kind.rawValue) == SQLITE_OK,
                SQLiteBinding.text(stmt, 2, source.identifier) == SQLITE_OK,
                sqlite3_step(stmt) == SQLITE_DONE
            else { return false }
        }
        return true
    }

    @discardableResult
    public func requeueStaleActive(before cutoff: Date, updatedAt: Date) -> Int? {
        let changed = requeueStaleActiveUnobserved(before: cutoff, updatedAt: updatedAt)
        if let changed, changed > 0 { notify(.all) }
        return changed
    }

    @discardableResult
    public func requeueFailed(updatedAt: Date, attempts: Int = 0) -> Int {
        let changed = requeueFailedUnobserved(updatedAt: updatedAt, attempts: attempts)
        if changed > 0 { notify(.all) }
        return changed
    }

    @discardableResult
    public func makeRetryableWorkEligible(updatedAt: Date) -> Int {
        let changed = makeRetryableWorkEligibleUnobserved(updatedAt: updatedAt)
        if changed > 0 { notify(.all) }
        return changed
    }

    @discardableResult
    public func updateState(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        state: UploadBackupSyncQueueState,
        attempts: Int?,
        lastError: String?,
        updatedAt: Date
    ) -> Bool {
        let result = updateStateUnobserved(
            source: source,
            revision: revision,
            state: state,
            attempts: attempts,
            lastError: lastError,
            updatedAt: updatedAt
        )
        if result {
            recordSupportEvent(source: source, state: state, lastError: lastError)
            notify(UploadBackupSyncQueueChange(sources: [source]))
        }
        return result
    }

    /// The new state of one revision in `updateStates`. The attempt count stays.
    public struct StateUpdate: Sendable, Equatable {
        public let revision: UploadBackupRevision
        public let state: UploadBackupSyncQueueState
        public let lastError: String?

        public init(revision: UploadBackupRevision, state: UploadBackupSyncQueueState, lastError: String?) {
            self.revision = revision
            self.state = state
            self.lastError = lastError
        }
    }

    /// Writes several revisions of one source together: every row changes, or, after a missing row or a failed
    /// statement, none does and the result is false. An empty list writes nothing and succeeds.
    @discardableResult
    public func updateStates(of source: UploadSourceIdentity, _ updates: [StateUpdate], updatedAt: Date) -> Bool {
        guard !updates.isEmpty else { return true }
        guard updateStatesUnobserved(of: source, updatedAt: updatedAt, select: { updates }) != nil else { return false }
        notify(UploadBackupSyncQueueChange(sources: [source]))
        return true
    }

    @discardableResult
    public func markNeedsRemoteReconciliation(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        reconciliation: UploadRemoteCommitReconciliation,
        lastError: String?,
        updatedAt: Date
    ) -> Bool {
        let result = markNeedsRemoteReconciliationUnobserved(
            source: source,
            revision: revision,
            reconciliation: reconciliation,
            lastError: lastError,
            updatedAt: updatedAt
        )
        if result {
            recordSupportEvent(source: source, state: .needsRemoteReconciliation, lastError: lastError)
            notify(UploadBackupSyncQueueChange(sources: [source]))
        }
        return result
    }

    @discardableResult
    public func remove(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool {
        let result = removeUnobserved(source: source, revision: revision)
        if result { notify(UploadBackupSyncQueueChange(sources: [source])) }
        return result
    }

    @discardableResult
    public func removeUnsavedEarlierRevisions(
        of source: UploadSourceIdentity, through revision: UploadBackupRevision, except kept: UploadBackupRevision
    ) -> Bool {
        removeUnsavedEarlierRevisions([.init(source: source, through: revision, kept: kept)])
    }

    @discardableResult
    public func removeUnsavedEarlierRevisions(of entries: [UploadBackupSyncQueueEntry]) -> Bool {
        removeUnsavedEarlierRevisions(entries.map { .init(source: $0.source, through: $0.revision, kept: $0.revision) })
    }

    private func removeUnsavedEarlierRevisions(_ scopes: [ObsoleteRevisionScope]) -> Bool {
        guard let changed = removeUnsavedEarlierRevisionsUnobserved(scopes) else { return false }
        // Most backups remove nothing; only committed changes reach the observers.
        if !changed.isEmpty { notify(UploadBackupSyncQueueChange(sources: Array(changed))) }
        return true
    }

    @discardableResult
    public func removeSettledRevisions(
        of source: UploadSourceIdentity, except revision: UploadBackupRevision
    ) -> Bool {
        let result = removeSettledRevisionsUnobserved(of: source, except: revision)
        if result { notify(UploadBackupSyncQueueChange(sources: [source])) }
        return result
    }

    @discardableResult
    public func removeSources(kind: UploadSourceIdentity.Kind, identifiers: [String]) -> Int {
        let removed = removeSourcesUnobserved(kind: kind, identifiers: identifiers)
        if removed > 0 { notify(.sources([kind: Set(identifiers)])) }
        return removed
    }

    /// Removes the folder-backup rows that no registered folder holds, also a row with an upload receipt: the person
    /// removed its folder, and the item already exists in Proton. A folder whose path is unknown, for example on a drive
    /// that is not mounted, or a folder list that is missing or could not be read proves no row outside, so nothing is
    /// removed, and every receipt stays (#1583).
    @discardableResult
    public func removeFileSources(outside scope: WatchedFolderScope) -> Int {
        guard let registeredRoots = scope.registeredRoots else { return 0 }
        let removed = removeFileSourcesUnobserved(outsideRootPaths: registeredRoots)
        if removed > 0 { notify(.all) }
        return removed
    }

    private func notify(_ change: UploadBackupSyncQueueChange) {
        let observers = observerLock.withLock { Array(changeObservers.values) }
        for observer in observers { observer(change) }
    }

    /// Rows of these sources (same kind and identifier, any resource or revision) stay out of a runnable-set query.
    private struct SourceExclusion {
        var keys: [(kind: String, identifier: String)] = []
        /// Nil admits every folder row.
        var files: BackupFileClaimFilter?
        /// Leaves out the rows that `holdUpload` lists, one primary-key lookup per row.
        let leavesOutHeld: Bool

        init(
            _ sources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter? = nil, leavesOutHeld: Bool
        ) {
            self.leavesOutHeld = leavesOutHeld
            var seen: Set<String> = []
            for source in sources where seen.insert(source.kind.rawValue + "|" + source.identifier).inserted {
                keys.append((source.kind.rawValue, source.identifier))
            }
            self.files = files
        }

        var clause: String {
            String(repeating: "\n  AND NOT (source_kind=? AND source_id=?)", count: keys.count) + fileClause
                + (leavesOutHeld ? Self.heldClause : "")
        }

        private static let heldClause = """

              AND NOT EXISTS(SELECT 1 FROM temp.backup_held_upload h
                             WHERE h.source_kind = backup_sync_queue.source_kind
                               AND h.source_id = backup_sync_queue.source_id
                               AND h.revision_us = backup_sync_queue.revision_us)
            """

        /// The rule of `BackupFileClaimFilter.admits(path:)`: a folder row in a present readable folder, or one that no
        /// readable or registered folder holds while every registered folder is known, and never one below a root that
        /// another volume holds now (#1641).
        private var fileClause: String {
            guard let files else { return "" }
            func anyPrefix(_ count: Int) -> String {
                count == 0
                    ? "0"
                    : Array(repeating: "substr(source_id, 1, length(?))=?", count: count).joined(separator: " OR ")
            }
            let outside =
                files.registeredRoots.map { "NOT (\(anyPrefix(files.readableRoots.count + $0.count)))" } ?? "0"
            return "\n  AND (source_kind<>? OR (((\(anyPrefix(files.presentRoots.count))) OR (\(outside)))"
                + " AND NOT (\(anyPrefix(files.blockedRoots.count)))))"
        }

        /// The roots in the order of `fileClause`, each bound twice.
        var fileRoots: [String] {
            guard let files else { return [] }
            return files.presentRoots + (files.registeredRoots.map { files.readableRoots + $0 } ?? [])
                + files.blockedRoots
        }
    }

    /// Binds the exclusion's parameters from `first` on and returns the next free parameter index. A failed bind
    /// throws; the caller must not step the statement (#1194).
    private func bind(_ exclusion: SourceExclusion, to stmt: OpaquePointer?, from first: Int32) throws -> Int32 {
        var parameter = first
        for key in exclusion.keys {
            try connection.bindText(stmt, parameter, key.kind)
            try connection.bindText(stmt, parameter + 1, key.identifier)
            parameter += 2
        }
        guard exclusion.files != nil else { return parameter }
        try connection.bindText(stmt, parameter, UploadSourceIdentity.Kind.fileURL.rawValue)
        parameter += 1
        for root in exclusion.fileRoots {
            try connection.bindText(stmt, parameter, root)
            try connection.bindText(stmt, parameter + 1, root)
            parameter += 2
        }
        return parameter
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
            let text = sqlite3_column_text(stmt, index)
        else {
            return nil
        }
        return String(cString: text)
    }

    private func reconciliation(
        _ stmt: OpaquePointer?,
        column: Int32
    ) -> UploadRemoteCommitReconciliation? {
        guard sqlite3_column_type(stmt, column) != SQLITE_NULL,
            let bytes = sqlite3_column_blob(stmt, column)
        else {
            return nil
        }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, column)))
        return try? JSONDecoder().decode(UploadRemoteCommitReconciliation.self, from: data)
    }
}

extension UploadBackupSyncQueueManifestStore: UploadBackupSyncQueueObserving {
    public func setChangeObserver(_ observer: (@Sendable (UploadBackupSyncQueueChange) -> Void)?) {
        observerLock.withLock { changeObservers[legacyObserverID] = observer }
    }

    public func changes() -> AsyncStream<UploadBackupSyncQueueChange> {
        let id = UUID()
        return AsyncStream { continuation in
            observerLock.withLock { changeObservers[id] = { continuation.yield($0) } }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                _ = self.observerLock.withLock { self.changeObservers.removeValue(forKey: id) }
            }
        }
    }

    private static let unsettledCondition = """
        state NOT IN ('alreadyBackedUp', 'completed', 'skippedRemoteDeletion', 'sourceMissing',
                      'dismissedFailure')
        """

    // MARK: - Complete reads for decisions (#1004)
    // Each runs the same SQL as its legacy reader. It refuses an open transaction or a lasting failure, checks the
    // binds of library values, and throws `SQLiteStoreUnknownReadError` on a failed statement or a row that does not
    // decode. It never answers a prefix.

    public func decisionUnsettledRows() throws -> [UploadBackupQueueRowState] {
        try rowStates(where: Self.unsettledCondition, bindings: [nil])
            .filter { $0.state != .dismissedFailure }
    }

    public func decisionUncheckedRows() throws -> [UploadBackupQueueRowState] {
        // Use the state index. The inventory includes every parked row and scans the settled history.
        let states = UploadBackupSyncQueueState.uncheckedStates.map { "'\($0.rawValue)'" }.joined(separator: ",")
        return try rowStates(where: "state IN (\(states))", bindings: [nil])
            .filter { $0.state != .dismissedFailure }
    }

    public func decisionEarliestEntry(in state: UploadBackupSyncQueueState) throws -> UploadBackupSyncQueueEntry? {
        try earliestEntry(sql: Self.earliestEntrySQL(forState: state.rawValue) + ";")
    }

    /// Every row of the given sources, from a complete read.
    public func decisionRows(
        kind: UploadSourceIdentity.Kind, identifiers: Set<String>
    ) throws -> [UploadBackupQueueRowState] {
        guard !identifiers.isEmpty else { return [] }
        let ordered = identifiers.sorted()
        let pageSize = min(500, ordered.count)
        let placeholders = Array(repeating: "?", count: pageSize).joined(separator: ",")
        return try rowStates(
            where: "source_kind=? AND source_id IN (\(placeholders))",
            bindings: stride(from: 0, to: ordered.count, by: pageSize).map { offset in
                let page = ordered[offset..<min(offset + pageSize, ordered.count)]
                return { stmt in
                    try self.connection.bindText(stmt, 1, kind.rawValue)
                    for (index, identifier) in page.enumerated() {
                        try self.connection.bindText(stmt, Int32(index + 2), identifier)
                    }
                }
            }
        )
    }

    /// Cosmetic admission read: failure must not change the queue's operational health.
    public func backedUpRevisions(kind: UploadSourceIdentity.Kind) -> [String: UploadBackupRevision] {
        connection.withLock {
            var stmt: OpaquePointer?
            guard
                sqlite3_prepare_v2(
                    db,
                    """
                    SELECT source_id, MAX(revision_us) FROM backup_sync_queue
                    WHERE source_kind=? AND state IN ('alreadyBackedUp', 'completed')
                      AND source_id IN (
                        SELECT source_id FROM backup_sync_queue WHERE source_kind=? AND state='queuedForUpload'
                      )
                    GROUP BY source_id;
                    """,
                    -1, &stmt, nil) == SQLITE_OK
            else { return [:] }
            defer { sqlite3_finalize(stmt) }
            // A failed bind answers the same empty map as a failed statement, and like it records nothing.
            guard SQLiteBinding.text(stmt, 1, kind.rawValue) == SQLITE_OK,
                SQLiteBinding.text(stmt, 2, kind.rawValue) == SQLITE_OK
            else { return [:] }
            var result: [String: UploadBackupRevision] = [:]
            var step = sqlite3_step(stmt)
            while step == SQLITE_ROW {
                if let identifier = columnText(stmt, 0) {
                    result[identifier] = UploadBackupRevision(rawValue: sqlite3_column_int64(stmt, 1))
                }
                step = sqlite3_step(stmt)
            }
            guard step == SQLITE_DONE else { return [:] }
            return result
        }
    }

    /// Runs one prepared query for each page. Resetting bindings leaves unused page slots NULL. It refuses an
    /// open transaction or a lasting failure and throws on a failed statement or a row that does not decode, so it
    /// never answers a prefix.
    private func rowStates(
        where condition: String,
        bindings: [((OpaquePointer?) throws -> Void)?]
    ) throws -> [UploadBackupQueueRowState] {
        try connection.withLock {
            guard readerMayProceedLocked() else { throw SQLiteStoreUnknownReadError() }
            var stmt: OpaquePointer?
            guard
                requireOperational(
                    sqlite3_prepare_v2(
                        db,
                        """
                        SELECT source_kind, source_id, resource, revision_us, state, original_filename, updated_at, last_error
                        FROM backup_sync_queue WHERE \(condition);
                        """,
                        -1, &stmt, nil
                    ) == SQLITE_OK)
            else { throw SQLiteStoreUnknownReadError() }
            defer { sqlite3_finalize(stmt) }
            var result: [UploadBackupQueueRowState] = []
            for bind in bindings {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                try bind?(stmt)
                var step = sqlite3_step(stmt)
                while step == SQLITE_ROW {
                    if let source = sourceFromColumns(stmt, kindColumn: 0, idColumn: 1, resourceColumn: 2),
                        let state = columnText(stmt, 4).flatMap(UploadBackupSyncQueueState.init(rawValue:))
                    {
                        result.append(
                            UploadBackupQueueRowState(
                                source: source,
                                revision: UploadBackupRevision(rawValue: sqlite3_column_int64(stmt, 3)),
                                state: UploadBackupSyncQueueEntry.isDismissedSourceRecheck(
                                    sourceKind: source.kind, state: state, lastError: columnText(stmt, 7))
                                    ? .dismissedFailure : state,
                                originalFilename: columnText(stmt, 5) ?? "",
                                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
                            ))
                    } else {
                        connection.markFailed()
                        throw SQLiteStoreUnknownReadError()
                    }
                    step = sqlite3_step(stmt)
                }
                if step != SQLITE_DONE {
                    connection.markFailed(resultCode: sqlite3_extended_errcode(db))
                    throw SQLiteStoreUnknownReadError()
                }
            }
            return result
        }
    }
}

extension UploadBackupSyncQueueManifestStore: BackupQueueSupportSource {
    /// Group only local scalar columns. No source identifier, filename, receipt, or backend detail leaves this method.
    public func backupSupportSnapshot() -> BackupQueueSupportSnapshot {
        connection.withLock {
            guard db != nil, !connection.operationFailed else { return BackupQueueSupportSnapshot() }
            var stmt: OpaquePointer?
            guard
                sqlite3_prepare_v2(
                    db,
                    """
                    SELECT state, resource, last_error, source_kind, COUNT(*) FROM backup_sync_queue
                    GROUP BY state, resource, last_error, source_kind;
                    """,
                    -1, &stmt, nil
                ) == SQLITE_OK
            else { return BackupQueueSupportSnapshot() }
            defer { sqlite3_finalize(stmt) }
            var states: [BackupQueueSupportSnapshot.State: Int] = [:]
            var resources: [BackupQueueSupportSnapshot.ResourceKind: Int] = [:]
            var waiting: [BackupQueueSupportSnapshot.Reason: Int] = [:]
            var parked: [BackupQueueSupportSnapshot.Reason: Int] = [:]
            var total = 0
            var step = sqlite3_step(stmt)
            while step == SQLITE_ROW {
                let rawState = columnText(stmt, 0) ?? ""
                let lastError = columnText(stmt, 2)
                var state = BackupQueueSupportSnapshot.State(rawValue: rawState) ?? .unknown
                if let sourceKind = columnText(stmt, 3).flatMap(UploadSourceIdentity.Kind.init(rawValue:)),
                    let queueState = UploadBackupSyncQueueState(rawValue: rawState),
                    UploadBackupSyncQueueEntry.isDismissedSourceRecheck(
                        sourceKind: sourceKind, state: queueState, lastError: lastError)
                {
                    state = .dismissedFailure
                }
                let resource = Self.supportResourceKind(columnText(stmt, 1) ?? "")
                let reason = Self.supportReason(lastError)
                let count = Int(sqlite3_column_int64(stmt, 4))
                total += count
                states[state, default: 0] += count
                resources[resource, default: 0] += count
                switch state {
                case .discovered, .queuedForUpload, .needsRemoteReconciliation, .failed:
                    waiting[reason, default: 0] += count
                case .blockedByDraft, .failedPermanent, .paused, .sourceMissing, .dismissedFailure:
                    parked[reason, default: 0] += count
                default:
                    break
                }
                step = sqlite3_step(stmt)
            }
            guard step == SQLITE_DONE else { return BackupQueueSupportSnapshot() }
            var result = BackupQueueSupportSnapshot()
            result.isAvailable = true
            result.total = total
            result.countsByState = BackupQueueSupportSnapshot.State.allCases.map {
                .init(state: $0, count: states[$0, default: 0])
            }
            result.countsByResourceKind = BackupQueueSupportSnapshot.ResourceKind.allCases.map {
                .init(resourceKind: $0, count: resources[$0, default: 0])
            }
            result.waitingByReason = BackupQueueSupportSnapshot.Reason.allCases.map {
                .init(reason: $0, count: waiting[$0, default: 0])
            }
            result.parkedByReason = BackupQueueSupportSnapshot.Reason.allCases.map {
                .init(reason: $0, count: parked[$0, default: 0])
            }
            return result
        }
    }

    /// Only the issue kind of a stored error leaves the device, never its text.
    private static func supportReason(_ error: String?) -> BackupQueueSupportSnapshot.Reason {
        if let issue = BackupIssueRecord.decode(error) {
            return BackupQueueSupportSnapshot.Reason(rawValue: issue.kind.rawValue) ?? .unknown
        }
        return (error?.isEmpty ?? true) ? .none : .unclassified
    }

    /// Transitions that end, pause, or retry a row. Steady progress (checking, hashing, uploading) is left out,
    /// so the bounded trail keeps the events that explain a stuck or failed photo.
    private func recordSupportEvent(
        source: UploadSourceIdentity, state: UploadBackupSyncQueueState, lastError: String?
    ) {
        let kind: SupportEventTrail.Kind
        switch state {
        case .completed: kind = .backupRowCompleted
        case .alreadyBackedUp: kind = .backupRowAlreadyBackedUp
        case .skippedRemoteDeletion: kind = .backupRowSkipped
        case .needsRemoteReconciliation: kind = .backupRowNeedsReconciliation
        case .failed: kind = .backupRowWaiting
        case .discovered, .queuedForUpload:
            guard lastError?.isEmpty == false else { return }
            kind = .backupRowWaiting
        case .blockedByDraft, .failedPermanent, .paused, .sourceMissing, .dismissedFailure: kind = .backupRowParked
        default: return
        }
        supportTrail.record(
            kind, subject: source.identifier, resourceKind: Self.supportResourceKind(source.resource.rawValue),
            reason: Self.supportReason(lastError))
    }

    private static func supportResourceKind(_ raw: String) -> BackupQueueSupportSnapshot.ResourceKind {
        if raw == UploadSourceIdentity.Resource.primary.rawValue { return .primary }
        if raw == UploadSourceIdentity.Resource.livePairedVideo.rawValue { return .livePairedVideo }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "photoKit", !parts[2].isEmpty,
            parts[2].utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
            let role = BackupQueueSupportSnapshot.ResourceKind(rawValue: String(parts[1])),
            role != .primary, role != .livePairedVideo
        else { return .other }
        return role
    }
}
