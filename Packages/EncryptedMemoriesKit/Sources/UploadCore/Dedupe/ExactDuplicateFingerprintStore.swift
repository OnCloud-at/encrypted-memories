import Foundation
import PhotosCore
import SQLite3

/// Disposable photo details for the display filter. These values never authorize a merge or a backup.
public final class ExactDuplicateFingerprintStore: @unchecked Sendable {
    public static let databaseFileName = "duplicate-fingerprints-v1.sqlite"

    public struct Scope: Codable, Equatable, Sendable {
        public let accountID: String
        public let volumeID: String
        public let hashKeyEpoch: String

        public init(accountID: String, volumeID: String, hashKeyEpoch: String) {
            self.accountID = accountID
            self.volumeID = volumeID
            self.hashKeyEpoch = hashKeyEpoch
        }
    }

    /// A persisted context captured before the SDK read. Events revoke it before advancing the content index.
    public struct Snapshot: Codable, Equatable, Sendable {
        public let scope: Scope
        public let eventID: String
        let generation: String
    }

    /// The saved details of one photo and the file size that its node stated, if a read saved one.
    public struct Facts: Equatable, Sendable {
        public let fingerprint: ExactDuplicateFingerprint
        public let byteSize: Int64?

        public init(fingerprint: ExactDuplicateFingerprint, byteSize: Int64? = nil) {
            self.fingerprint = fingerprint
            self.byteSize = byteSize
        }
    }

    private let connection: SQLiteStoreConnection

    /// The caller supplies its existing, canonical cache directory. Admission failures leave the cache unavailable.
    public init?(url: URL, cacheDirectory: URL, policy: LibraryDatabasePolicy = .conservative) {
        // Recovery may replace this cache, but must never open an authoritative store or follow a file symlink.
        guard url.isFileURL, url.lastPathComponent == Self.databaseFileName,
            Self.admitsPath(url, cacheDirectory: cacheDirectory)
        else { return nil }
        let schema = """
            CREATE TABLE fingerprint_context(id INTEGER PRIMARY KEY CHECK(id=1), payload BLOB NOT NULL);
            CREATE TABLE fingerprint(link_id TEXT PRIMARY KEY, payload BLOB NOT NULL);
            """
        // Version 2: capture times of version 1 came from an SDK that shifted them by the device's UTC offset.
        let version = SQLiteUserVersion(version: 2)
        guard
            let db = SQLiteStoreSchemaGate.openRebuildableStore(
                at: url.standardized, schemaSQL: schema, policy: policy,
                verifyVersion: version.verify, stampVersion: version.stamp
            )
        else { return nil }
        connection = SQLiteStoreConnection(database: db, optimizesOnClose: false)
    }

