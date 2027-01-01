import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import UploadCore

final class PendingBackupHandoffChainTests: XCTestCase {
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
        XCTAssertFalse(state.listedInTrash)
        XCTAssertEqual(fixture.store.handoffs(forRemoteLinkIDs: [fixture.latest.nodeID]).map(\.key), [fixture.key])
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
