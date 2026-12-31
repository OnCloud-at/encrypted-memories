import Foundation
import SQLite3

/// The one implementation that binds TEXT and BLOB values for the SQLite stores (#1194). It returns the bind's own
/// result code. A failed bind leaves its parameter NULL, so a caller that steps anyway reads "no row" or stores NULL:
/// check the result, or use `SQLiteStoreConnection.bindText` and `bindBlob`, which record the failure and throw.
public enum SQLiteBinding {
    /// Binds `value` as TEXT, or SQL NULL for nil. SQLite copies the text before the call returns.
    public static func text(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) -> Int32 {
        guard let value else { return sqlite3_bind_null(statement, index) }
        return sqlite3_bind_text(statement, index, value, -1, SQLiteStoreSchemaGate.transientDestructor)
    }

    /// Binds `value` as TEXT, or SQL NULL for nil, and tells whether the bind succeeded. A caller that gets false must
    /// not step the statement: the parameter stayed NULL.
    public static func bindText(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) -> Bool {
        text(statement, index, value) == SQLITE_OK
    }

    /// Binds `value` as a BLOB, or SQL NULL for nil, and tells whether the bind succeeded, as `bindText` does.
    public static func bindBlob(_ statement: OpaquePointer?, _ index: Int32, _ value: Data?) -> Bool {
        blob(statement, index, value) == SQLITE_OK
    }

    /// The SQLite plan of `sql` on `db`, one line per plan step joined with " | ". Empty when the statement does not
    /// prepare. It binds nothing and runs nothing; the stores' tests read plans through it.
    public static func queryPlan(of sql: String, in db: OpaquePointer?) -> String {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &stmt, nil) == SQLITE_OK else { return "" }
        defer { sqlite3_finalize(stmt) }
        var lines: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let detail = sqlite3_column_text(stmt, 3) { lines.append(String(cString: detail)) }
        }
        return lines.joined(separator: " | ")
    }

    /// Binds `value` as a BLOB, or SQL NULL for nil. SQLite copies the bytes before the call returns.
    public static func blob(_ statement: OpaquePointer?, _ index: Int32, _ value: Data?) -> Int32 {
        guard let value else { return sqlite3_bind_null(statement, index) }
        return value.withUnsafeBytes { bytes in
            sqlite3_bind_blob64(
                statement, index, bytes.baseAddress, sqlite3_uint64(bytes.count),
                SQLiteStoreSchemaGate.transientDestructor)
        }
    }
}

/// The `BEGIN IMMEDIATE` transaction frame for the SQLite stores that record no failure on their handle.
/// `SQLiteStoreConnection.immediateTransaction` is the frame for the stores that record their failures.
public enum SQLiteTransaction {
    /// Runs `body` in one `BEGIN IMMEDIATE` transaction on `db`. A transaction that cannot begin runs no body. A body
    /// that returns false, or a commit that fails, rolls the transaction back. Returns true only after a commit.
    public static func immediate(_ db: OpaquePointer?, _ body: () -> Bool) -> Bool {
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return false }
        guard body(), sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            return false
        }
        return true
    }
}

/// Owns an already-verified store handle. Opening and connection tuning stay in SQLiteStoreSchemaGate.
/// Access the handle and failure state only inside `withLock`. Finalize each statement before that closure returns.
/// `close` and `isOperational` take the same nonrecursive lock; do not call them inside `withLock`.
public final class SQLiteStoreConnection: @unchecked Sendable {
    private let lock = NSLock()
    public private(set) var database: OpaquePointer?
    public private(set) var operationFailed = false
    /// False once a recorded failure was not transient, see `transientResultCodes`.
    public private(set) var failuresAreTransient = true
    /// Every failure recorded on this connection, also the ones that a recovering health check forgot since.
    private var failuresRecorded: UInt64 = 0
    /// The code supplied by the last failed SQLite call. Read inside `withLock`.
    public private(set) var lastFailureResultCode: Int32?
    private let optimizesOnClose: Bool

    /// The primary SQLite result codes after which the same call can succeed when it runs again: the database was
    /// busy or locked, memory or disk space ran out, an I/O call failed, or the call was interrupted. Every other code,
    /// for example a corrupt database, a file that is no database, a read-only file, a schema change, a constraint or a
    /// misuse, and an unknown cause mean that the database itself may be wrong.
    public static let transientResultCodes: Set<Int32> = [
        SQLITE_BUSY, SQLITE_LOCKED, SQLITE_NOMEM, SQLITE_INTERRUPT, SQLITE_IOERR, SQLITE_FULL,
    ]
    /// Extended I/O codes that report damaged data, not a passing failure: SQLITE_IOERR_DATA and
    /// SQLITE_IOERR_CORRUPTFS.
    public static let corruptionResultCodes: Set<Int32> = [SQLITE_IOERR | (32 << 8), SQLITE_IOERR | (33 << 8)]

    /// Set optimizesOnClose to false only to preserve a store that never ran `PRAGMA optimize` on close.
    public init(database: OpaquePointer, optimizesOnClose: Bool = true) {
        self.database = database
        self.optimizesOnClose = optimizesOnClose
    }