    static func admitsPath(
        _ url: URL, cacheDirectory: URL,
        resourceValues: (URL, Set<URLResourceKey>) throws -> URLResourceValues = { try $0.resourceValues(forKeys: $1) }
    ) -> Bool {
        guard url.isFileURL, cacheDirectory.isFileURL else { return false }
        let file = URL(fileURLWithPath: url.standardized.path)
        let parent = file.deletingLastPathComponent()
        let expected = cacheDirectory.standardized
        let realParent = parent.resolvingSymlinksInPath()
        guard parent.path == realParent.path, realParent.path == expected.path else { return false }
        do {
            let values = try resourceValues(parent, [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { return false }
            // A directory listing proves a new leaf is absent; a failed resource read never proves absence.
            let children = try FileManager.default.contentsOfDirectory(atPath: parent.path)
            // Treat case variants as occupied on every volume before checking the leaf.
            if children.contains(where: { $0.caseInsensitiveCompare(file.lastPathComponent) == .orderedSame }) {
                let leaf = try resourceValues(file, [.isSymbolicLinkKey])
                guard leaf.isSymbolicLink == false else { return false }
            }
            return true
        } catch {
            return false
        }
    }

    deinit { close() }

    public func close() { connection.close() }

    /// A discontinuity discards all saved details. An unchanged cursor preserves the persisted generation.
    /// Event IDs are opaque. The caller must order cursors before calling prepare or advance; this store cannot.
    public func prepare(scope: Scope, eventID: String) -> Snapshot? {
        guard !scope.accountID.isEmpty, !scope.volumeID.isEmpty, !scope.hashKeyEpoch.isEmpty, !eventID.isEmpty else {
            return nil
        }
        return transaction { db in
            switch self.context(db) {
            // A context that cannot be read is not absent: discarding would lose details that a later launch reads.
            case .unknown: return nil
            case .found(let current) where current.scope == scope && current.eventID == eventID: return current
            case .found, .absent: break
            }
            let next = Snapshot(scope: scope, eventID: eventID, generation: UUID().uuidString)
            guard self.execute(db, "DELETE FROM fingerprint;"), self.writeContext(next, db: db) else { return nil }
            return next
        }
    }

    /// Invalidate before the content index commits its new cursor. A failed advance cannot grant a new snapshot.
    public func advance(
        from snapshot: Snapshot, to eventID: String, invalidating linkIDs: Set<String>
    ) -> Snapshot? {
        guard !eventID.isEmpty else { return nil }
        return transaction { db in
            guard case .found(snapshot) = self.context(db) else { return nil }
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            for linkID in linkIDs {
                guard self.prepare(db, "DELETE FROM fingerprint WHERE link_id=?;", reusing: &statement),
                    self.execute(statement, text: linkID)
                else { return nil }
            }
            let next = Snapshot(scope: snapshot.scope, eventID: eventID, generation: UUID().uuidString)
            guard self.writeContext(next, db: db) else { return nil }
            return next
        }
    }

    @discardableResult
    public func store(
        _ fingerprints: [PhotoUID: ExactDuplicateFingerprint], byteSizes: [PhotoUID: Int64] = [:],
        for snapshot: Snapshot
    ) -> Bool {
        var rows: [(String, Data)] = []
        for (uid, fingerprint) in fingerprints {
            guard uid.volumeID == snapshot.scope.volumeID,
                let saved = SavedFingerprint(fingerprint, uid: uid, byteSize: byteSizes[uid]),
                let data = try? JSONEncoder().encode(saved)
            else { return false }
            rows.append((uid.nodeID, data))
        }
        return transaction { db -> Bool? in
            guard case .found(snapshot) = self.context(db) else { return nil }
            for (linkID, data) in rows {
                guard self.execute(db, "INSERT OR REPLACE INTO fingerprint VALUES(?,?);", text: linkID, data: data)
                else {
                    return nil
                }
            }
            return true
        } ?? false
    }

    /// The saved facts of each photo in `uids` of the snapshot's volume, in one read.
    /// - `found`: the photos with a readable row. A photo without a row, with a row that does not decode, or of
    ///   another volume is left out, so the caller reads that node again and a new save replaces the row.
    /// - `absent`: the saved facts belong to another snapshot, or no snapshot is saved; none of them applies.
    /// - `unknown`: the context or a row could not be read; nothing is known about the saved facts.
    public func facts(ofLinks uids: [PhotoUID], in snapshot: Snapshot) -> StoreLookup<[PhotoUID: Facts]> {
        let read = transaction(writing: false) { db -> StoreLookup<[PhotoUID: Facts]>? in
            switch self.context(db) {
            case .unknown: return nil
            case .absent: return .absent
            case .found(let current) where current != snapshot: return .absent
            case .found: break
            }
            var result: [PhotoUID: Facts] = [:]
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            for uid in uids where uid.volumeID == snapshot.scope.volumeID {
                guard self.prepare(db, "SELECT payload FROM fingerprint WHERE link_id=?;", reusing: &statement)
                else { return nil }
                guard let data = self.read(statement, text: uid.nodeID) else {
                    // No row is no saved fact; a failed step marked the connection and makes the read unknown.
                    if self.connection.operationFailed { return nil }
                    continue
                }
                do {
                    let row = try JSONDecoder().decode(SavedFingerprint.self, from: data)
                    result[uid] = Facts(fingerprint: row.fingerprint(for: uid), byteSize: row.byteSize)
                } catch {
                    continue
                }
            }
            return .found(result)
        }
        guard let read else { return .unknown }
        return read
    }

    /// The details of every member of each group in `groups` whose members all have current details, in one read.
    /// A group with a missing, corrupt, foreign or stale member is left out whole, so it keeps the ranking path.
    public func fingerprints(
        ofGroups groups: [ExactDuplicateGroup], in snapshot: Snapshot
    ) -> [PhotoUID: ExactDuplicateFingerprint] {
        transaction(writing: false) { db in
            guard case .found(snapshot) = self.context(db) else { return nil }
            var result: [PhotoUID: ExactDuplicateFingerprint] = [:]
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            for group in groups
            where group.hashKeyEpoch == snapshot.scope.hashKeyEpoch
                && group.members.allSatisfy({ $0.volumeID == snapshot.scope.volumeID })
            {
                var saved: [PhotoUID: ExactDuplicateFingerprint] = [:]
                for uid in group.members {
                    let select = "SELECT payload FROM fingerprint WHERE link_id=?;"
                    guard self.prepare(db, select, reusing: &statement),
                        let data = self.read(statement, text: uid.nodeID),
                        let row = try? JSONDecoder().decode(SavedFingerprint.self, from: data)
                    else { break }
                    saved[uid] = row.fingerprint(for: uid)
                }
                if saved.count == group.members.count { result.merge(saved) { first, _ in first } }
            }
            return result
        } ?? [:]
    }

    private func transaction<Result>(writing: Bool = true, _ body: (OpaquePointer) -> Result?) -> Result? {
        connection.withLock {
            guard let db = connection.database, !connection.operationFailed,
                execute(db, writing ? "BEGIN IMMEDIATE;" : "BEGIN;")
            else { return nil }
            var committed = false
            defer { if !committed { sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) } }
            guard let result = body(db), execute(db, "COMMIT;") else { return nil }
            committed = true
            return result
        }
    }

    private enum Context {
        case found(Snapshot)
        /// No row, or a row that was read and does not decode: the next prepare starts a new snapshot.
        case absent
        /// The read failed. Nothing may treat it as absent.
        case unknown
    }

    private func context(_ db: OpaquePointer) -> Context {
        guard let data = read(db, "SELECT payload FROM fingerprint_context WHERE id=1;") else {
            return connection.operationFailed ? .unknown : .absent
        }
        guard let current = try? JSONDecoder().decode(Snapshot.self, from: data),
            UUID(uuidString: current.generation) != nil
        else { return .absent }
        return .found(current)
    }

    private func writeContext(_ snapshot: Snapshot, db: OpaquePointer) -> Bool {
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        return execute(db, "INSERT OR REPLACE INTO fingerprint_context VALUES(1,?);", data: data)
    }

    private func prepare(_ db: OpaquePointer, _ sql: String, reusing statement: inout OpaquePointer?) -> Bool {
        if statement != nil { return true }
        return connection.requireOperational(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
    }

    private func execute(_ db: OpaquePointer, _ sql: String, text: String? = nil, data: Data? = nil) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard prepare(db, sql, reusing: &statement) else { return false }
        return execute(statement, text: text, data: data)
    }

    private func execute(_ statement: OpaquePointer?, text: String?, data: Data? = nil) -> Bool {
        defer { sqlite3_reset(statement) }
        guard bind(statement, text: text, data: data), sqlite3_step(statement) == SQLITE_DONE else {
            connection.markFailed()
            return false
        }
        return true
    }

    private func read(_ db: OpaquePointer, _ sql: String) -> Data? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard prepare(db, sql, reusing: &statement) else { return nil }
        return read(statement, text: nil)
    }

