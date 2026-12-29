import CryptoKit
import Foundation
import SQLite3

// MARK: - Timeline ordering

/// Canonical chronological order. Valid encrypted subsecond times refine the listing's capture second.
/// Stable source identities break exact ties; missing evidence retains the volume/link fallback.
/// The timeline database keeps its original `(t, vol, node)` index. The separate order cache overlays evidence.
public enum TimelineOrder {
    public static func areInIncreasingOrder(_ a: PhotoItem, _ b: PhotoItem) -> Bool {
        let ka = a.timelineOrder?.validated(for: a.captureTime)
        let kb = b.timelineOrder?.validated(for: b.captureTime)
        let ta = (ka?.exactCaptureTime ?? a.captureTime).timeIntervalSince1970
        let tb = (kb?.exactCaptureTime ?? b.captureTime).timeIntervalSince1970
        if ta != tb { return ta < tb }
        let identity = compareUTF8(ka?.stableIdentity ?? "", kb?.stableIdentity ?? "")
        if identity != 0 { return identity < 0 }
        return areInBaseOrder(a, b)
    }

    static func areInBaseOrder(_ a: PhotoItem, _ b: PhotoItem) -> Bool {
        let ta = a.captureTime.timeIntervalSince1970
        let tb = b.captureTime.timeIntervalSince1970
        if ta != tb { return ta < tb }
        let vol = compareUTF8(a.uid.volumeID, b.uid.volumeID)
        if vol != 0 { return vol < 0 }
        return compareUTF8(a.uid.nodeID, b.uid.nodeID) < 0
    }

    /// Chronological input needs only an O(n) scan plus sorting of disordered capture-second groups.
    /// Refined evidence cannot move a photo into another second. Arbitrary input keeps the full-sort fallback.
    static func orderedByCaptureSecond(
        _ items: [PhotoItem], by precedes: (PhotoItem, PhotoItem) -> Bool,
        fullSort: () -> Void = {}
    ) -> [PhotoItem] {
        var result = items
        var start = 0
        while start < items.count {
            let second = floor(items[start].captureTime.timeIntervalSince1970)
            var end = start + 1
            var disordered = false
            while end < items.count, floor(items[end].captureTime.timeIntervalSince1970) == second {
                disordered = disordered || precedes(items[end], items[end - 1])
                end += 1
            }
            if end < items.count, floor(items[end].captureTime.timeIntervalSince1970) < second {
                fullSort()
                return items.sorted(by: precedes)
            }
            if disordered {
                result.replaceSubrange(start..<end, with: items[start..<end].sorted(by: precedes))
            }
            start = end
        }
        return result
    }

    /// Matches SQLite's BINARY TEXT collation, including non-ASCII source identifiers.
    private static func compareUTF8(_ a: String, _ b: String) -> Int {
        if a.utf8.lexicographicallyPrecedes(b.utf8) { return -1 }
        if b.utf8.lexicographicallyPrecedes(a.utf8) { return 1 }
        return 0
    }
}

// MARK: - Platform policy

/// SQLite tuning injected by the platform adapter - Core ships only a conservative cross-platform
/// default. macOS may raise mmap/cache generously; iOS/iPadOS must stay small: mmap I/O errors
/// surface as SIGBUS (not `SQLITE_IOERR`, see sqlite.org/mmap.html) and mapped pages count against
/// the jetsam budget, so the desktop numbers must never become Core defaults (same rule as
/// `GridTextureBudget`).
public struct LibraryDatabasePolicy: Sendable, Equatable {
    /// `PRAGMA mmap_size` in bytes. 0 disables memory-mapped I/O.
    public let mmapBytes: Int
    /// `PRAGMA cache_size` page-cache budget in KiB (applied as a negative pragma value).
    public let cacheSizeKiB: Int
    /// `PRAGMA busy_timeout` in milliseconds.
    public let busyTimeoutMs: Int
    /// Upper bound SQLite should keep for the WAL sidecar after checkpoints.
    public let journalSizeLimitBytes: Int
    /// Successful saves touching at least this many rows trigger a truncating WAL checkpoint.
    public let walCheckpointRowThreshold: Int

    public init(
        mmapBytes: Int,
        cacheSizeKiB: Int,
        busyTimeoutMs: Int,
        journalSizeLimitBytes: Int = 16 * 1024 * 1024,
        walCheckpointRowThreshold: Int = 10_000
    ) {
        self.mmapBytes = mmapBytes
        self.cacheSizeKiB = cacheSizeKiB
        self.busyTimeoutMs = busyTimeoutMs
        self.journalSizeLimitBytes = max(0, journalSizeLimitBytes)
        self.walCheckpointRowThreshold = max(0, walCheckpointRowThreshold)
    }

    /// Safe on the lowest supported iPhone/iPad class; platform adapters opt UP from here.
    public static let conservative = LibraryDatabasePolicy(mmapBytes: 0, cacheSizeKiB: 2_048, busyTimeoutMs: 3_000)
}

// MARK: - On-disk location

/// Path policy for the app-owned per-account library database:
/// `Application Support/EncryptedMemories/<uid>/library-v1.sqlite`. Application Support (not Caches -
/// iOS may purge Caches under storage pressure) with backup exclusion (the contents are
/// re-derivable from the server). The whole `<uid>` directory is account-scoped, so sign-out purge
/// removes the directory wholesale - any future side database added next to `library-v1.sqlite`
/// is automatically covered.
public enum LibraryDatabaseLocation {
    public static let databaseFileName = "library-v1.sqlite"

    public static func defaultBaseDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    public static func accountDirectory(uid: String, in base: URL = defaultBaseDirectory()) -> URL {
        base.appendingPathComponent("EncryptedMemories", isDirectory: true)
            .appendingPathComponent(uid, isDirectory: true)
    }

    public static func databaseURL(uid: String, in base: URL = defaultBaseDirectory()) -> URL {
        accountDirectory(uid: uid, in: base).appendingPathComponent(databaseFileName)
    }

    /// Creates the account directory and marks it backup-excluded (re-derivable server data).
    @discardableResult
    public static func prepareAccountDirectory(uid: String, in base: URL = defaultBaseDirectory()) -> URL {
        let directory = accountDirectory(uid: uid, in: base)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? DeviceFileWriting.excludeFromBackup(directory)
        return directory
    }

    /// The files of the account directory that a Drive scope recovery keeps. The account stays signed in, and only
    /// sign-out, account removal and the deletion of local data end what the person chose: the hidden On This Day
    /// memories stay, so a hidden photo never shows again. The seen record goes with the rest; at worst the unseen
    /// marker shows once more.
    public static let scopeRecoveryKeptFileNames: Set<String> = [OnThisDayHiddenSet.sealedFileName]

    /// Preserve user choices during recovery of the signed-in account. Sign-out uses the full purge below.
    package static func purgeScopeRecoveryAccountData(
        uid: String, in base: URL, keeping additional: Set<String> = []
    ) -> Bool {
        let directory = accountDirectory(uid: uid, in: base)
        let searches = SmartSearchLocalFiles.purgeDerivedData(in: directory)
        let remaining = purgeAccountData(
            uid: uid, in: base, keeping: scopeRecoveryKeptFileNames.union(additional).union(SmartSearchLocalFiles.roots)
        )
        return searches && remaining
    }

    /// Removes the per-account library directory (database, WAL sidecars, and anything a future feature parked next
    /// to them). Returns whether the directory existed and was removed. With `kept` file names, only the other entries
    /// of the directory are removed and the directory stays; it then returns whether no other entry is left. A
    /// directory that never existed has no other entry, so that is a success; an unreadable directory or an entry that
    /// stays (a busy file) is a failure that the caller must handle.
    @discardableResult
    public static func purgeAccountData(
        uid: String, in base: URL = defaultBaseDirectory(), keeping kept: Set<String> = []
    ) -> Bool {
        let directory = accountDirectory(uid: uid, in: base)
        let fileManager = FileManager.default
        guard !kept.isEmpty else {
            guard fileManager.fileExists(atPath: directory.path) else { return false }
            return (try? fileManager.removeItem(at: directory)) != nil
        }
        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return true
        } catch {
            return false
        }
        var removedAll = true
        for entry in entries where !kept.contains(entry.lastPathComponent) {
            if !LocalFileRemoval.removeIfPresent(entry, fileManager: fileManager) { removedAll = false }
        }
        return removedAll
    }
}