    deinit { close() }

    public func withLock<Result>(_ body: () throws -> Result) rethrows -> Result {
        try lock.withLock(body)
    }

    /// Call inside `withLock`. A lasting failure stays recorded for the lifetime of this connection. A transient one
    /// stays recorded until `isOperationalAfterRecovery()` or `isOperationalAfterTransientFailure()` finds the
    /// database answering again.
    public func markFailed() {
        markFailed(resultCode: nil)
    }

    /// The key column as its exact stored text, or nil when it is not stored as TEXT, is not valid UTF-8, or holds a
    /// NUL byte. Such a key cannot be bound back unchanged as a page cursor, so a pass could never move past it: a
    /// BLOB sorts after every text key and would come back again (#1160, #1212).
    package static func exactKeyText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) == SQLITE_TEXT, let text = sqlite3_column_text(stmt, index) else {
            return nil
        }
        let bytes = UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(stmt, index)))
        guard !bytes.contains(0) else { return nil }
        return String(validating: bytes, as: UTF8.self)
    }

    package static func isTransient(_ code: Int32) -> Bool {
        transientResultCodes.contains(code & 0xFF) && !corruptionResultCodes.contains(code)
    }

    /// Call inside `withLock` with the result code of the failed call, extended or primary; nil for an unknown cause.
    public func markFailed(resultCode: Int32?) {
        operationFailed = true
        failuresRecorded &+= 1
        lastFailureResultCode = resultCode
        if resultCode.map(Self.isTransient) != true { failuresAreTransient = false }
    }

    /// Call inside `withLock` with a binding call's own result. A failed bind must not turn a key into SQL NULL.
    public func requireReadableBinding(resultCode: Int32) throws {
        guard resultCode == SQLITE_OK else {
            markFailed(resultCode: resultCode)
            throw SQLiteStoreUnknownReadError()
        }
    }

    /// Call inside `withLock`. Binds TEXT, or SQL NULL for nil, through `SQLiteBinding` (#1194). A failed bind is
    /// recorded with its own code and throws `SQLiteStoreUnknownReadError`, for a read and for a write alike: the
    /// caller must not step the statement.
    public func bindText(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) throws {
        try requireReadableBinding(resultCode: SQLiteBinding.text(statement, index, value))
    }

    /// Call inside `withLock`. Binds a BLOB, or SQL NULL for nil, as `bindText` binds TEXT (#1194).
    public func bindBlob(_ statement: OpaquePointer?, _ index: Int32, _ value: Data?) throws {
        try requireReadableBinding(resultCode: SQLiteBinding.blob(statement, index, value))
    }

    /// Call inside `withLock`. Ends the open transaction. Only a transaction that stays open records a failure: after a
    /// full disk, an I/O error, an interrupt or no memory, SQLite can roll back on its own, and the explicit rollback
    /// then fails without harm.
    public func rollBack() {
        guard let database else { return }
        let rollback = sqlite3_exec(database, "ROLLBACK;", nil, nil, nil)
        if sqlite3_get_autocommit(database) == 0 {
            markFailed(resultCode: rollback == SQLITE_OK ? nil : sqlite3_extended_errcode(database))
        }
    }

    /// Records an unknown-cause predicate under `withLock`. A successful predicate still requires an open handle.
    /// Use `requireOperationalRecordingSQLiteError` when the failed SQLite call's code must be retained.
    /// A prior failure does not change a later successful predicate.
    /// The operational probe remains false after any recorded failure.
    @discardableResult
    public func requireOperational(_ condition: Bool) -> Bool {
        let succeeded = database != nil && condition
        if !succeeded { markFailed() }
        return succeeded
    }

    /// Records a predicate under `withLock` with the failed SQLite call's current extended code.
    /// Preserves the supplied condition, including a true condition after close, and never clears a prior failure.
    @discardableResult
    public func requireOperationalRecordingSQLiteError(_ condition: Bool) -> Bool {
        if !condition, let database {
            markFailed(resultCode: sqlite3_extended_errcode(database))
        } else if !condition {
            markFailed()
        }
        return condition
    }

    /// Call inside `withLock`. Prepares `sql` on the handle, or records the failure as `requireOperational` does and
    /// returns nil. It binds and steps nothing; the caller finalizes the statement before `withLock` returns.
    public func prepare(_ sql: String) -> OpaquePointer? {
        let statement = Self.prepare(database, sql)
        return requireOperational(statement != nil) ? statement : nil
    }

    /// Prepares `sql` on `db` and records nothing; nil when it does not prepare, and `sqlite3_errcode(db)` tells why.
    public static func prepare(_ db: OpaquePointer?, _ sql: String) -> OpaquePointer? {
        var statement: OpaquePointer?
        return sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK ? statement : nil
    }

    public func isOperational() -> Bool { isOperational(probeDatabase: true) }

    /// How many failures this connection recorded so far. A caller that compares two counts learns whether a failure
    /// happened in between, also after a recovering health check forgot it.
    public func recordedFailureCount() -> UInt64 { withLock { failuresRecorded } }

    /// Set probeDatabase to false only to preserve a store's existing state-only operational check.
    public func isOperational(probeDatabase: Bool) -> Bool {
        withLock {
            guard database != nil, !operationFailed else { return false }
            guard probeDatabase else { return true }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(database, "SELECT 1;", -1, &statement, nil) == SQLITE_OK else {
                markFailed()
                return false
            }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else {
                markFailed()
                return false
            }
            return true
        }
    }

    /// For a store whose transient failure stops it only until the database answers again. A transaction that a
    /// failed rollback left open stops the store. After recorded failures that were all transient, reads a page of the
    /// database and forgets the failures when it answers. Each call still fails on its own. Any other failure, and a
    /// closed connection, stay recorded.
    public func isOperationalAfterRecovery() -> Bool {
        withLock {
            guard database != nil else { return false }
            guard sqlite3_get_autocommit(database) != 0 else { return false }
            guard operationFailed else { return true }
            guard failuresAreTransient else { return false }
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, "SELECT count(*) FROM sqlite_schema;", -1, &statement, nil) == SQLITE_OK,
                sqlite3_step(statement) == SQLITE_ROW
            else { return false }
            operationFailed = false
            return true
        }
    }

    /// The health probe for stores that must survive transient failures (#1004): a probe failure records its code like
    /// `isOperational()`, and a successful probe forgets earlier failures only when they were all transient. An open
    /// transaction stays false via the autocommit check; a closed connection stays false. Unlike
    /// `isOperationalAfterRecovery()`, this probe records what it sees, because a restored denied SELECT must not
    /// clear the recorded failure (`testQueueHealthProbeRecordsDeniedSelect`).
    ///
    /// The probe must read the database file. A constant `SELECT 1` compiles to a program that opens no read
    /// transaction and reads no page, so it succeeds while every real read still fails with BUSY or IOERR. Reading
    /// `sqlite_schema` proves the file answers before the recorded transient failure is forgotten.
    public func isOperationalAfterTransientFailure() -> Bool {
        withLock {
            guard database != nil else { return false }
            guard sqlite3_get_autocommit(database) != 0 else { return false }
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, "SELECT count(*) FROM sqlite_schema;", -1, &statement, nil) == SQLITE_OK,
                sqlite3_step(statement) == SQLITE_ROW
            else {
                markFailed(resultCode: sqlite3_extended_errcode(database))
                return false
            }
            if operationFailed {
                guard failuresAreTransient else { return false }
                operationFailed = false
            }
            return true
        }
    }

    /// Call inside `withLock`. Runs `body` in one `BEGIN IMMEDIATE` transaction. A transaction that cannot begin runs
    /// no body. A body that returns false, or a commit that fails, rolls the transaction back (`rollBack`). A failed
    /// begin or commit is recorded with its extended code. Returns true only after a commit.
    public func immediateTransaction(_ body: () -> Bool) -> Bool {
        let began = sqlite3_exec(database, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK
        guard requireOperationalRecordingSQLiteError(began) else { return false }
        guard body(),
            requireOperationalRecordingSQLiteError(sqlite3_exec(database, "COMMIT;", nil, nil, nil) == SQLITE_OK)
        else {
            rollBack()
            return false
        }
        return true
    }

    /// Call inside `withLock`. Runs `body` in one deferred transaction, so every read in `body` sees the file as one
    /// snapshot, also when another connection commits between two statements. The transaction takes no write lock. A
    /// transaction that cannot begin runs no body. The result is nil when `body` returns nil, when the transaction
    /// cannot begin, when it cannot end, and when SQLite ended it by itself after a failed statement: such a result
    /// could mix snapshots, and the body recorded the failure already. A failed begin or commit is recorded with its
    /// extended code. A body that returns nil ends the transaction with `rollBack`. A body that starts inside an open
    /// transaction runs in that transaction, which is its snapshot already, and leaves it open.
    public func readTransaction<Result>(_ body: () -> Result?) -> Result? {
        guard sqlite3_get_autocommit(database) != 0 else { return body() }
        let began = sqlite3_exec(database, "BEGIN;", nil, nil, nil) == SQLITE_OK
        guard requireOperationalRecordingSQLiteError(began) else { return nil }
        let result = body()
        // An I/O or memory error in a statement makes SQLite end the whole transaction, a read included. A commit then
        // fails with a lasting error that hides the transient one, so the transaction is left as it is.
        // The body already recorded its failure. A result that follows the end of the transaction would mix snapshots.
        if sqlite3_get_autocommit(database) != 0 { return nil }
        guard result != nil else {
            rollBack()
            return nil
        }
        guard requireOperationalRecordingSQLiteError(sqlite3_exec(database, "COMMIT;", nil, nil, nil) == SQLITE_OK)
        else {
            rollBack()
            return nil
        }
        return result
    }

    public func close() {
        withLock {
            guard database != nil else { return }
            if optimizesOnClose { sqlite3_exec(database, "PRAGMA optimize;", nil, nil, nil) }
            sqlite3_close(database)
            database = nil
        }
    }
}