    private func read(_ statement: OpaquePointer?, text: String?) -> Data? {
        defer { sqlite3_reset(statement) }
        guard bind(statement, text: text) else {
            connection.markFailed()
            return nil
        }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else {
            if step != SQLITE_DONE { connection.markFailed() }
            return nil
        }
        guard let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }

    private func bind(_ statement: OpaquePointer?, text: String?, data: Data? = nil) -> Bool {
        if let text, SQLiteBinding.text(statement, 1, text) != SQLITE_OK { return false }
        if let data { return SQLiteBinding.blob(statement, text == nil ? 1 : 2, data) == SQLITE_OK }
        return true
    }
}

/// Preserve the SDK's existing fingerprint values, including its node-only sentinel, without decoding attributes again.
private enum SavedFingerprint: Codable {
    case photo(Details)
    case nodeOnly

    init?(_ fingerprint: ExactDuplicateFingerprint, uid: PhotoUID, byteSize: Int64? = nil) {
        if fingerprint == .matchingOnly(uid) {
            self = .nodeOnly
        } else {
            let details = Details(fingerprint, byteSize: byteSize)
            guard details.fingerprint == fingerprint else { return nil }
            self = .photo(details)
        }
    }

    /// The file size that the node stated, if the read saved one.
    var byteSize: Int64? {
        if case .photo(let details) = self { return details.byteSize }
        return nil
    }

    func fingerprint(for uid: PhotoUID) -> ExactDuplicateFingerprint {
        switch self {
        case .nodeOnly: return .matchingOnly(uid)
        case .photo(let details): return details.fingerprint
        }
    }

    struct Details: Codable {
        let captureTime: Date?
        let latitude: Double?
        let longitude: Double?
        let device: String?
        let pixelWidth: Int?
        let pixelHeight: Int?
        let durationSeconds: Double?
        let mimeType: String?
        /// The file size that the node stated. Rows saved without it decode with nil and keep their bytes.
        let byteSize: Int64?

        init(_ value: ExactDuplicateFingerprint, byteSize: Int64? = nil) {
            captureTime = value.captureTime
            latitude = value.latitude
            longitude = value.longitude
            device = value.device
            pixelWidth = value.pixelWidth
            pixelHeight = value.pixelHeight
            durationSeconds = value.durationSeconds
            mimeType = value.mimeType
            self.byteSize = byteSize
        }

        var fingerprint: ExactDuplicateFingerprint {
            ExactDuplicateFingerprint(
                captureTime: captureTime, latitude: latitude, longitude: longitude, device: device,
                pixelWidth: pixelWidth, pixelHeight: pixelHeight, durationSeconds: durationSeconds, mimeType: mimeType)
        }
    }
}