// MARK: - Save result

/// Structural outcome of persisting video durations learned from decrypted metadata.
public struct TimelineDurationUpdateResult: Sendable, Equatable {
    /// Rows actually written (unchanged, invalid, or unknown rows count as 0).
    public let updatedRows: Int
    /// False when the transaction failed and was rolled back.
    public let succeeded: Bool
}

/// Outcome of persisting authoritative link MIME types. Each successful row is durable evidence,
/// so an interrupted classification pass resumes with only the still-unknown links.
public struct TimelineMediaTypeEvidenceUpdateResult: Sendable, Equatable {
    public let changedRows: Int
    public let succeeded: Bool
}

/// Structural result of persisting timeline metadata.
public struct TimelineSaveResult: Sendable, Equatable {
    /// The incoming timeline's digest matched the persisted one - nothing was written.
    public let skippedUnchanged: Bool
    /// Refresh generation stamped on this save (unchanged when skipped).
    public let generation: Int
    /// Rows written by the upsert, excluding unchanged survivors. Zero when skipped.
    public let upsertedRows: Int
    /// Rows removed by the anti-join sweep because they vanished from this full enumeration.
    public let sweptRows: Int
    /// False when the transaction failed and was rolled back.
    public let succeeded: Bool
}

// MARK: - Store

public enum TimelineMetadataReadError: Error {
    case readFailed
}

/// A `store_meta` value as its reader gets it: the text, no text, or a read that failed.
public enum StoredMetaValue: Equatable, Sendable {
    case stored(String)
    case absent
    case unreadable

    var value: String? {
        guard case .stored(let value) = self else { return nil }
        return value
    }
}

/// App-owned SQLite timeline metadata store (schema v1). UI-free, SDK-free, platform-universal:
/// raw SQLite C API over `Foundation` + Core value types only, with platform tuning injected via
/// `LibraryDatabasePolicy`.
///
/// Schema rules:
/// - `photos` is the hot path and carries only what the timeline needs; feature data lives in
///   feature-owned tables (`photo_tags`, `burst_members`) - never serialized blobs.
/// - Timeline order is `(t, vol, node)` everywhere; `idx_photos_timeline` serves the ordered scan.
/// - Saves upsert only changed `photos` rows: a digest no-op short-circuit skips unchanged refreshes; a
///   changed refresh upserts only rows whose content actually differs and anti-joins the enumerated key
///   set to sweep vanished rows - never a full-table rewrite of `photos`. The tag and burst tables also
///   write only changed rows. Reading the enumeration (digest, key scratch set, guarded upsert per
///   photo) costs O(N) statements.
/// - `schema_info` versions each feature's tables explicitly; an unknown newer version fails
///   closed without modifying or deleting the last usable timeline.
///
/// Not `Sendable` by design: single-owner, held inside one actor (the app's SDK bridge).
public final class TimelineMetadataStore {
    private var db: OpaquePointer?
    private let policy: LibraryDatabasePolicy
    private let continuityRecoveryFallbackURL: URL

    /// Feature schema versions this build understands. Any mismatch preserves the store and rejects opening it.
    private static let supportedFeatureVersions: [String: Int] = [
        "timeline": 1,
        "photo_tags": 1,
        "burst_members": 1,
        "media_type_evidence": 1,
    ]

    private static let metaDigestKey = "timeline.digest"
    private static let metaGenerationKey = "timeline.generation"
    private static let metaValidationTokenKey = "timeline.validationToken"
    private static let metaContinuityPendingKey = "timeline.continuityPending"
    private static let metaValidationTokenStoredAtKey = "timeline.validationTokenStoredAt"
    private static let metaContinuityProbeKey = "timeline.continuityProbe"
    private static let metaMediaTypeEvidenceRevisionKey = "mediaTypeEvidence.revision"
    private static let metaRelatedVideoRuleKey = "timeline.relatedVideoRule"
    private static let metaEventDeltaQualificationKey = "timeline.eventDeltaQualification"
    private static let metaEventDeltaCadenceKey = "timeline.eventDeltaCadence"

    private enum ValidationTokenUpdate {
        case preserve
        case replace(String?)
    }

    /// Name of the connection-scoped TEMP scratch table that holds the current enumeration's keys
    /// for the incremental save's anti-join sweep (see `ensureIncomingKeyTable`).
    private static let incomingKeyTable = "save_incoming_keys"
    /// Scratch sets of the tag and burst rows a save wants, for the same kind of difference.
    private static let incomingTagTable = "save_incoming_tags"
    private static let incomingBurstTable = "save_incoming_bursts"

    /// Ordered timeline query used by the library load.
    private static let timelineLoadSQL =
        "SELECT vol, node, t, mime, live, relvid, dur FROM photos ORDER BY t, vol, node;"

    public init?(url: URL, policy: LibraryDatabasePolicy = .conservative) {
        let setupStart = Date()
        guard let handle = Self.openVerified(url: url, policy: policy) else { return nil }
        db = handle
        self.policy = policy
        continuityRecoveryFallbackURL = url.appendingPathExtension("continuity-pending")
        PhotoDiagnostics.shared.recordDBQuery(
            queryName: "library.sqlite.setup",
            durationMs: Date().timeIntervalSince(setupStart) * 1000,
            rowsReturned: 0
        )
    }

    deinit { close() }

    /// Runs `PRAGMA optimize` (cheap, recommended by SQLite on connection close) and closes.
    public func close() {
        guard db != nil else { return }
        sqlite3_exec(db, "PRAGMA optimize;", nil, nil, nil)
        sqlite3_close(db)
        db = nil
    }

    // MARK: Open / schema

    private static func openVerified(url: URL, policy: LibraryDatabasePolicy) -> OpaquePointer? {
        // Preserve the last usable timeline on every open or schema failure. A remote refresh may
        // rebuild a new versioned store, but a transient filesystem error must never delete offline state.
        openOnce(url: url, policy: policy)
    }

    private static func openOnce(url: URL, policy: LibraryDatabasePolicy) -> OpaquePointer? {
        // `w` and `h` stay in the table for databases that an earlier build filled; this build neither reads
        // nor writes them.
        let schema = """
            CREATE TABLE IF NOT EXISTS schema_info(feature TEXT PRIMARY KEY, version INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS photos(
              vol TEXT NOT NULL,
              node TEXT NOT NULL,
              t REAL NOT NULL,
              mime TEXT NOT NULL DEFAULT 'image/jpeg',
              live INTEGER NOT NULL DEFAULT 0,
              relvid TEXT,
              w INTEGER,
              h INTEGER,
              dur REAL,
              PRIMARY KEY (vol, node)
            );
            CREATE INDEX IF NOT EXISTS idx_photos_timeline ON photos(t, vol, node);
            CREATE TABLE IF NOT EXISTS photo_tags(
              vol TEXT NOT NULL,
              node TEXT NOT NULL,
              tag INTEGER NOT NULL,
              PRIMARY KEY (tag, vol, node)
            );
            CREATE TABLE IF NOT EXISTS burst_members(
              anchor_vol TEXT NOT NULL,
              anchor_node TEXT NOT NULL,
              member_node TEXT NOT NULL,
              seq INTEGER NOT NULL,
              PRIMARY KEY (anchor_vol, anchor_node, seq)
            );
            CREATE TABLE IF NOT EXISTS media_type_evidence(
              vol TEXT NOT NULL,
              node TEXT NOT NULL,
              mime TEXT NOT NULL,
              PRIMARY KEY (vol, node)
            );
            CREATE TABLE IF NOT EXISTS store_meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            """

        return SQLiteStoreSchemaGate.openCurrentStore(
            at: url,
            schemaSQL: schema,
            policy: policy,
            verifyVersion: verifyFeatureVersions,
            stampVersion: stampFeatureVersions
        )
    }

