import Foundation
import SQLite3

/// Runs `sql` on its own connection to the database at `url`.
public func sqliteExecute(_ sql: String, at url: URL) throws {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    guard sqlite3_open(url.path, &handle) == SQLITE_OK, sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
        throw SQLiteExecuteError(message: String(cString: sqlite3_errmsg(handle)))
    }
}

public struct SQLiteExecuteError: Error {
    public let message: String
}
