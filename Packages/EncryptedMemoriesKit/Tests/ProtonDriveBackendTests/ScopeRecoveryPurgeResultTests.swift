import Foundation
import PhotosCore
import ProtonAuth
import SQLite3
import Testing

@testable import ProtonDriveBackend
@testable import UploadCore

/// The result of the scope recovery purge reaches the caller. A busy entry is a failure that is counted, stays pending
/// and is retried, so the recovery never reports success on a partly purged account directory.
/// Serialized: several tests read the process-wide `scopeRecovery.purgeIncomplete` counter, and a failed purge in a
/// parallel test moves it.
@Suite(.serialized) struct ScopeRecoveryPurgeResultTests {
    private struct World {
        let root: URL
        let policy: ProtonDriveBackendPolicy
        let uid = UUID().uuidString
        let defaults: UserDefaults
        private let suite: String
        var suiteName: String { suite }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("scope-recovery-result-\(UUID().uuidString)", isDirectory: true)
            policy = ProtonDriveBackendPolicy(
                sdkCacheDirectory: root.appendingPathComponent("sdk", isDirectory: true),
                libraryDatabaseBaseDirectory: root.appendingPathComponent("library", isDirectory: true))
            suite = "scope-recovery-result-\(UUID().uuidString)"
            defaults = try #require(UserDefaults(suiteName: suite))
            try FileManager.default.createDirectory(at: policy.sdkCacheDirectory, withIntermediateDirectories: true)
        }

        var accountDirectory: URL {
            LibraryDatabaseLocation.accountDirectory(uid: uid, in: policy.libraryDatabaseBaseDirectory)
        }

        var databaseURL: URL {
            LibraryDatabaseLocation.databaseURL(uid: uid, in: policy.libraryDatabaseBaseDirectory)
        }

        var busyEntry: URL { accountDirectory.appendingPathComponent("busy", isDirectory: true) }

