import AlbumSyncCore
import Foundation
import PhotosCore
import SQLite3
import Testing
import UploadCore

@testable import ProtonDriveBackend

@Suite struct ScopeRecoveryPurgeTests {
    @Test func scopeRecoveryKeepsExclusionsAndRemovesRemoteWork() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("scope-recovery-purge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = ProtonDriveBackendPolicy(
            sdkCacheDirectory: root.appendingPathComponent("sdk", isDirectory: true),
            libraryDatabaseBaseDirectory: root.appendingPathComponent("library", isDirectory: true))
        // An own account identifier: tests that run at the same time post for their own accounts.
        let uid = UUID().uuidString
        try FileManager.default.createDirectory(at: policy.sdkCacheDirectory, withIntermediateDirectories: true)
        for name in SDKMetadataStore.metadataFileNames(uid: uid) {
            try Data([1]).write(to: policy.sdkCacheDirectory.appendingPathComponent(name))
        }
        let base = policy.libraryDatabaseBaseDirectory
        let directory = LibraryDatabaseLocation.prepareAccountDirectory(uid: uid, in: base)
        let search = directory.appendingPathComponent(SmartSearchLocalFiles.productionDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: search, withIntermediateDirectories: true)
        let faceDatabase = SmartSearchLocalFiles.faceDatabase
        let retainedSearchFiles = [
            SmartSearchLocalFiles.stateFile, faceDatabase, faceDatabase + "-wal", faceDatabase + "-shm",
            faceDatabase + "-journal",
        ].map { search.appendingPathComponent($0) }
        for file in retainedSearchFiles { try Data([7]).write(to: file) }
        let discarded = [
            LibraryDatabaseLocation.databaseURL(uid: uid, in: base),
            directory.appendingPathComponent(AlbumSyncMappingStore.databaseFileName),
            search.appendingPathComponent("ml-search-index-v1.sqlite"),
            search.appendingPathComponent("ml-derived-index-v1.sqlite"),
        ]
        for url in discarded { try Data([1]).write(to: url) }
        let hiddenStore = OnThisDaySealedHiddenStore(accountDirectory: directory, accountID: uid, keyPassword: "key")
        let seenStore = OnThisDaySealedSeenStore(accountDirectory: directory, accountID: uid, keyPassword: "key")
        var hidden = OnThisDayHiddenSet()
        hidden.hide(
            PhotoUID(volumeID: "volume", nodeID: "node"), capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
            at: Date())
        #expect(hiddenStore.save(hidden, forAccount: uid))
        #expect(seenStore.save(OnThisDaySeenRecord(dayID: "d"), forAccount: uid))
        let pendingURL = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        let excluded = PendingSourceKey(kind: .photoLibraryAsset, identifier: "excluded-photo")
        let included = PendingSourceKey(kind: .fileURL, identifier: "included-file")
        let oldPhoto = PhotoUID(volumeID: "old-volume", nodeID: "old-photo")
        let revision = UploadBackupRevision(rawValue: 1)
        let date = Date(timeIntervalSinceReferenceDate: 1)
        let pending = try #require(PendingBackupManifestStore(url: pendingURL))
        try #require(
            pending.recordHandoff(
                PendingHandoff(key: excluded, revision: revision, remote: oldPhoto, kind: .uploaded, createdAt: date),
                allowsExcluded: false) != .failed)
        try #require(
            pending.exclude([.init(key: excluded, presentation: nil, revision: revision)], at: date)?.count == 1)
        try #require(pending.exclude([.init(key: included, presentation: nil)], at: date)?.count == 1)
        try #require(pending.include([included], at: date)?.first?.desired == .included)
        try #require(pending.recordUploadEvidence(included, revision: revision, at: date))
        try #require(pending.addAlbumIntent(included, albumID: "old-album", at: date))
        try #require(pending.recordSavedFromApp(localIdentifier: "saved-photo", remote: oldPhoto, at: date))
        pending.close()
        try withScopeRecoveryDatabase(at: pendingURL) { db in
            try #require(
                sqlite3_exec(
                    db,
                    """
                    UPDATE source_state SET needs_remote_restore=1, remote_trashed=1, attempts=4,
                        remote_op='remoteTrash', remote_volume_id='old-volume', remote_link_id='old-photo',
                        needs_remote_trash=1, next_attempt_at=updated_at+120, listed_in_trash=1 WHERE desired='excluded';
                    INSERT INTO remote_operation
                    SELECT source_kind, source_id, remote_op, remote_volume_id, remote_link_id, generation
                    FROM source_state WHERE desired='excluded';
                    """, nil, nil, nil) == SQLITE_OK)
            // A read transaction keeps the WAL and shared-memory file live through the sweep.
            try #require(sqlite3_exec(db, "BEGIN; SELECT desired FROM source_state;", nil, nil, nil) == SQLITE_OK)
            for suffix in ["-wal", "-shm"] {
                try #require(FileManager.default.fileExists(atPath: pendingURL.path + suffix))
            }

            let journal = URL(fileURLWithPath: pendingURL.path + "-journal")
            let purge = DriveSDKBridge.purgeMetadataForScopeRecovery(uid: uid, policy: policy) {
                try? Data().write(to: journal)
                return FileManager.default.fileExists(atPath: journal.path)
            }
            try #require(purge)
            #expect(FileManager.default.fileExists(atPath: journal.path))

            for suffix in ["-wal", "-shm"] {
                #expect(FileManager.default.fileExists(atPath: pendingURL.path + suffix), "missing \(suffix)")
            }
        }

        #expect(hiddenStore.record(forAccount: uid) == .found(hidden))
        #expect(seenStore.record(forAccount: uid) == .absent)
        for url in discarded { #expect(!FileManager.default.fileExists(atPath: url.path)) }
        for file in retainedSearchFiles { #expect(try Data(contentsOf: file) == Data([7])) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: policy.sdkCacheDirectory.path).isEmpty)
        let recoveredPending = try #require(PendingBackupManifestStore(url: pendingURL))
        let choice = try #require(recoveredPending.sourceState(for: excluded))
        #expect(choice.desired == .excluded)
        #expect(choice.remote == nil)
        #expect(choice.remoteOperation == nil)
        #expect(!choice.needsQueueSync)
        #expect(!choice.needsRemoteRestore)
        #expect(!choice.remoteTrashed)
        #expect(!choice.listedInTrash)
        #expect(choice.attempts == 0)
        #expect(choice.nextAttemptAt == choice.updatedAt)
        #expect(recoveredPending.sourceStateRead(for: included) == .readable(nil))
        #expect(recoveredPending.handoffRead(for: excluded, revision: revision) == .readable(nil))
        #expect(recoveredPending.evidenceRevisions().isEmpty)
        #expect(recoveredPending.actionsRead().actions.isEmpty)
        #expect(recoveredPending.savedFromAppIdentifiers() == [])
        for volume in [oldPhoto.volumeID, "new-volume"] {
            let currentPhoto = PhotoUID(volumeID: volume, nodeID: "current-photo")
            let handoff = PendingHandoff(
                key: excluded, revision: revision, remote: currentPhoto, kind: .deduplicated, createdAt: date)
            #expect(recoveredPending.recordHandoff(handoff, allowsExcluded: false) == .failed)
        }
        recoveredPending.close()
        try expectNoRemoteOperations(at: pendingURL)

        let defaults = try #require(UserDefaults(suiteName: uid))
        defer { defaults.removePersistentDomain(forName: uid) }
        BackupLocalDataPurge.requestPurgeOnSignOut(defaults: defaults)
        let claim = BackupLocalDataPurge.claimSignOutPurge(defaults: defaults, roots: [directory])
        #expect(claim?.perform(defaults: defaults).succeeded == true)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    private func expectNoRemoteOperations(at url: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        var operations: OpaquePointer?
        defer { sqlite3_finalize(operations) }
        let query = """
            SELECT 1 FROM remote_operation
            UNION ALL SELECT 1 FROM pending_info WHERE key<>'schema';
            """
        try #require(sqlite3_prepare_v2(db, query, -1, &operations, nil) == SQLITE_OK)
        #expect(sqlite3_step(operations) == SQLITE_DONE)
        var target: OpaquePointer?
        defer { sqlite3_finalize(target) }
        try #require(
            sqlite3_prepare_v2(
                db, "SELECT remote_volume_id, remote_link_id FROM source_state;", -1, &target, nil) == SQLITE_OK)
        try #require(sqlite3_step(target) == SQLITE_ROW)
        #expect(sqlite3_column_type(target, 0) == SQLITE_NULL, "old remote volume survived")
        #expect(sqlite3_column_type(target, 1) == SQLITE_NULL, "old remote link survived")
        #expect(sqlite3_step(target) == SQLITE_DONE)
    }
}

func withScopeRecoveryDatabase(at url: URL, _ body: (OpaquePointer) throws -> Void) throws {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    try #require(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
    try body(#require(handle))
}
