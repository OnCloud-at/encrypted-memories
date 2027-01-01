import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import UploadCore

final class PendingBackupHandoffChainTests: XCTestCase {
    func testReopeningOldDutiesKeepsEveryCommitAndNeverSelectsAnotherTarget() throws {
        for observation in [PendingTrashObservation.active, .removed, .absent] {
            let fixture = try PersistentHandoffChain()
            let source = try XCTUnwrap(fixture.state)
            // An earlier client stored an initial selection and several later commits.
            try fixture.record(fixture.middle, revision: 2)
            try fixture.record(fixture.latest, revision: 3)
            try fixture.reopen()
            let rows = try fixture.metadataRows()
            XCTAssertEqual(rows.count, 3)
            XCTAssertTrue(fixture.store.settlePriorTrash(source, observation: observation, at: fixture.date))
            try fixture.reopen()
            let saved = try XCTUnwrap(fixture.state)
            XCTAssertTrue(try fixture.metadataRows().isEmpty)
            XCTAssertFalse(saved.needsRemoteTrash)
            XCTAssertEqual(saved.remote, observation == .removed ? fixture.original : nil)
            XCTAssertNil(saved.remoteOperation)
            XCTAssertEqual(saved.remoteTrashed, observation == .removed)
            // A replay of the receipt after a crash must not recreate remote work.
            try fixture.record(fixture.latest, revision: 3)
            XCTAssertEqual(fixture.state, saved)
            XCTAssertTrue(fixture.store.dueSourceStates(by: .distantFuture).isEmpty)
            XCTAssertEqual(
                Set(fixture.store.unacknowledgedHandoffs().map(\.remote)),
                [fixture.original, fixture.middle, fixture.latest])
        }
    }

    func testNewExclusionNeverWritesDutiesEvenForASameRevisionReplacement() throws {
        let fixture = try PersistentHandoffChain(deleted: false)
        try fixture.record(fixture.middle, revision: 2)
        let request = PendingExclusionRequest(key: fixture.key, presentation: nil, revision: .init(rawValue: 2))
        let state = try XCTUnwrap(fixture.store.exclude([request], at: fixture.date)?.first)
        try fixture.record(fixture.latest, revision: 2)
        try fixture.reopen()
        XCTAssertTrue(try fixture.metadataRows().isEmpty)
        XCTAssertEqual(fixture.state, state)
        XCTAssertNil(state.remote)
        XCTAssertFalse(state.needsRemoteTrash)
        XCTAssertFalse(state.listedInTrash)
        XCTAssertEqual(fixture.store.handoffs(forRemoteLinkIDs: [fixture.latest.nodeID]).map(\.key), [fixture.key])
    }

    func testFutureMetadataWithoutASourceCannotBeRetiredByANewDelete() throws {
        let fixture = try PersistentHandoffChain(deleted: false)
        try fixture.raw { db in
            XCTAssertEqual(
                sqlite3_exec(
                    db, "INSERT INTO pending_info VALUES('\(fixture.metadataPrefix)v1:generation',9);", nil, nil, nil),
                SQLITE_OK)
        }
        let before = try fixture.metadataRows().map { $0.0 + "=" + $0.1 }
        XCTAssertNil(
            fixture.store.exclude(
                [PendingExclusionRequest(key: fixture.key, presentation: nil)],
                at: fixture.date))
        XCTAssertNil(fixture.state)
        XCTAssertEqual(try fixture.metadataRows().map { $0.0 + "=" + $0.1 }, before)
    }