        /// An entry that the purge cannot remove: a directory without write permission holds a file.
        func makeAccountDirectoryWithABusyEntry() throws {
            LibraryDatabaseLocation.prepareAccountDirectory(uid: uid, in: policy.libraryDatabaseBaseDirectory)
            try Data([1]).write(to: databaseURL)
            try FileManager.default.createDirectory(at: busyEntry, withIntermediateDirectories: true)
            try Data([1]).write(to: busyEntry.appendingPathComponent("file"))
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: busyEntry.path)
        }

        /// The start of a recovery: from here a stop anywhere leaves the purge pending.
        func startRecovery() {
            ProtonDriveBackendFactory.markScopeRecoveryStarted(uid: uid, defaults: defaults)
        }

        func releaseTheBusyEntry() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: busyEntry.path)
        }

        func cleanUp() {
            releaseTheBusyEntry()
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @Test func localChoicesAndSeriesRestoresSurviveScopeRecovery() throws {
        let world = try World()
        defer { world.cleanUp() }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(
            uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        let url = directory.appendingPathComponent(TrashedSeriesRestoreJournal.fileName)
        let staging = try TrashedSeriesRestoreJournalTests.Directory()
        defer { staging.remove() }
        let journal = try #require(TrashedSeriesRestoreJournal(url: staging.database))
        let duty = TrashedSeriesRestoreJournalTests.duty()
        try journal.record([duty])
        // A crash leaves the database and its live transaction files together.
        let files = try FileManager.default.contentsOfDirectory(at: staging.url, includingPropertiesForKeys: nil)
        for file in files {
            try FileManager.default.copyItem(at: file, to: directory.appendingPathComponent(file.lastPathComponent))
        }
        journal.close()
        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "local")
        let log = try #require(EditReplacementJournalFileStore(accountDataDirectory: directory))
        try log.recordUpload(edited: true, for: source)
        let decision = try log.recordDeletionDecision(.keptDeleted, revisions: [.init(rawValue: 1)], for: source)
        try log.settleDeletionDecision(id: decision.id, for: source)
        log.close()

        #expect(DriveSDKBridge.purgeMetadataForScopeRecovery(uid: world.uid, policy: world.policy))

        for file in files {
            #expect(
                FileManager.default.fileExists(atPath: directory.appendingPathComponent(file.lastPathComponent).path))
        }
        let reopened = try #require(TrashedSeriesRestoreJournal(url: url))
        defer { reopened.close() }
        #expect(try reopened.records() == [duty])
        let recovered = try #require(EditReplacementJournalFileStore(accountDataDirectory: directory))
        #expect(recovered.entry(for: source) == EditReplacementJournalEntry(keptDeleted: true))
    }

    @Test func aPendingDuplicateMergeSurvivesOnlyItsOwnScopeRecovery() async throws {
        struct Trash: TrashProvider {
            func trash(_ uids: [PhotoUID]) async throws {}
            func restore(_ uids: [PhotoUID]) async throws {}
            func emptyTrash() async throws { Issue.record("The last copies must stay protected") }
        }
        let world = try World()
        defer { world.cleanUp() }
        let base = world.policy.libraryDatabaseBaseDirectory
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: base)
        let intent = ExactDuplicateMergeIntent(
            volumeID: "volume", kept: "kept", contentHash: "hash", hashKeyEpoch: "epoch",
            members: [.init(link: "source", moves: [])], trashedAt: nil, recoveryRequirements: [:],
            recoveryReadPending: true)
        let journal = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
        #expect(journal.record([intent]))
        try Data([1]).write(to: world.databaseURL)
        let log = directory.appendingPathComponent(EditReplacementJournalFileStore.logFileName)
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
        world.startRecovery()
        #expect(!DriveSDKBridge.purgeMetadataForScopeRecovery(uid: world.uid, policy: world.policy))
        try FileManager.default.removeItem(at: log)
        try Data("not json\n".utf8).write(to: log)
        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(EditReplacementJournalFileStore.shared(accountDataDirectory: directory) != nil)
        let reopened = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
        #expect(reopened.pendingMerges() == [intent])
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
        #expect(!FileManager.default.fileExists(atPath: world.databaseURL.path))
        try Data([0]).write(to: directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName))
        #expect(DriveSDKBridge.purgeMetadataForScopeRecovery(uid: world.uid, policy: world.policy))
        await #expect(throws: RecentlyDeletedEmptying.PendingMergeCheck.self) {
            try await RecentlyDeletedEmptying.empty(Trash(), checkingMergesWith: nil, accountDataDirectory: directory)
        }
        let other = LibraryDatabaseLocation.prepareAccountDirectory(uid: "other", in: base)
        #expect(ExactDuplicateMergeJournalFileStore(accountDataDirectory: other).pendingMerges() == [])
        try FileManager.default.removeItem(
            at: directory.appendingPathComponent(ExactDuplicateMergeJournalFileStore.fileName))
        #expect(reopened.pendingMerges() == [intent])
    }

    @Test func aBusyEntryFailsThePurgeCountsItAndLeavesItPending() throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        world.startRecovery()
        let before = PhotoDiagnostics.shared.counter("scopeRecovery.purgeIncomplete")

        let purged = ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(!purged)
        #expect(PhotoDiagnostics.shared.counter("scopeRecovery.purgeIncomplete") == before + 1)
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        // The rest was purged all the same.
        #expect(!FileManager.default.fileExists(atPath: world.databaseURL.path))
    }

    @Test func aRecoveryThatStopsBeforeThePurgeLeavesTheMarkerAndTheNextOpeningPurges() throws {
        let world = try World()
        defer { world.cleanUp() }
        LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: world.databaseURL)
        let name = try #require(SDKMetadataStore.metadataFileNames(uid: world.uid).first)
        let metadata = world.policy.sdkCacheDirectory.appendingPathComponent(name)
        try Data([1]).write(to: metadata)

        // The recovery started and stopped (a quit or a crash) before the purge ran.
        world.startRecovery()
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(FileManager.default.fileExists(atPath: world.databaseURL.path))

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(!FileManager.default.fileExists(atPath: world.databaseURL.path))
        #expect(!FileManager.default.fileExists(atPath: metadata.path))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func anUnreadablePendingStoreStopsThePurgeAndTheRetryKeepsExclusions() throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        let directory = world.accountDirectory
        let kept = directory.appendingPathComponent(OnThisDaySealedHiddenStore.fileName)
        try Data([1]).write(to: kept)
        let sdkMetadata = world.policy.sdkCacheDirectory.appendingPathComponent(
            try #require(SDKMetadataStore.metadataFileNames(uid: world.uid).first))
        try Data([2]).write(to: sdkMetadata)
        let pendingURL = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        let videoCache = VideoByteRangeCache(rootDirectory: world.root.appendingPathComponent("video"))
        let key = PendingSourceKey(kind: .fileURL, identifier: "excluded-file")
        let date = Date(timeIntervalSinceReferenceDate: 1)
        let unreadableBytes = Data([3])
        world.startRecovery()

        func retry() throws {
            try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
                uid: world.uid, policy: world.policy, defaults: world.defaults, videoCache: videoCache)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: directory.path)
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(FileManager.default.fileExists(atPath: sdkMetadata.path))
        for suffix in ["-journal", "-wal", "-shm"] {
            let orphan = URL(fileURLWithPath: pendingURL.path + suffix)
            try unreadableBytes.write(to: orphan)
            #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
            #expect(try Data(contentsOf: orphan) == unreadableBytes)
            #expect(FileManager.default.fileExists(atPath: sdkMetadata.path), "orphan \(suffix)")
            try FileManager.default.removeItem(at: orphan)
        }
        try Data().write(to: pendingURL)
        for suffix in ["-journal", "-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: pendingURL.path + suffix)
            try unreadableBytes.write(to: sidecar)
            #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
            #expect(try Data(contentsOf: pendingURL).isEmpty)
            #expect(try Data(contentsOf: sidecar) == unreadableBytes)
            #expect(FileManager.default.fileExists(atPath: sdkMetadata.path), "zero main with \(suffix)")
            try FileManager.default.removeItem(at: sidecar)
        }
        let journal = URL(fileURLWithPath: pendingURL.path + "-journal")
        // SQLite reads a one-byte main as empty and deletes its WAL. A main shorter than its page stays refused too.
        let walSource = directory.appendingPathComponent("wal-source.sqlite")
        let writer = try #require(PendingBackupManifestStore(url: walSource))
        try #require(writer.exclude([.init(key: key, presentation: nil, remote: nil)], at: date)?.count == 1)
        let walFrames = try Data(contentsOf: URL(fileURLWithPath: walSource.path + "-wal"))
        let fullMain = try Data(contentsOf: walSource)
        writer.close()
        try FileManager.default.removeItem(at: walSource)
        try #require(!walFrames.isEmpty)
        let wal = URL(fileURLWithPath: pendingURL.path + "-wal")
        try walFrames.write(to: wal)
        for main in [fullMain.prefix(1), fullMain.prefix(100)] {
            try main.write(to: pendingURL)
            for _ in 0..<2 {
                #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
                #expect(try [Data(contentsOf: pendingURL), Data(contentsOf: wal)] == [main, walFrames])
                #expect(FileManager.default.fileExists(atPath: sdkMetadata.path), "main of \(main.count) bytes")
                #expect(FileManager.default.fileExists(atPath: world.databaseURL.path))
                #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
            }
        }
        try FileManager.default.removeItem(at: wal)
        // An empty schema does not prove an intact store.
        try Data().write(to: pendingURL)
        try withScopeRecoveryDatabase(at: pendingURL) { db in
            try #require(sqlite3_exec(db, "PRAGMA user_version=1; PRAGMA user_version=0;", nil, nil, nil) == SQLITE_OK)
        }
        try damageFreelist(at: pendingURL, readSQL: "SELECT name FROM sqlite_schema; PRAGMA user_version;")
        let damagedEmpty = try Data(contentsOf: pendingURL)
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
        #expect(try Data(contentsOf: pendingURL) == damagedEmpty)
        #expect(FileManager.default.fileExists(atPath: sdkMetadata.path), "damaged empty store")

        try FileManager.default.removeItem(at: pendingURL)
        let pending = try #require(PendingBackupManifestStore(url: pendingURL))
        try #require(pending.exclude([.init(key: key, presentation: nil, remote: nil)], at: date)?.count == 1)
        pending.close()
        for damage in [
            "desired='unrecognized'", "source_kind=CAST(source_kind AS BLOB)", "source_id=CAST(source_id AS BLOB)",
            "desired=CAST(desired AS BLOB)", "source_id=source_id || char(0) || 'tail'",
            "desired='unrecognized'; DROP TABLE remote_operation; UPDATE pending_info SET value=1 WHERE key='schema'",
        ] {
            let original = try Data(contentsOf: pendingURL)
            try Data([1]).write(to: world.databaseURL)
            try withScopeRecoveryDatabase(at: pendingURL) { db in
                try #require(sqlite3_exec(db, "UPDATE source_state SET \(damage);", nil, nil, nil) == SQLITE_OK)
            }
            let damaged = try Data(contentsOf: pendingURL)
            #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
            #expect(try Data(contentsOf: pendingURL) == damaged, Comment(rawValue: damage))
            let pending = ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults)
            #expect(pending, Comment(rawValue: damage))
            #expect(FileManager.default.fileExists(atPath: world.databaseURL.path), Comment(rawValue: damage))
            try original.write(to: pendingURL)
        }

        let valid = try Data(contentsOf: pendingURL)
        try damageFreelist(at: pendingURL)
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(FileManager.default.fileExists(atPath: world.databaseURL.path))
        try valid.write(to: pendingURL)

        try Data([1]).write(to: world.databaseURL)
        let included = PendingSourceKey(kind: .fileURL, identifier: "included-file")
        let beforeCleanup = try #require(PendingBackupManifestStore(url: pendingURL))
        try #require(
            beforeCleanup.exclude([.init(key: included, presentation: nil, remote: nil)], at: date)?.count == 1)
        try #require(beforeCleanup.include([included], at: date)?.first?.desired == .included)
        beforeCleanup.close()
        let original = try Data(contentsOf: pendingURL)
        try damageExcludedTimestamp(at: pendingURL, original: original)
        let damaged = try Data(contentsOf: pendingURL)
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
        #expect(try Data(contentsOf: pendingURL) == damaged)
        #expect(FileManager.default.fileExists(atPath: world.databaseURL.path))
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        let stopped = try #require(PendingBackupManifestStore(url: pendingURL))
        #expect(stopped.sourceState(for: included)?.desired == .included, "the earlier delete must roll back")
        stopped.close()
        try original.write(to: pendingURL)

        for unsupportedSQL in [
            "UPDATE pending_info SET value=42 WHERE key='schema';",
            "DROP INDEX handoff_remote_idx; CREATE INDEX handoff_remote_idx ON handoff(remote_volume_id);",
        ] {
            try withScopeRecoveryDatabase(at: pendingURL) { db in
                try #require(sqlite3_exec(db, unsupportedSQL, nil, nil, nil) == SQLITE_OK)
            }
            try leaveHotPendingJournal(at: pendingURL, in: world.root)
            let files = [pendingURL, journal]
            let before = try files.map { try Data(contentsOf: $0) }
            #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
            #expect(try files.map { try Data(contentsOf: $0) } == before, Comment(rawValue: unsupportedSQL))
            #expect(FileManager.default.fileExists(atPath: world.databaseURL.path))
            try FileManager.default.removeItem(at: journal)
            try original.write(to: pendingURL)
        }

        // A crashed writer left an uncommitted removal of the exclusion in its rollback journal.
        try leaveHotPendingJournal(at: pendingURL, in: world.root)
        // The existing store must roll back first. The busy directory still keeps the purge pending.
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) { try retry() }
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(!FileManager.default.fileExists(atPath: world.databaseURL.path))
        world.releaseTheBusyEntry()
        try retry()

        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        let reopenedPending = try #require(PendingBackupManifestStore(url: pendingURL))
        #expect(reopenedPending.exclusions(kind: key.kind, among: [key.identifier]) == [key.identifier: .excluded])
    }

    private func damageExcludedTimestamp(at url: URL, original: Data) throws {
        // SQL refuses a NULL timestamp. Relax the declaration for the fixture write, then restore the exact schema.
        // The cleanup deletes included rows before assigning this timestamp to a NOT NULL retry column.
        let required = Data("updated_at           REAL NOT NULL".utf8)
        let optional = Data("updated_at           REAL         ".utf8)
        var image = original
        image.replaceSubrange(try #require(image.range(of: required)), with: optional)
        try image.write(to: url)
        try withScopeRecoveryDatabase(at: url) { db in
            let sql = "UPDATE source_state SET updated_at=NULL WHERE desired='excluded';"
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        image = try Data(contentsOf: url)
        image.replaceSubrange(try #require(image.range(of: optional)), with: required)
        try image.write(to: url)
    }

    private func damageFreelist(
        at url: URL,
        readSQL: String = "SELECT source_kind, source_id, desired FROM source_state; SELECT name FROM sqlite_schema;"
    ) throws {
        try withScopeRecoveryDatabase(at: url) { db in
            try #require(sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil) == SQLITE_OK)
        }
        var image = try Data(contentsOf: url)
        try #require(image.count >= 40)
        image.replaceSubrange(36..<40, with: Data([0, 0, 3, 231]))
        try image.write(to: url)
        try withScopeRecoveryDatabase(at: url) { db in
            try #require(sqlite3_exec(db, readSQL, nil, nil, nil) == SQLITE_OK)
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            try #require(sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &statement, nil) == SQLITE_OK)
            try #require(sqlite3_step(statement) == SQLITE_ROW)
            let text = try #require(sqlite3_column_text(statement, 0))
            #expect(String(cString: text).contains("Freelist: size is 0 but should be 999"))
            try #require(sqlite3_step(statement) == SQLITE_DONE)
        }
    }

    private func leaveHotPendingJournal(at url: URL, in directory: URL) throws {
        let source = directory.appendingPathComponent("before-crash.sqlite")
        try FileManager.default.moveItem(at: url, to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let journal = URL(fileURLWithPath: url.path + "-journal")
        try withScopeRecoveryDatabase(at: source) { db in
            try #require(
                sqlite3_exec(
                    db,
                    """
                    PRAGMA journal_mode=DELETE;
                    PRAGMA synchronous=FULL;
                    PRAGMA cache_size=1;
                    BEGIN IMMEDIATE;
                    DELETE FROM source_state;
                    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<10)
                    INSERT INTO saved_from_app SELECT printf('%d', i), 'volume', hex(zeroblob(6000)), 1 FROM n;
                    """, nil, nil, nil) == SQLITE_OK)
            try #require(sqlite3_db_cacheflush(db) == SQLITE_OK)
            try FileManager.default.copyItem(at: source, to: url)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: source.path + "-journal"), to: journal)
        }
        let header = try Data(contentsOf: journal).prefix(8)
        try #require(Array(header) == [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7])
        var reader: OpaquePointer?
        defer { sqlite3_close(reader) }
        try #require(sqlite3_open_v2(url.path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        try #require(sqlite3_exec(reader, "SELECT name FROM sqlite_schema;", nil, nil, nil) == SQLITE_READONLY)
    }

    @Test func theStartOfARecoveryMarksOnlyItsOwnSession() throws {
        let world = try World()
        defer { world.cleanUp() }
        let other = UUID().uuidString

        world.startRecovery()

        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: other, defaults: world.defaults))
    }

    @Test func aPartialPurgeLeavesTheMarkerEvenWhenTheCallerNeverMarkedTheStart() throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))

        #expect(
            !ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))

        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        // The next opening runs the purge again and fails while the entry stays.
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) {
            try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
                uid: world.uid, policy: world.policy, defaults: world.defaults)
        }
    }

    @Test func aCompletePurgeSucceedsAndLeavesNothingPending() throws {
        let world = try World()
        defer { world.cleanUp() }
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(
            uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        let pendingURL = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        for store in ["absent", "zero", "empty WAL", "empty WAL with interrupted journal"] {
            if store == "zero" { try Data().write(to: pendingURL) }
            if store.hasPrefix("empty WAL") {
                try FileManager.default.removeItem(at: pendingURL)
                let source = directory.appendingPathComponent("empty-wal-source.sqlite")
                try Data().write(to: source)
                try withScopeRecoveryDatabase(at: source) { db in
                    try #require(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK)
                    try FileManager.default.copyItem(at: source, to: pendingURL)
                }
                let header = try Data(contentsOf: pendingURL)
                try #require(header.count > 19)
                #expect(Array(header[18...19]) == [2, 2])
            }
            let journal = URL(fileURLWithPath: pendingURL.path + "-journal")
            if store.hasSuffix("journal") {
                // A creation interrupted before its first commit; the recovered family proves an empty store.
                try Data([0xD9, 0xD5, 0x05, 0xF9, 0x20, 0xA1, 0x63, 0xD7] + [UInt8](repeating: 0, count: 504))
                    .write(to: journal)
            }
            try Data([1]).write(to: world.databaseURL)
            world.startRecovery()
            let before = PhotoDiagnostics.shared.counter("scopeRecovery.purgeIncomplete")

            if store.hasSuffix("journal") {
                let family = try [pendingURL, journal].map { try Data(contentsOf: $0) }
                try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
                    uid: world.uid, policy: world.policy, defaults: world.defaults)
                #expect(try [pendingURL, journal].map { try Data(contentsOf: $0) } == family)
            } else {
                #expect(
                    ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                        uid: world.uid, policy: world.policy, defaults: world.defaults),
                    "pending store: \(store)")
            }

            #expect(!FileManager.default.fileExists(atPath: world.databaseURL.path))
            #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
            #expect(PhotoDiagnostics.shared.counter("scopeRecovery.purgeIncomplete") == before)
        }
    }

    @Test func anAccountWithoutDataIsPurgedWithoutFailure() throws {
        let world = try World()
        defer { world.cleanUp() }

        #expect(
            ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func aBusySdkMetadataFileFailsThePurge() throws {
        let world = try World()
        defer { world.cleanUp() }
        let name = try #require(SDKMetadataStore.metadataFileNames(uid: world.uid).first)
        try Data([1]).write(to: world.policy.sdkCacheDirectory.appendingPathComponent(name))
        world.startRecovery()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: world.policy.sdkCacheDirectory.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: world.policy.sdkCacheDirectory.path)
        }

        #expect(
            !ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func theNextOpeningRetriesAPendingPurgeUntilItSucceeds() throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        world.startRecovery()
        #expect(
            !ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                uid: world.uid, policy: world.policy, defaults: world.defaults))

        // Still busy: the opening fails and the purge stays pending.
        #expect(throws: ScopeRecoveryPurgeIncompleteError.self) {
            try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
                uid: world.uid, policy: world.policy, defaults: world.defaults)
        }
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))

        world.releaseTheBusyEntry()
        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
        #expect(!FileManager.default.fileExists(atPath: world.busyEntry.path))
    }

    @Test func aMarkerLeftByACrashRetriesThePurgeInTheNextProcess() throws {
        let world = try World()
        defer { world.cleanUp() }
        LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        let leftover = LibraryDatabaseLocation.databaseURL(
            uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: leftover)
        // The crash came after the marker and before the purge: only the marker exists.
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: world.defaults)

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func withoutAPendingPurgeTheOpeningDeletesNothing() throws {
        let world = try World()
        defer { world.cleanUp() }
        LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        let database = LibraryDatabaseLocation.databaseURL(
            uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: database)

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: world.uid, policy: world.policy, defaults: world.defaults)

        #expect(FileManager.default.fileExists(atPath: database.path))
    }

    @Test func aPendingPurgeOfOneAccountDoesNotTouchAnother() throws {
        let world = try World()
        defer { world.cleanUp() }
        let other = UUID().uuidString
        LibraryDatabaseLocation.prepareAccountDirectory(uid: other, in: world.policy.libraryDatabaseBaseDirectory)
        let otherDatabase = LibraryDatabaseLocation.databaseURL(
            uid: other, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: otherDatabase)
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: world.defaults)

        try ProtonDriveBackendFactory.retryPendingScopeRecoveryPurge(
            uid: other, policy: world.policy, defaults: world.defaults)

        #expect(FileManager.default.fileExists(atPath: otherDatabase.path))
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func theTeardownStepThrowsOnAPartialPurgeAndSucceedsOtherwise() async throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        world.startRecovery()

        await #expect(throws: ScopeRecoveryPurgeIncompleteError.self) {
            try await ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecoveryOrThrow(
                uid: world.uid, policy: world.policy, defaults: world.defaults)
        }

        world.releaseTheBusyEntry()
        try await ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecoveryOrThrow(
            uid: world.uid, policy: world.policy, defaults: world.defaults)
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    /// Guard for unchanged behavior: sign-out and the deletion of local data wipe the preferences domain, so the marker
    /// ends with the account. It also passes without the fix.
    @Test func theSignOutPurgeRequestRemovesThePendingMarker() throws {
        let world = try World()
        defer { world.cleanUp() }
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: world.defaults)

        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: world.defaults, persistentDomainName: world.suiteName)

        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    @Test func theMarkerHoldsOnlySessionIdentifiers() throws {
        let world = try World()
        defer { world.cleanUp() }
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: world.defaults)

        let stored = world.defaults.dictionaryRepresentation().filter { $0.key == ScopeRecoveryPurgeMarker.defaultsKey }
        #expect(stored.count == 1)
        #expect(stored[ScopeRecoveryPurgeMarker.defaultsKey] as? [String] == [world.uid])
    }

    @Test func theDiagnosticsKeyIsStaticAndExported() {
        // A counter outside this list never reaches the support report.
        PhotoDiagnostics.shared.increment("scopeRecovery.purgeIncomplete")
        #expect((PhotoDiagnostics.shared.supportSnapshot().counters["scopeRecovery.purgeIncomplete"] ?? 0) >= 1)
    }

    // MARK: makeFacade runs the retry before the bridge opens

    /// The stand-in for the Drive SDK bridge: it counts its calls and always throws, so a test never reaches Proton.
    private struct BridgeOpened: Error, Equatable {}

    private func makeFacadeBeforeTheBridge(
        _ world: World, onBridge: () -> Void = {}
    ) async throws {
        _ = try await ProtonDriveBackendFactory.makeFacade(
            session: ProtonSession(uid: world.uid, accessToken: "", refreshToken: "", keyPassword: ""),
            store: SessionKeychainStore(service: "makefacade", account: "fixture", keychain: DenyingKeychainStore()),
            policy: world.policy,
            defaults: world.defaults,
            openBridge: { _, _, _ in
                onBridge()
                throw BridgeOpened()
            })
    }

    @Test func makeFacadeFailsWhileAPurgeStaysPendingAndNeverOpensTheBridge() async throws {
        let world = try World()
        defer { world.cleanUp() }
        try world.makeAccountDirectoryWithABusyEntry()
        world.startRecovery()
        var bridgeCalls = 0

        await #expect(throws: ScopeRecoveryPurgeIncompleteError.self) {
            try await makeFacadeBeforeTheBridge(world) { bridgeCalls += 1 }
        }

        #expect(bridgeCalls == 0)
        #expect(ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }

    /// The production overload reads the app's own preferences. The purge fails before the real bridge could start, so
    /// the test needs no network and no signed-in session.
    @Test func theProductionMakeFacadeFailsWhileAPurgeStaysPendingInTheAppPreferences() async throws {
        let world = try World()
        defer {
            ScopeRecoveryPurgeMarker.clear(uid: world.uid, defaults: .standard)
            world.cleanUp()
        }
        try world.makeAccountDirectoryWithABusyEntry()
        ScopeRecoveryPurgeMarker.mark(uid: world.uid, defaults: .standard)

        await #expect(throws: ScopeRecoveryPurgeIncompleteError.self) {
            _ = try await ProtonDriveBackendFactory.makeFacade(
                session: ProtonSession(uid: world.uid, accessToken: "", refreshToken: "", keyPassword: ""),
                store: SessionKeychainStore(
                    service: "makefacade", account: "fixture", keychain: DenyingKeychainStore()),
                policy: world.policy)
        }
    }

    @Test func makeFacadeRunsAPendingPurgeBeforeTheBridgeOpens() async throws {
        let world = try World()
        defer { world.cleanUp() }
        LibraryDatabaseLocation.prepareAccountDirectory(uid: world.uid, in: world.policy.libraryDatabaseBaseDirectory)
        try Data([1]).write(to: world.databaseURL)
        world.startRecovery()
        var bridgeCalls = 0
        var leftoverAtBridge: Bool?

        await #expect(throws: BridgeOpened.self) {
            try await makeFacadeBeforeTheBridge(world) {
                bridgeCalls += 1
                leftoverAtBridge = FileManager.default.fileExists(atPath: world.databaseURL.path)
            }
        }

        // The data of the lost scope was gone when the bridge opened, and the marker is cleared.
        #expect(bridgeCalls == 1)
        #expect(leftoverAtBridge == false)
        #expect(!ScopeRecoveryPurgeMarker.isPending(uid: world.uid, defaults: world.defaults))
    }
}