    /// Existing feature rows must exactly match this build. Missing or unknown markers fail closed.
    private static func verifyFeatureVersions(_ handle: OpaquePointer?) -> Bool {
        var onDisk: [String: Int] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT feature, version FROM schema_info;", -1, &stmt, nil) == SQLITE_OK
        else {
            return false
        }
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            if let feature = sqlite3_column_text(stmt, 0) {
                onDisk[String(cString: feature)] = Int(sqlite3_column_int(stmt, 1))
            }
            result = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        return result == SQLITE_DONE && onDisk == supportedFeatureVersions
    }

    private static func stampFeatureVersions(_ handle: OpaquePointer?) -> Bool {
        var upsert: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                handle,
                "INSERT INTO schema_info(feature, version) VALUES(?, ?) ON CONFLICT(feature) DO UPDATE SET version=excluded.version;",
                -1, &upsert, nil
            ) == SQLITE_OK
        else { return false }
        defer { sqlite3_finalize(upsert) }
        for (feature, version) in supportedFeatureVersions {
            sqlite3_reset(upsert)
            sqlite3_bind_int(upsert, 2, Int32(version))
            guard SQLiteBinding.bindText(upsert, 1, feature), sqlite3_step(upsert) == SQLITE_DONE else {
                return false
            }
        }
        return true
    }

    // MARK: Load

    /// Cheap indexed count for the library sync support snapshot.
    public func count() -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM photos;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    /// The stored photos with the moment within the second that `order` has published, as the timeline shows them.
    /// Throws when `load()` throws.
    public func loadWithMoments(from order: TimelineOrderMetadataStore?) throws -> [PhotoItem] {
        let items = try load()
        return order?.enrich(items) ?? items
    }

    /// Ordered timeline load. The hot path is one indexed scan of `photos`; tags and burst
    /// membership are reconstructed from their feature tables with one full pass each (dictionary
    /// join in memory - no per-row queries, no blob decoding).
    /// Throws when photos, tags, or series cannot prepare, finish, or decode every selected identity.
    public func load() throws -> [PhotoItem] {
        try PhotoPerformanceSignposts.database.interval("db.load") {
            try loadInstrumented()
        }
    }

    /// Pairs only a successfully read complete timeline inventory with its existing validation token.
    /// A complete empty inventory without a token remains an absent cache.
    public func cachedTimelineSnapshot() throws -> CachedTimelineSnapshot? {
        let items = try load()
        let token = validationToken()
        guard !items.isEmpty || token != nil else { return nil }
        let sections =
            items.isEmpty
            ? []
            : [TimelineSection(id: "all", date: items.first?.captureTime ?? .distantPast, title: "", items: items)]
        return CachedTimelineSnapshot(sections: sections, validationToken: token)
    }

    private func loadInstrumented() throws -> [PhotoItem] {
        let start = Date()
        let tags = try loadTags()
        let bursts = try loadBurstMembers()

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, Self.timelineLoadSQL, -1, &stmt, nil) == SQLITE_OK else {
            throw TimelineMetadataReadError.readFailed
        }
        defer { sqlite3_finalize(stmt) }

        var items: [PhotoItem] = []
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            guard let volC = sqlite3_column_text(stmt, 0), let nodeC = sqlite3_column_text(stmt, 1) else {
                throw TimelineMetadataReadError.readFailed
            }
            let uid = PhotoUID(volumeID: String(cString: volC), nodeID: String(cString: nodeC))
            let mime = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "image/jpeg"
            let relvid = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
            let dur = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)
            items.append(
                PhotoItem(
                    uid: uid,
                    captureTime: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                    mediaType: mime,
                    isLivePhoto: sqlite3_column_int(stmt, 4) != 0,
                    isLoopingLivePhoto: sqlite3_column_int(stmt, 4) == 2,
                    relatedVideoID: relvid,
                    durationSeconds: dur,
                    tags: tags[uid] ?? [],
                    burstMemberIDs: bursts[uid] ?? []
                ))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw TimelineMetadataReadError.readFailed }
        PhotoDiagnostics.shared.recordDBQuery(
            queryName: "timeline.load.orderedByTimelineIndex",
            durationMs: Date().timeIntervalSince(start) * 1000,
            rowsReturned: items.count
        )
        return items
    }

    private func loadTags() throws -> [PhotoUID: Set<PhotoTag>] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT vol, node, tag FROM photo_tags;", -1, &stmt, nil) == SQLITE_OK else {
            throw TimelineMetadataReadError.readFailed
        }
        defer { sqlite3_finalize(stmt) }
        var result: [PhotoUID: Set<PhotoTag>] = [:]
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            guard let volC = sqlite3_column_text(stmt, 0), let nodeC = sqlite3_column_text(stmt, 1) else {
                throw TimelineMetadataReadError.readFailed
            }
            guard sqlite3_column_type(stmt, 2) == SQLITE_INTEGER,
                let tag = PhotoTag(rawValue: Int(sqlite3_column_int64(stmt, 2)))
            else {
                throw TimelineMetadataReadError.readFailed
            }
            result[PhotoUID(volumeID: String(cString: volC), nodeID: String(cString: nodeC)), default: []].insert(tag)
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw TimelineMetadataReadError.readFailed }
        return result
    }

    private func loadBurstMembers() throws -> [PhotoUID: [String]] {
        var stmt: OpaquePointer?
        let sql =
            "SELECT anchor_vol, anchor_node, member_node FROM burst_members ORDER BY anchor_vol, anchor_node, seq;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw TimelineMetadataReadError.readFailed
        }
        defer { sqlite3_finalize(stmt) }
        var result: [PhotoUID: [String]] = [:]
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            guard let volC = sqlite3_column_text(stmt, 0), let nodeC = sqlite3_column_text(stmt, 1),
                let memberC = sqlite3_column_text(stmt, 2)
            else { throw TimelineMetadataReadError.readFailed }
            result[PhotoUID(volumeID: String(cString: volC), nodeID: String(cString: nodeC)), default: []]
                .append(String(cString: memberC))
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { throw TimelineMetadataReadError.readFailed }
        return result
    }

    #if DEBUG
        private(set) var fullSaveSortCount = 0
    #endif

    // MARK: Save

    /// Saves a full enumeration with digest no-op detection and changed-row upserts.
    ///
    /// An anti-join removes vanished keys. The `w` and `h` columns are not written, so a value that an
    /// earlier build stored there stays unchanged.
    @discardableResult
    public func save(_ items: [PhotoItem]) -> TimelineSaveResult {
        PhotoPerformanceSignposts.database.interval("db.save") {
            saveInstrumented(items, validationTokenUpdate: .preserve)
        }
    }

    /// Saves a full enumeration together with the opaque server revision that bracketed it. Passing
    /// `nil` explicitly invalidates fast-launch validation. Unlike `save(_:)`, this overload also updates
    /// the token when the timeline digest is unchanged, without advancing the content generation.
    @discardableResult
    public func save(
        _ items: [PhotoItem], validationToken: String?, completesContinuityRecovery: Bool = false
    ) -> TimelineSaveResult {
        PhotoPerformanceSignposts.database.interval("db.save") {
            let result = saveInstrumented(
                items, validationTokenUpdate: .replace(validationToken),
                completesContinuityRecovery: completesContinuityRecovery)
            if result.succeeded, completesContinuityRecovery, let validationToken, !validationToken.isEmpty {
                // A failed removal leaves the marker in place for another proof.
                Self.removeRecoveryMarker(at: continuityRecoveryFallbackURL)
            }
            return result
        }
    }

    /// Server revision paired with the persisted timeline, or nil when the last enumeration could not be
    /// proven stable. Reading this is O(1) and does not touch timeline rows.
    public func validationToken() -> String? {
        validationTokenState().value
    }

    public func validationTokenState() -> StoredMetaValue {
        metaRead(Self.metaValidationTokenKey)
    }

    public func continuityRecoveryState() -> StoredMetaValue {
        let stored = metaRead(Self.metaContinuityPendingKey)
        guard stored == .absent else { return stored }
        return Self.recoveryMarker(at: continuityRecoveryFallbackURL)
    }

    public static func recoveryMarker(at url: URL) -> StoredMetaValue {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            switch attributes[.type] as? FileAttributeType {
            case .typeRegular: return .stored("1")
            case .typeDirectory: return .absent
            default: return .unreadable
            }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return .absent
        } catch {
            return .unreadable
        }
    }

    public static func removeRecoveryMarker(at url: URL) {
        guard recoveryMarker(at: url) == .stored("1") else { return }
        url.withUnsafeFileSystemRepresentation { path in
            if let path { _ = unlink(path) }
        }
    }

    public func continuityProbeState() -> StoredMetaValue {
        metaRead(Self.metaContinuityProbeKey)
    }

    public func setContinuityProbePending(_ pending: Bool) -> Bool {
        pending ? writeMeta(Self.metaContinuityProbeKey, "1") : deleteMeta(Self.metaContinuityProbeKey)
    }

    @discardableResult
    public func markContinuityRecoveryPending() -> Bool {
        if writeMeta(Self.metaContinuityPendingKey, "1") { return true }
        // Preserve the need for proof if the database cannot take the marker write.
        do {
            try Data().write(to: continuityRecoveryFallbackURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Nil for stores written before cursor timing was recorded, or when no cursor is stored.
    public func validationTokenStoredAt() -> Date? {
        guard validationToken() != nil,
            let value = readMeta(Self.metaValidationTokenStoredAtKey).flatMap(Double.init), value.isFinite
        else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    @discardableResult
    private func saveInstrumented(
        _ items: [PhotoItem],
        validationTokenUpdate: ValidationTokenUpdate,
        completesContinuityRecovery: Bool = false
    ) -> TimelineSaveResult {
        let start = Date()
        // Canonical order: identical input sets digest identically regardless of arrival order,
        // and rows persist in exactly the order load() returns them. The enumeration feeding save
        // is normally already in timeline order, so an O(n) precheck skips a redundant full sort.
        let ordered = TimelineOrder.orderedByCaptureSecond(items, by: TimelineOrder.areInBaseOrder) {
            #if DEBUG
                fullSaveSortCount += 1
            #endif
        }
        let digest = Self.timelineDigest(of: ordered)
        // A generation that cannot be read is no proof that none is stored: the save must not start again from 1.
        guard let generation = metaInt(Self.metaGenerationKey) else {
            return TimelineSaveResult(
                skippedUnchanged: false, generation: 0, upsertedRows: 0, sweptRows: 0, succeeded: false
            )
        }

        if digest == readMeta(Self.metaDigestKey) {
            let tokenWriteSucceeded: Bool
            switch validationTokenUpdate {
            case .preserve:
                tokenWriteSucceeded = true
            case .replace:
                tokenWriteSucceeded = SQLiteTransaction.immediate(db) {
                    applyValidationTokenUpdate(
                        validationTokenUpdate, completesContinuityRecovery: completesContinuityRecovery)
                }
            }
            PhotoDiagnostics.shared.recordDBQuery(
                queryName: tokenWriteSucceeded
                    ? "timeline.save.skippedUnchanged"
                    : "timeline.save.validationTokenUpdateFailed",
                durationMs: Date().timeIntervalSince(start) * 1000,
                rowsReturned: 0
            )
            return TimelineSaveResult(
                skippedUnchanged: true,
                generation: generation,
                upsertedRows: 0,
                sweptRows: 0,
                succeeded: tokenWriteSucceeded
            )
        }

        let newGeneration = generation + 1
        // The anti-join sweep reads from a connection-scoped scratch key set; make sure it exists
        // before opening the write transaction (its DDL lives in the TEMP store, off the WAL).
        guard ensureIncomingKeyTable() else {
            return TimelineSaveResult(
                skippedUnchanged: false, generation: generation, upsertedRows: 0, sweptRows: 0, succeeded: false
            )
        }

        var upserted = 0
        var swept = 0
        // Only a transaction that began and then failed records the rolled-back save.
        var began = false
        let committed = SQLiteTransaction.immediate(db) {
            began = true
            // Record every incoming key, then upsert only the rows whose persisted content actually
            // changed (unchanged rows write nothing - no page churn, no WAL frames).
            guard sqlite3_exec(db, "DELETE FROM \(Self.incomingKeyTable);", nil, nil, nil) == SQLITE_OK,
                upsertChangedPhotos(ordered, upserted: &upserted)
            else { return false }
            // Sweep: delete exactly the rows this full enumeration no longer contains (an anti-join
            // against the recorded key set), instead of rewriting every surviving row per refresh.
            guard
                sqlite3_exec(
                    db,
                    "DELETE FROM photos WHERE NOT EXISTS "
                        + "(SELECT 1 FROM \(Self.incomingKeyTable) k WHERE k.vol = photos.vol AND k.node = photos.node);",
                    nil, nil, nil
                ) == SQLITE_OK
            else { return false }
            swept = Int(sqlite3_changes(db))
            guard syncTags(ordered), syncBurstMembers(ordered) else { return false }
            guard writeMeta(Self.metaDigestKey, digest),
                writeMeta(Self.metaGenerationKey, String(newGeneration)),
                applyValidationTokenUpdate(
                    validationTokenUpdate, completesContinuityRecovery: completesContinuityRecovery)
            else { return false }
            return true
        }

        guard committed else {
            if began {
                PhotoDiagnostics.shared.recordDBQuery(
                    queryName: "timeline.save.failedRolledBack",
                    durationMs: Date().timeIntervalSince(start) * 1000,
                    rowsReturned: 0
                )
            }
            return TimelineSaveResult(
                skippedUnchanged: false, generation: generation, upsertedRows: 0, sweptRows: 0, succeeded: false
            )
        }

        PhotoDiagnostics.shared.recordDBQuery(
            queryName: "timeline.save.incrementalUpsert",
            durationMs: Date().timeIntervalSince(start) * 1000,
            rowsReturned: upserted
        )
        checkpointWALIfNeeded(rowWrites: upserted + swept)
        return TimelineSaveResult(
            skippedUnchanged: false, generation: newGeneration, upsertedRows: upserted, sweptRows: swept,
            succeeded: true
        )
    }

    private func checkpointWALIfNeeded(rowWrites: Int) {
        guard policy.walCheckpointRowThreshold > 0,
            rowWrites >= policy.walCheckpointRowThreshold
        else { return }
        let start = Date()
        let ok = sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK
        PhotoDiagnostics.shared.recordDBQuery(
            queryName: ok ? "timeline.save.walCheckpoint" : "timeline.save.walCheckpointFailed",
            durationMs: Date().timeIntervalSince(start) * 1000,
            rowsReturned: rowWrites
        )
    }

    private func applyValidationTokenUpdate(_ update: ValidationTokenUpdate, completesContinuityRecovery: Bool) -> Bool
    {
        switch update {
        case .preserve:
            return true
        case .replace(let token):
            guard writeValidationToken(token) else { return false }
            if completesContinuityRecovery, let token, !token.isEmpty {
                return deleteMeta(Self.metaContinuityPendingKey)
            }
            return true
        }
    }

    private func writeValidationToken(_ token: String?) -> Bool {
        guard let token, !token.isEmpty else {
            return deleteMeta(Self.metaValidationTokenKey) && deleteMeta(Self.metaValidationTokenStoredAtKey)
        }
        // Revalidating an unchanged cursor does not make that stored cursor younger. A stored cursor that cannot be
        // read is no proof that it changed, so its time stays, too.
        let stored = metaRead(Self.metaValidationTokenKey)
        let unchanged = stored == .stored(token) || stored == .unreadable
        guard writeMeta(Self.metaValidationTokenKey, token) else { return false }
        if unchanged { return true }
        return writeMeta(Self.metaValidationTokenStoredAtKey, String(Date().timeIntervalSince1970))
    }

    /// Incremental upsert of the ordered enumeration. Two things happen per row: the `(vol, node)`
    /// key is recorded in the scratch set (for the anti-join sweep), and the row is upserted with a
    /// NULL-safe `IS NOT` change guard so a row whose persisted fields are unchanged writes nothing
    /// at all. `upserted` accumulates `sqlite3_changes` (0 for an unchanged row, 1 for an insert or
    /// a real update), so it reports rows *actually written*, not rows visited. `w`/`h` are never
    /// referenced, so a refresh leaves a value that an earlier build stored there. A nil enumerated duration likewise
    /// preserves a duration learned later from decrypted metadata; a real non-nil source value remains
    /// authoritative.
    private func upsertChangedPhotos(_ items: [PhotoItem], upserted: inout Int) -> Bool {
        var keyStmt: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                db, "INSERT OR IGNORE INTO \(Self.incomingKeyTable)(vol, node) VALUES(?, ?);", -1, &keyStmt, nil
            ) == SQLITE_OK
        else { return false }
        defer { sqlite3_finalize(keyStmt) }

        var stmt: OpaquePointer?
        let sql = """
            INSERT INTO photos(vol, node, t, mime, live, relvid, dur) VALUES(?,?,?,?,?,?,?)
            ON CONFLICT(vol, node) DO UPDATE SET
              t=excluded.t, mime=excluded.mime, live=excluded.live, relvid=excluded.relvid,
              dur=COALESCE(excluded.dur, photos.dur)
            WHERE t IS NOT excluded.t OR mime IS NOT excluded.mime OR live IS NOT excluded.live
               OR relvid IS NOT excluded.relvid
               OR (excluded.dur IS NOT NULL AND photos.dur IS NOT excluded.dur);
            """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        for item in items {
            sqlite3_reset(keyStmt)
            // A key missing from the scratch set would make the sweep delete its photo, so it fails the save.
            guard SQLiteBinding.bindText(keyStmt, 1, item.uid.volumeID),
                SQLiteBinding.bindText(keyStmt, 2, item.uid.nodeID),
                sqlite3_step(keyStmt) == SQLITE_DONE
            else { return false }

            sqlite3_reset(stmt)
            sqlite3_bind_double(stmt, 3, item.captureTime.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 5, item.isLoopingLivePhoto ? 2 : (item.isLivePhoto ? 1 : 0))
            if let dur = item.durationSeconds { sqlite3_bind_double(stmt, 7, dur) } else { sqlite3_bind_null(stmt, 7) }
            guard SQLiteBinding.bindText(stmt, 1, item.uid.volumeID), SQLiteBinding.bindText(stmt, 2, item.uid.nodeID),
                SQLiteBinding.bindText(stmt, 4, item.mediaType), SQLiteBinding.bindText(stmt, 6, item.relatedVideoID),
                sqlite3_step(stmt) == SQLITE_DONE
            else { return false }
            upserted += Int(sqlite3_changes(db))
        }
        return true
    }

    /// Creates the connection-scoped scratch tables of a save. `save_incoming_keys` holds the current
    /// enumeration's `(vol, node)` keys for the anti-join sweep of `photos`; duplicate keys in one enumeration
    /// are a harmless no-op there (`INSERT OR IGNORE`). `save_incoming_tags` and `save_incoming_bursts` hold the
    /// tag and burst rows the save wants, for the difference that `syncTags` and `syncBurstMembers` apply; a
    /// repeated key there fails the save. All three live in SQLite's TEMP store, so filling them never appends
    /// to the durable WAL; `WITHOUT ROWID` + the composite PK give the anti-joins a covering index.
    private func ensureIncomingKeyTable() -> Bool {
        sqlite3_exec(
            db,
            "CREATE TEMP TABLE IF NOT EXISTS \(Self.incomingKeyTable)"
                + "(vol TEXT NOT NULL, node TEXT NOT NULL, PRIMARY KEY(vol, node)) WITHOUT ROWID;"
                + "CREATE TEMP TABLE IF NOT EXISTS \(Self.incomingTagTable)"
                + "(vol TEXT NOT NULL, node TEXT NOT NULL, tag INTEGER NOT NULL, PRIMARY KEY(tag, vol, node)) "
                + "WITHOUT ROWID;"
                + "CREATE TEMP TABLE IF NOT EXISTS \(Self.incomingBurstTable)"
                + "(anchor_vol TEXT NOT NULL, anchor_node TEXT NOT NULL, seq INTEGER NOT NULL, "
                + "member_node TEXT NOT NULL, PRIMARY KEY(anchor_vol, anchor_node, seq)) WITHOUT ROWID;",
            nil, nil, nil
        ) == SQLITE_OK
    }

    /// Brings `photo_tags` to exactly the tags of `items` inside the save transaction, writing only the
    /// difference: a refresh that changes one photo leaves every other tag row untouched instead of deleting and
    /// re-inserting them all. The difference is computed in SQL against a scratch table of the wanted rows, so a
    /// stored row that Swift cannot read (a tag beyond 32 bits, a text value) is deleted like any stale row and
    /// the save heals it, as the former delete-all did. A photo and tag that appear twice in one enumeration
    /// violate the scratch table's key and fail the save, as the direct inserts did.
    private func syncTags(_ items: [PhotoItem]) -> Bool {
        let wanted = Self.incomingTagTable
        guard sqlite3_exec(db, "DELETE FROM \(wanted);", nil, nil, nil) == SQLITE_OK else { return false }
        var insert: OpaquePointer?
        guard
            sqlite3_prepare_v2(db, "INSERT INTO \(wanted)(vol, node, tag) VALUES(?,?,?);", -1, &insert, nil)
                == SQLITE_OK
        else { return false }
        defer { sqlite3_finalize(insert) }
        for item in items where !item.tags.isEmpty {
            for tag in item.tags.map(\.rawValue).sorted() {
                sqlite3_reset(insert)
                sqlite3_bind_int64(insert, 3, Int64(tag))
                guard SQLiteBinding.bindText(insert, 1, item.uid.volumeID),
                    SQLiteBinding.bindText(insert, 2, item.uid.nodeID),
                    sqlite3_step(insert) == SQLITE_DONE
                else { return false }
            }
        }
        return sqlite3_exec(
            db,
            "DELETE FROM photo_tags WHERE NOT EXISTS "
                + "(SELECT 1 FROM \(wanted) k WHERE k.tag = photo_tags.tag AND k.vol = photo_tags.vol "
                + "AND k.node = photo_tags.node);"
                + "INSERT INTO photo_tags(vol, node, tag) SELECT k.vol, k.node, k.tag FROM \(wanted) k "
                + "WHERE NOT EXISTS (SELECT 1 FROM photo_tags p WHERE p.tag = k.tag AND p.vol = k.vol "
                + "AND p.node = k.node) ORDER BY k.tag, k.vol, k.node;",
            nil, nil, nil
        ) == SQLITE_OK
    }

    /// Brings `burst_members` to exactly the burst members of `items`, writing only the difference, with the
    /// same scratch-table method and the same healing and duplicate rules as `syncTags`: a stale row is deleted,
    /// a missing row inserted, and a row whose member changed at the same position updated.
    private func syncBurstMembers(_ items: [PhotoItem]) -> Bool {
        let wanted = Self.incomingBurstTable
        guard sqlite3_exec(db, "DELETE FROM \(wanted);", nil, nil, nil) == SQLITE_OK else { return false }
        var insert: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                db, "INSERT INTO \(wanted)(anchor_vol, anchor_node, seq, member_node) VALUES(?,?,?,?);", -1,
                &insert, nil) == SQLITE_OK
        else { return false }
        defer { sqlite3_finalize(insert) }
        for item in items where !item.burstMemberIDs.isEmpty {
            for (seq, member) in item.burstMemberIDs.enumerated() {
                sqlite3_reset(insert)
                sqlite3_bind_int64(insert, 3, Int64(seq))
                guard SQLiteBinding.bindText(insert, 1, item.uid.volumeID),
                    SQLiteBinding.bindText(insert, 2, item.uid.nodeID),
                    SQLiteBinding.bindText(insert, 4, member), sqlite3_step(insert) == SQLITE_DONE
                else { return false }
            }
        }
        let sameKey =
            "k.anchor_vol = burst_members.anchor_vol AND k.anchor_node = burst_members.anchor_node "
            + "AND k.seq = burst_members.seq"
        return sqlite3_exec(
            db,
            "DELETE FROM burst_members WHERE NOT EXISTS (SELECT 1 FROM \(wanted) k WHERE \(sameKey));"
                + "UPDATE burst_members SET member_node = (SELECT k.member_node FROM \(wanted) k WHERE \(sameKey)) "
                + "WHERE member_node IS NOT (SELECT k.member_node FROM \(wanted) k WHERE \(sameKey));"
                + "INSERT INTO burst_members(anchor_vol, anchor_node, member_node, seq) "
                + "SELECT k.anchor_vol, k.anchor_node, k.member_node, k.seq FROM \(wanted) k WHERE NOT EXISTS "
                + "(SELECT 1 FROM burst_members b WHERE b.anchor_vol = k.anchor_vol AND b.anchor_node = k.anchor_node "
                + "AND b.seq = k.seq) ORDER BY k.anchor_vol, k.anchor_node, k.seq;",
            nil, nil, nil
        ) == SQLITE_OK
    }

    // MARK: Authoritative media-type evidence

    /// One-pass read of every MIME type resolved from Drive link metadata for `volumeID`. Timeline
    /// listings expose tags but can omit/misclassify videos; this table is the durable, local
    /// authority used to overlay those lossy listing rows on every subsequent refresh.
    /// Returns nil for a failed or incomplete read; an empty dictionary is a complete empty read.
    public func mediaTypeEvidence(volumeID: String) -> [String: String]? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard
            sqlite3_prepare_v2(
                db,
                "SELECT node, mime FROM media_type_evidence WHERE vol=?;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK
        else { return nil }
        guard SQLiteBinding.bindText(stmt, 1, volumeID) else { return nil }
        var result: [String: String] = [:]
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            guard let node = sqlite3_column_text(stmt, 0), let mime = sqlite3_column_text(stmt, 1) else { return nil }
            result[String(cString: node)] = String(cString: mime)
            step = sqlite3_step(stmt)
        }
        guard step == SQLITE_DONE else { return nil }
        return result
    }

    /// Keeps cached photo types usable for display after a failed read, without authorizing new MIME requests.
    public func mediaTypeEvidenceForDisplay(volumeID: String) -> (types: [String: String], canRefine: Bool) {
        if let evidence = mediaTypeEvidence(volumeID: volumeID) { return (evidence, true) }
        do {
            let cached = try load().lazy.filter { $0.uid.volumeID == volumeID }
            return (Dictionary(uniqueKeysWithValues: cached.map { ($0.uid.nodeID, $0.mediaType) }), false)
        } catch {
            PhotoDiagnostics.shared.emitDebug(
                "timeline.cacheReadFailed", ["fallback": "display", "canRefine": "false"])
            return ([:], false)
        }
    }

    /// Upload completion records MIME evidence before the new node can appear in a timeline row.
    /// A remaining evidence-only node therefore requires one authoritative inventory refresh.
    /// Nil for a failed read: it is no proof that every upload is listed.
    public func unmaterializedMediaTypeEvidenceNodeIDs(volumeID: String) -> Set<String>? {
        var stmt: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                db,
                """
                SELECT evidence.node
                FROM media_type_evidence evidence
                WHERE evidence.vol=? AND NOT EXISTS (
                    SELECT 1 FROM photos
                    WHERE photos.vol=evidence.vol AND photos.node=evidence.node
                );
                """,
                -1,
                &stmt,
                nil
            ) == SQLITE_OK
        else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard SQLiteBinding.bindText(stmt, 1, volumeID) else { return nil }
        var result = Set<String>()
        var step = sqlite3_step(stmt)
        while step == SQLITE_ROW {
            if let node = sqlite3_column_text(stmt, 0) { result.insert(String(cString: node)) }
            step = sqlite3_step(stmt)
        }
        return step == SQLITE_DONE ? result : nil
    }

    /// Removes evidence for nodes absent from a completed authoritative timeline listing.
    @discardableResult
    public func pruneUnmaterializedMediaTypeEvidence(volumeID: String) -> Bool {
        var stmt: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                db,
                """
                DELETE FROM media_type_evidence
                WHERE vol=? AND NOT EXISTS (
                    SELECT 1 FROM photos
                    WHERE photos.vol=media_type_evidence.vol AND photos.node=media_type_evidence.node
                );
                """,
                -1,
                &stmt,
                nil
            ) == SQLITE_OK
        else { return false }
        defer { sqlite3_finalize(stmt) }
        return SQLiteBinding.bindText(stmt, 1, volumeID) && sqlite3_step(stmt) == SQLITE_DONE
    }

    /// Monotonic local revision appended to the foreground library-change token. Publishing one
    /// lets an already-open grid reload after a background reconciliation without pretending that
    /// the server's volume event token changed.
    public func mediaTypeEvidenceRevision() -> Int {
        (try? readMediaTypeEvidenceRevision()) ?? 0
    }

    public func readMediaTypeEvidenceRevision() throws -> Int {
        switch metaRead(Self.metaMediaTypeEvidenceRevisionKey) {
        case .absent: return 0
        case .stored(let value):
            return max(0, Int(value) ?? 0)
        case .unreadable: throw TimelineMetadataReadError.readFailed
        }
    }

    /// The revision after the stored one, or nil when the stored one cannot be read. A failed read must not publish a
    /// revision that moves back.
    private func nextMediaTypeEvidenceRevision() -> Int? {
        guard let revision = try? readMediaTypeEvidenceRevision(), revision < Int.max else { return nil }
        return revision + 1
    }

    /// Publishes one coalesced foreground-refresh signal after a multi-batch reconciliation. The
    /// individual evidence rows are checkpointed as they arrive, but the UI should reload once at
    /// the end rather than jump on every 150-link batch.
    @discardableResult
    public func publishMediaTypeEvidenceRevision() -> Bool {
        SQLiteTransaction.immediate(db) {
            guard let revision = nextMediaTypeEvidenceRevision() else { return false }
            return writeMeta(Self.metaMediaTypeEvidenceRevisionKey, String(revision))
        }
    }

    /// Persists authoritative image/video MIME types and immediately repairs matching hot timeline
    /// rows plus their video tag. Unsupported/empty MIME types are ignored and remain eligible for
    /// a later retry. Successful rows are independent checkpoints, making a cancelled 35k-library
    /// reconciliation resume instead of restarting.
    @discardableResult
    public func recordMediaTypeEvidence(
        _ batch: [PhotoUID: String],
        publishRevision: Bool = true
    ) -> TimelineMediaTypeEvidenceUpdateResult {
        let classified = batch.compactMap { uid, raw -> (PhotoUID, String)? in
            let mime = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard mime.hasPrefix("image/") || mime.hasPrefix("video/") else { return nil }
            return (uid, mime)
        }
        guard !classified.isEmpty else {
            return TimelineMediaTypeEvidenceUpdateResult(changedRows: 0, succeeded: true)
        }
        var evidenceStmt: OpaquePointer?
        var photoStmt: OpaquePointer?
        var insertVideoTagStmt: OpaquePointer?
        var deleteVideoTagStmt: OpaquePointer?
        let evidenceSQL = """
            INSERT INTO media_type_evidence(vol,node,mime) VALUES(?,?,?)
            ON CONFLICT(vol,node) DO UPDATE SET mime=excluded.mime
            WHERE mime IS NOT excluded.mime;
            """
        let photoSQL = "UPDATE photos SET mime=?1 WHERE vol=?2 AND node=?3 AND mime IS NOT ?1;"
        let insertTagSQL = "INSERT OR IGNORE INTO photo_tags(vol,node,tag) VALUES(?,?,?);"
        let deleteTagSQL = "DELETE FROM photo_tags WHERE vol=? AND node=? AND tag=?;"
        // The statements end after the transaction. After a failed prepare they end after the rollback; they had not
        // run. A statement that did not prepare finalizes as a no-op.
        defer {
            sqlite3_finalize(evidenceStmt)
            sqlite3_finalize(photoStmt)
            sqlite3_finalize(insertVideoTagStmt)
            sqlite3_finalize(deleteVideoTagStmt)
        }
        var changedEvidenceRows = 0
        let committed = SQLiteTransaction.immediate(db) {
            guard sqlite3_prepare_v2(db, evidenceSQL, -1, &evidenceStmt, nil) == SQLITE_OK,
                sqlite3_prepare_v2(db, photoSQL, -1, &photoStmt, nil) == SQLITE_OK,
                sqlite3_prepare_v2(db, insertTagSQL, -1, &insertVideoTagStmt, nil) == SQLITE_OK,
                sqlite3_prepare_v2(db, deleteTagSQL, -1, &deleteVideoTagStmt, nil) == SQLITE_OK
            else { return false }

            var presentationChanged = false
            for (uid, mime) in classified {
                sqlite3_reset(evidenceStmt)
                sqlite3_clear_bindings(evidenceStmt)
                guard SQLiteBinding.bindText(evidenceStmt, 1, uid.volumeID),
                    SQLiteBinding.bindText(evidenceStmt, 2, uid.nodeID),
                    SQLiteBinding.bindText(evidenceStmt, 3, mime), sqlite3_step(evidenceStmt) == SQLITE_DONE
                else {
                    return false
                }
                changedEvidenceRows += Int(sqlite3_changes(db))

                sqlite3_reset(photoStmt)
                sqlite3_clear_bindings(photoStmt)
                guard SQLiteBinding.bindText(photoStmt, 1, mime), SQLiteBinding.bindText(photoStmt, 2, uid.volumeID),
                    SQLiteBinding.bindText(photoStmt, 3, uid.nodeID), sqlite3_step(photoStmt) == SQLITE_DONE
                else {
                    return false
                }
                presentationChanged = presentationChanged || sqlite3_changes(db) > 0

                let tagStmt = mime.hasPrefix("video/") ? insertVideoTagStmt : deleteVideoTagStmt
                sqlite3_reset(tagStmt)
                sqlite3_clear_bindings(tagStmt)
                sqlite3_bind_int(tagStmt, 3, Int32(PhotoTag.videos.rawValue))
                guard SQLiteBinding.bindText(tagStmt, 1, uid.volumeID), SQLiteBinding.bindText(tagStmt, 2, uid.nodeID),
                    sqlite3_step(tagStmt) == SQLITE_DONE
                else {
                    return false
                }
                presentationChanged = presentationChanged || sqlite3_changes(db) > 0
            }

            if publishRevision && (changedEvidenceRows > 0 || presentationChanged) {
                guard let revision = nextMediaTypeEvidenceRevision(),
                    writeMeta(Self.metaMediaTypeEvidenceRevisionKey, String(revision))
                else {
                    return false
                }
            }
            return true
        }
        guard committed else { return TimelineMediaTypeEvidenceUpdateResult(changedRows: 0, succeeded: false) }
        return TimelineMediaTypeEvidenceUpdateResult(changedRows: changedEvidenceRows, succeeded: true)
    }

    // MARK: Learned durations

    /// Persists authoritative durations learned by decrypting visible video XAttrs. The timeline enumeration
    /// does not expose this value, so rows are filled lazily as videos enter a settled viewport. Invalid values
    /// and unknown rows are ignored; unchanged values remain zero-write no-ops.
    @discardableResult
    public func updateDurations(_ batch: [PhotoUID: Double]) -> TimelineDurationUpdateResult {
        let valid = batch.filter { $0.value.isFinite && $0.value > 0 }
        guard !valid.isEmpty else { return TimelineDurationUpdateResult(updatedRows: 0, succeeded: true) }
        let start = Date()
        let sql = "UPDATE photos SET dur=?1 WHERE vol=?2 AND node=?3 AND dur IS NOT ?1;"
        var stmt: OpaquePointer?
        // The statement ends after the transaction; one that did not prepare finalizes as a no-op.
        defer { sqlite3_finalize(stmt) }
        var updated = 0
        let committed = SQLiteTransaction.immediate(db) {
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
            for (uid, duration) in valid {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_double(stmt, 1, duration)
                guard SQLiteBinding.bindText(stmt, 2, uid.volumeID), SQLiteBinding.bindText(stmt, 3, uid.nodeID),
                    sqlite3_step(stmt) == SQLITE_DONE
                else { return false }
                updated += Int(sqlite3_changes(db))
            }
            return true
        }
        guard committed else { return TimelineDurationUpdateResult(updatedRows: 0, succeeded: false) }
        PhotoDiagnostics.shared.recordDBQuery(
            queryName: "timeline.durations.update",
            durationMs: Date().timeIntervalSince(start) * 1000,
            rowsReturned: updated
        )
        return TimelineDurationUpdateResult(updatedRows: updated, succeeded: true)
    }

    /// The stored motion and playback of the given photos, by node ID, when `rule` chose the stored timeline's motions
    /// (`markRelatedVideosChosen(by:)`). Empty otherwise: an earlier build, or a save after the mark, chose them.
    public func relatedVideos(for uids: [PhotoUID], chosenBy rule: String) -> [String: (id: String, loops: Bool)] {
        guard !uids.isEmpty, relatedVideosChosen(by: rule) else { return [:] }
        var stmt: OpaquePointer?
        guard
            sqlite3_prepare_v2(db, "SELECT relvid, live FROM photos WHERE vol=? AND node=?;", -1, &stmt, nil)
                == SQLITE_OK
        else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var result: [String: (id: String, loops: Bool)] = [:]
        for uid in uids {
            sqlite3_reset(stmt)
            // A key that does not bind is no proof that the photo has no related video: nothing is known.
            guard SQLiteBinding.bindText(stmt, 1, uid.volumeID), SQLiteBinding.bindText(stmt, 2, uid.nodeID) else {
                return [:]
            }
            guard sqlite3_step(stmt) == SQLITE_ROW, let relvid = sqlite3_column_text(stmt, 0) else { continue }
            result[uid.nodeID] = (id: String(cString: relvid), loops: sqlite3_column_int(stmt, 1) == 2)
        }
        return result
    }

    /// Records that `rule` chose the related videos of the stored timeline. Call it after a save of a timeline that
    /// `rule` built. The mark names the timeline generation, so a later save by any build without a new mark, for
    /// example an earlier build after a downgrade, voids it. `store_meta` holds it; the schema stays unchanged.
    @discardableResult
    public func markRelatedVideosChosen(by rule: String) -> Bool {
        guard let mark = relatedVideoRuleMark(rule) else { return false }
        return writeMeta(Self.metaRelatedVideoRuleKey, mark)
    }

    /// Whether `rule` chose the related videos of the stored timeline (`markRelatedVideosChosen(by:)` after the last
    /// save). False after a save that was not marked, so a load must read the types again.
    public func relatedVideosChosen(by rule: String) -> Bool {
        guard let mark = relatedVideoRuleMark(rule) else { return false }
        return readMeta(Self.metaRelatedVideoRuleKey) == mark
    }

    /// The stored state of the check that lets the saved library follow the volume events: the stored text, no stored
    /// text, or a read that failed. The owner must tell the last two apart, because a state that it cannot read may hold
    /// a switch-off. `store_meta` holds it; the schema stays unchanged.
    public func eventDeltaQualification() -> StoredMetaValue {
        metaRead(Self.metaEventDeltaQualificationKey)
    }

    /// Stores the state of the event delta check; false when the write failed.
    @discardableResult
    public func setEventDeltaQualification(_ value: String) -> Bool {
        writeMeta(Self.metaEventDeltaQualificationKey, value)
    }

    /// When the stored library was last listed in full and how many updates from the volume events followed, or nil
    /// when none is stored or the read failed. Its owner reads a nil like a library without a known listing.
    public func eventDeltaCadence() -> String? {
        readMeta(Self.metaEventDeltaCadenceKey)
    }

    /// Stores that state; false when the write failed.
    @discardableResult
    public func setEventDeltaCadence(_ value: String) -> Bool {
        writeMeta(Self.metaEventDeltaCadenceKey, value)
    }

    /// The mark of `rule` for the stored generation, or nil when the generation cannot be read: a mark for generation 0
    /// could match a mark that an earlier failed read wrote.
    private func relatedVideoRuleMark(_ rule: String) -> String? {
        metaInt(Self.metaGenerationKey).map { "\(rule)@\($0)" }
    }

    /// Capture time and media type of the given photos that this store lists, by primary key. The items carry no
    /// tags or series members; unknown photos are left out. Recently Deleted stores the photos trashed here with it.
    public func items(for uids: [PhotoUID]) -> [PhotoItem] {
        guard !uids.isEmpty else { return [] }
        var stmt: OpaquePointer?
        let sql = "SELECT t, mime FROM photos WHERE vol=? AND node=?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var items: [PhotoItem] = []
        for uid in uids {
            sqlite3_reset(stmt)
            // A key that does not bind is no proof that the photo is unknown: nothing is known.
            guard SQLiteBinding.bindText(stmt, 1, uid.volumeID), SQLiteBinding.bindText(stmt, 2, uid.nodeID) else {
                return []
            }
            guard sqlite3_step(stmt) == SQLITE_ROW else { continue }
            items.append(
                PhotoItem(
                    uid: uid,
                    captureTime: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0)),
                    mediaType: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "image/jpeg"
                ))
        }
        return items
    }

    /// Removes photos that left the library, for example after a move to the trash, before the next full
    /// enumeration. The stored digest is cleared, so the next save writes even if it lists the same photos
    /// again, for example after a restore. The validation token stays: the removal only drops rows.
    @discardableResult
    public func remove(_ uids: [PhotoUID]) -> Bool {
        guard !uids.isEmpty else { return true }
        let statements = [
            "DELETE FROM photos WHERE vol=? AND node=?;",
            "DELETE FROM photo_tags WHERE vol=? AND node=?;",
            "DELETE FROM burst_members WHERE anchor_vol=? AND anchor_node=?;",
        ]
        return SQLiteTransaction.immediate(db) {
            for sql in statements {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
                defer { sqlite3_finalize(stmt) }
                for uid in uids {
                    sqlite3_reset(stmt)
                    guard SQLiteBinding.bindText(stmt, 1, uid.volumeID), SQLiteBinding.bindText(stmt, 2, uid.nodeID),
                        sqlite3_step(stmt) == SQLITE_DONE
                    else { return false }
                }
            }
            return deleteMeta(Self.metaDigestKey)
        }
    }

    // MARK: Digest

    /// Deterministic SHA-256 over the canonically ordered rows' persisted fields. Doubles hash by
    /// exact bit pattern (little-endian) so the digest is identical across platforms. The field and record
    /// separators do not make the encoding unambiguous (a comma inside an ID reads like two IDs); it stays as
    /// it is because a change would invalidate every stored digest.
    private static func timelineDigest(of ordered: [PhotoItem]) -> String {
        var hasher = SHA256()
        // Feed the UTF-8 bytes of each string directly: no `Data` copy per field.
        func update(_ string: String) {
            var string = string
            string.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        func update(_ byte: UInt8) {
            withUnsafeBytes(of: byte) { hasher.update(bufferPointer: $0) }
        }
        func feed(_ string: String) {
            update(string)
            update(0x1F)
        }
        func feed(_ double: Double) {
            withUnsafeBytes(of: double.bitPattern.littleEndian) { hasher.update(bufferPointer: $0) }
            update(0x1F)
        }
        for item in ordered {
            feed(item.uid.volumeID)
            feed(item.uid.nodeID)
            feed(item.captureTime.timeIntervalSince1970)
            feed(item.mediaType)
            feed(item.isLoopingLivePhoto ? "2" : (item.isLivePhoto ? "1" : "0"))
            feed(item.relatedVideoID ?? "")
            if let dur = item.durationSeconds { feed(dur) } else { feed("") }
            // Tags as ascending raw values and burst members in order, each joined by a comma.
            for (index, raw) in item.tags.map(\.rawValue).sorted().enumerated() {
                if index > 0 { update(0x2C) }
                update(String(raw))
            }
            update(0x1F)
            for (index, member) in item.burstMemberIDs.enumerated() {
                if index > 0 { update(0x2C) }
                update(member)
            }
            update(0x1F)
            update(0x1E)
        }
        return hasher.finalize().lowercaseHexString
    }

    // MARK: store_meta

    private func metaRead(_ key: String) -> StoredMetaValue {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM store_meta WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return .unreadable
        }
        defer { sqlite3_finalize(stmt) }
        guard SQLiteBinding.bindText(stmt, 1, key) else { return .unreadable }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            guard let value = sqlite3_column_text(stmt, 0) else { return .unreadable }
            return .stored(String(cString: value))
        case SQLITE_DONE:
            return .absent
        default:
            return .unreadable
        }
    }

    /// The stored value, or nil when no value is stored or the read failed.
    private func readMeta(_ key: String) -> String? {
        metaRead(key).value
    }

    /// The stored integer, 0 when no value or no integer is stored, or nil when the read failed.
    private func metaInt(_ key: String) -> Int? {
        switch metaRead(key) {
        case .stored(let value): Int(value) ?? 0
        case .absent: 0
        case .unreadable: nil
        }
    }

    private func writeMeta(_ key: String, _ value: String) -> Bool {
        var stmt: OpaquePointer?
        let sql = "INSERT INTO store_meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        return SQLiteBinding.bindText(stmt, 1, key) && SQLiteBinding.bindText(stmt, 2, value)
            && sqlite3_step(stmt) == SQLITE_DONE
    }

    private func deleteMeta(_ key: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM store_meta WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        return SQLiteBinding.bindText(stmt, 1, key) && sqlite3_step(stmt) == SQLITE_DONE
    }

    // MARK: Internal inspection

    /// Returns the SQLite plan for the ordered timeline load.
    func timelineLoadQueryPlan() -> String {
        SQLiteBinding.queryPlan(of: Self.timelineLoadSQL, in: db)
    }

    /// Returns the on-disk `schema_info` rows.
    func schemaInfoVersions() -> [String: Int] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT feature, version FROM schema_info;", -1, &stmt, nil) == SQLITE_OK else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }
        var result: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let feature = sqlite3_column_text(stmt, 0) {
                result[String(cString: feature)] = Int(sqlite3_column_int(stmt, 1))
            }
        }
        return result
    }
}