    func testUnknownDutyMetadataRefusesRetirementButDoesNotLoseACommittedUpload() throws {
        for invalid in ["'future-format'", "1.5", "1000", "-1"] {
            let fixture = try PersistentHandoffChain()
            try fixture.record(fixture.middle, revision: 2)
            try fixture.raw { db in
                XCTAssertEqual(
                    sqlite3_exec(
                        db, "UPDATE pending_info SET value=\(invalid) WHERE key GLOB 'pending-trash:*:owed';", nil,
                        nil, nil), SQLITE_OK)
            }
            let before = try fixture.metadataRows()
            let state = try XCTUnwrap(fixture.state)
            try fixture.record(fixture.latest, revision: 3)
            XCTAssertNil(fixture.store.include([fixture.key], at: fixture.date))
            XCTAssertNil(
                fixture.store.exclude(
                    [PendingExclusionRequest(key: fixture.key, presentation: nil)],
                    at: fixture.date))
            XCTAssertFalse(fixture.store.settlePriorTrash(state, observation: .removed, at: fixture.date))
            XCTAssertEqual(fixture.state, state)
            XCTAssertEqual(try fixture.metadataRows().map { $0.0 + "=" + $0.1 }, before.map { $0.0 + "=" + $0.1 })
            XCTAssertEqual(fixture.store.handoffs(forRemoteLinkIDs: [fixture.latest.nodeID]).count, 1)
        }
    }

    func testMalformedAndFutureDutyKeysRefuseRetirementWithoutChangingMetadata() throws {
        for suffix in ["v2:generation", "v1:broken", "v1:dg==:Yg==:future", "v1:dg==::owed", "v1:@@:Yg==:owed"] {
            let fixture = try PersistentHandoffChain()
            try fixture.raw { db in
                let sql = "INSERT INTO pending_info(key,value) VALUES('\(fixture.metadataPrefix)\(suffix)',1);"
                XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
            }
            let before = try fixture.metadataRows().map { $0.0 + "=" + $0.1 }
            let state = fixture.state
            try fixture.record(fixture.middle, revision: 2)
            XCTAssertNil(fixture.store.include([fixture.key], at: fixture.date), suffix)
            XCTAssertNil(
                fixture.store.exclude(
                    [PendingExclusionRequest(key: fixture.key, presentation: nil)], at: fixture.date),
                suffix)
            XCTAssertEqual(fixture.state, state)
            XCTAssertEqual(try fixture.metadataRows().map { $0.0 + "=" + $0.1 }, before)
        }
    }

    func testMetadataOfAnotherSourceCannotRefuseThisSourcesHandoffOrRestore() throws {
        let fixture = try PersistentHandoffChain(identifier: "case-source-aa@")
        let otherPrefix =
            "pending-trash:" + Data(fixture.key.kind.rawValue.utf8).base64EncodedString() + ":"
            + Data("case-source-aaZ".utf8).base64EncodedString() + ":"
        XCTAssertNotEqual(fixture.metadataPrefix, otherPrefix)
        XCTAssertEqual(
            fixture.metadataPrefix.lowercased(), otherPrefix.lowercased(),
            "the fixture isolates case-sensitive source identity")
        try fixture.raw { db in
            let sql = "INSERT INTO pending_info(key,value) VALUES('\(otherPrefix)v2:generation',999);"
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        try fixture.record(fixture.middle, revision: 2)
        XCTAssertNotNil(fixture.store.include([fixture.key], at: fixture.date))
        XCTAssertEqual(try fixture.metadataRows().count, 1, "another source's unknown record stays intact")
    }

    func testAnInterruptedDutyReadRollsBackSettlementAndPreservesTheUpload() throws {
        let fixture = try PersistentHandoffChain()
        let before = try XCTUnwrap(fixture.state)
        try fixture.record(fixture.middle, revision: 2)
        try fixture.interruptDutyRead(number: 1) {
            XCTAssertFalse(fixture.store.settlePriorTrash(before, observation: .active, at: fixture.date))
        }
        try fixture.reopen()
        XCTAssertEqual(fixture.state, before)
        XCTAssertEqual(fixture.store.handoffs(forRemoteLinkIDs: [fixture.middle.nodeID]).count, 1)
        XCTAssertTrue(fixture.store.settlePriorTrash(before, observation: .active, at: fixture.date))
        XCTAssertTrue(try fixture.metadataRows().isEmpty)
    }

    func testNegativeSourceGenerationAndEmptyHandoffLinkAreRefused() throws {
        let fixture = try PersistentHandoffChain()
        XCTAssertEqual(
            fixture.store.recordHandoff(fixture.handoff(PhotoUID(volumeID: "", nodeID: ""), revision: 2)), .failed)
        try fixture.raw { db in
            XCTAssertEqual(
                sqlite3_exec(
                    db,
                    "DELETE FROM pending_info WHERE key GLOB 'pending-trash:*'; UPDATE source_state SET generation=-1;",
                    nil, nil, nil), SQLITE_OK)
        }
        XCTAssertEqual(fixture.store.recordHandoff(fixture.handoff(fixture.middle, revision: 2)), .failed)
        XCTAssertTrue(fixture.store.handoffs(forRemoteLinkIDs: [fixture.middle.nodeID]).isEmpty)
    }

    func testANonCanonicalBase64KeyCannotAuthorizeRetirement() throws {
        XCTAssertEqual(
            Data(base64Encoded: "Zh=="), Data("f".utf8),
            "the fixture reaches canonical validation after Base64 decoding")
        let fixture = try PersistentHandoffChain()
        try fixture.raw { db in
            XCTAssertEqual(
                sqlite3_exec(
                    db, "INSERT INTO pending_info VALUES('\(fixture.metadataPrefix)v1:Zh==:Yg==:owed',1);", nil, nil,
                    nil), SQLITE_OK)
        }
        try fixture.record(fixture.middle, revision: 2)
        XCTAssertNil(fixture.store.include([fixture.key], at: fixture.date))
    }

    func testRefusedRetirementRollsBackRestoreAndLaterDelete() throws {
        for restore in [true, false] {
            let fixture = try PersistentHandoffChain()
            try fixture.record(fixture.middle, revision: 2)
            let before = try XCTUnwrap(fixture.state)
            let rows = try fixture.metadataRows().map { $0.0 + "=" + $0.1 }
            try fixture.denyOnce(SQLITE_DELETE) {
                if restore {
                    XCTAssertNil(fixture.store.include([fixture.key], at: fixture.date))
                } else {
                    XCTAssertNil(
                        fixture.store.exclude(
                            [PendingExclusionRequest(key: fixture.key, presentation: nil)],
                            at: fixture.date))
                }
            }
            try fixture.reopen()
            XCTAssertEqual(fixture.state, before)
            XCTAssertEqual(try fixture.metadataRows().map { $0.0 + "=" + $0.1 }, rows)
        }
    }
}

private final class PersistentHandoffChain {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "persistent-handoff-chain-\(UUID().uuidString)", isDirectory: true)
    let date = Date(timeIntervalSince1970: 1_750_000_000)
    let key: PendingSourceKey
    let original = PhotoUID(volumeID: "vol", nodeID: "upload-A")
    let middle = PhotoUID(volumeID: "vol", nodeID: "upload-B")
    let latest = PhotoUID(volumeID: "vol", nodeID: "upload-C")
    var store: PendingBackupManifestStore
    var state: PendingSourceState? { store.sourceStateRead(for: key).state }
    var url: URL { directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName) }

    init(identifier: String = "persistent-asset", deleted: Bool = true) throws {
        key = PendingSourceKey(kind: .photoLibraryAsset, identifier: identifier)
        store = try XCTUnwrap(
            PendingBackupManifestStore(
                url: directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)))
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key, revision: UploadBackupRevision(rawValue: 1), remote: original, kind: .uploaded,
                    createdAt: date.addingTimeInterval(-20))), .recorded)
        guard deleted else { return }
        let source = try store.seedLegacy(key, .sent(original), at: date, queue: false)
        try raw { db in
            let prefix = metadataPrefix + "v1:"
            let sql = """
                INSERT INTO pending_info VALUES('\(prefix)generation', \(source.generation));
                INSERT INTO pending_info VALUES('\(prefix)dm9s:dXBsb2FkLUI=:owed', \(source.generation));
                INSERT INTO pending_info VALUES('\(prefix)dm9s:dXBsb2FkLUM=:completed', \(source.generation));
                """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
    }

    deinit {
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }

    func handoff(_ remote: PhotoUID, revision: Int64) -> PendingHandoff {
        PendingHandoff(
            key: key, revision: UploadBackupRevision(rawValue: revision), remote: remote, kind: .uploaded,
            createdAt: date.addingTimeInterval(Double(revision)))
    }

    func record(_ remote: PhotoUID, revision: Int64) throws {
        XCTAssertEqual(store.recordHandoff(handoff(remote, revision: revision)), .recorded)
    }

    func reopen() throws {
        store.close()
        store = try XCTUnwrap(PendingBackupManifestStore(url: url))
    }

    func raw(_ body: (OpaquePointer?) throws -> Void) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        try body(db)
    }

    func metadataRows() throws -> [(String, String)] {
        var rows: [(String, String)] = []
        try raw { db in
            var stmt: OpaquePointer?
            XCTAssertEqual(
                sqlite3_prepare_v2(
                    db, "SELECT key, quote(value) FROM pending_info WHERE key GLOB 'pending-trash:*' ORDER BY key;",
                    -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append(
                    (String(cString: sqlite3_column_text(stmt, 0)), String(cString: sqlite3_column_text(stmt, 1))))
            }
        }
        return rows
    }

    var metadataPrefix: String {
        "pending-trash:" + Data(key.kind.rawValue.utf8).base64EncodedString() + ":"
            + Data(key.identifier.utf8).base64EncodedString() + ":"
    }

    func interruptDutyRead(number: Int, body: () throws -> Void) throws {
        let connection = try storeConnection(store)
        let db = try XCTUnwrap(connection.database)
        let fault = PendingDutyReadFailure(db: db, number: number)
        let context = Unmanaged.passUnretained(fault).toOpaque()
        sqlite3_trace_v2(
            db, UInt32(SQLITE_TRACE_STMT),
            { _, context, statement, _ in
                guard let context, let statement, let sql = sqlite3_sql(OpaquePointer(statement)) else { return 0 }
                let fault = Unmanaged<PendingDutyReadFailure>.fromOpaque(context).takeUnretainedValue()
                sqlite3_progress_handler(fault.db, 0, nil, nil)
                if String(cString: sql).hasPrefix("SELECT key, value FROM pending_info") {
                    fault.reads += 1
                    if fault.reads == fault.number {
                        sqlite3_progress_handler(
                            fault.db, 1,
                            { context in
                                guard let context else { return 0 }
                                let fault = Unmanaged<PendingDutyReadFailure>.fromOpaque(context).takeUnretainedValue()
                                fault.fired = true
                                return 1
                            }, context)
                    }
                }
                return 0
            }, context)
        defer {
            sqlite3_trace_v2(db, 0, nil, nil)
            sqlite3_progress_handler(db, 0, nil, nil)
        }
        try body()
        XCTAssertTrue(fault.fired, "the intended duty read must be interrupted")
        XCTAssertTrue(connection.failuresAreTransient)
    }

    func denyOnce(_ operation: Int32, body: () throws -> Void) throws {
        var fired = false
        try withSQLiteAuthorization(
            in: store,
            authorizing: { action, table, _ in
                if !fired, action == operation, table == "pending_info" {
                    fired = true
                    return SQLITE_DENY
                }
                return SQLITE_OK
            },
            {
                try body()
                XCTAssertTrue(fired, "the fixture must refuse the intended metadata statement")
            }
        )
    }
}

private final class PendingDutyReadFailure {
    let db: OpaquePointer
    let number: Int
    var reads = 0
    var fired = false
    init(db: OpaquePointer, number: Int) {
        self.db = db
        self.number = number
    }
}
