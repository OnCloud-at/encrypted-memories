import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import UploadCore

final class PendingRemoteOperationOwnershipTests: XCTestCase {
    private var directory: URL!
    private var store: PendingBackupManifestStore!
    private let key = PendingSourceKey(kind: .photoLibraryAsset, identifier: "operation-owner")
    private let first = PhotoUID(volumeID: "photos", nodeID: "first")
    private let second = PhotoUID(volumeID: "photos", nodeID: "second")
    private let date = Date(timeIntervalSince1970: 1_750_000_000)
    private var url: URL { directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName) }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try XCTUnwrap(PendingBackupManifestStore(url: url))
    }

    override func tearDownWithError() throws {
        store.close()
        try FileManager.default.removeItem(at: directory)
    }

    private func reopen() throws {
        store.close()
        store = try XCTUnwrap(PendingBackupManifestStore(url: url))
    }

    func testQueueCompletionKeepsItsIndependentRemoteOperationBinding() throws {
        let excluded = try store.seedLegacy(key, .sent(first), at: date)
        XCTAssertEqual(store.beginRestore(for: [excluded]), [], "an excluded decision cannot restore")
        XCTAssertTrue(store.completeEffect(.queueSync, for: key, generation: excluded.generation, at: date))
        let current = try XCTUnwrap(store.sourceState(for: key))
        XCTAssertFalse(current.needsQueueSync)
        XCTAssertEqual(current.remoteOperation, .remoteTrash)
        let connection = try storeConnection(store!)
        connection.withLock {
            var stmt: OpaquePointer?
            XCTAssertEqual(
                sqlite3_prepare_v2(connection.database, "SELECT count(*) FROM remote_operation;", -1, &stmt, nil),
                SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            XCTAssertEqual(sqlite3_column_int(stmt, 0), 1)
        }
    }

    func testOlderObservationAndCompletionCannotChangeANewerLocalExclusion() throws {
        let old = try store.seedLegacy(key, .sent(first), at: date)
        let request = PendingExclusionRequest(key: key, presentation: nil)
        let next = try XCTUnwrap(store.exclude([request], at: date)?.first)
        try reopen()
        XCTAssertTrue(store.settlePriorTrash(old, observation: .removed, at: date))
        XCTAssertTrue(
            store.completeEffect(
                .remoteTrash, for: key, generation: old.generation, remoteLinkID: first.nodeID, at: date))
        XCTAssertEqual(store.sourceState(for: key), next)
        XCTAssertNil(next.remoteOperation)
        XCTAssertEqual(next.remote, first)
        XCTAssertFalse(next.needsRemoteTrash)
    }

    func testOlderTargetCompletionKeepsTheNewTargetsInFlightOperationAfterReopen() throws {
        let old = try store.seedLegacy(key, .sent(first), at: date)
        _ = store.include([key], at: date)
        let newer = try store.seedLegacy(key, .sent(second), at: date)
        try reopen()
        let before = try XCTUnwrap(store.sourceState(for: key))

        XCTAssertTrue(
            store.completeEffect(
                .remoteTrash, for: key, generation: old.generation, remoteLinkID: first.nodeID, at: date))

        XCTAssertEqual(
            store.sourceState(for: key), before, "an old acknowledgement cannot clear the newer in-flight trash")
        XCTAssertTrue(
            store.completeEffect(
                .remoteTrash, for: key, generation: newer.generation, remoteLinkID: second.nodeID, at: date))
        XCTAssertNil(store.sourceState(for: key)?.remoteOperation)
        XCTAssertTrue(try XCTUnwrap(store.sourceState(for: key)).remoteTrashed)
    }

    func testOlderGenerationCompletionKeepsANewerOperationForTheSamePhoto() throws {
        let old = try store.seedLegacy(key, .sent(first), at: date)
        _ = store.include([key], at: date)
        try store.seedLegacy(key, .sent(first), at: date)
        try reopen()
        let before = try XCTUnwrap(store.sourceState(for: key))
        XCTAssertTrue(store.deferEffects(for: key, at: date, generation: old.generation))
        XCTAssertEqual(store.sourceState(for: key), before)

        XCTAssertTrue(
            store.completeEffect(
                .remoteTrash, for: key, generation: old.generation, remoteLinkID: first.nodeID, at: date))

        XCTAssertEqual(store.sourceState(for: key), before)
    }

    func testWrongPhotoCompletionCannotClearAnOperationInTheSameGeneration() throws {
        let current = try store.seedLegacy(key, .sent(first), at: date)
        let before = try XCTUnwrap(store.sourceState(for: key))

        XCTAssertTrue(
            store.completeEffect(
                .remoteTrash, for: key, generation: current.generation, remoteLinkID: second.nodeID, at: date))

        XCTAssertEqual(store.sourceState(for: key), before)
        let connection = try storeConnection(store!)
        for change in ["remote_volume_id='other'", "remote_volume_id='photos', remote_link_id='other'"] {
            connection.withLock {
                let sql = "UPDATE remote_operation SET \(change);"
                XCTAssertEqual(sqlite3_exec(connection.database, sql, nil, nil, nil), SQLITE_OK)
            }
            XCTAssertFalse(store.settlePriorTrash(before, observation: .removed, at: date))
            XCTAssertNil(store.include([key], at: date))
            XCTAssertEqual(store.sourceState(for: key), before)
        }
        connection.withLock {
            XCTAssertEqual(sqlite3_exec(connection.database, "DELETE FROM remote_operation;", nil, nil, nil), SQLITE_OK)
        }
        XCTAssertTrue(store.settlePriorTrash(before, observation: .removed, at: date))
        let local = try XCTUnwrap(store.sourceState(for: key))
        XCTAssertNil(local.remote)
        XCTAssertFalse(local.remoteTrashed)
        XCTAssertFalse(local.needsRemoteTrash)
    }

    func testWrongEffectCompletionCannotClearAnOperationForTheSamePhotoAndGeneration() throws {
        let current = try store.seedLegacy(key, .sent(first), at: date)
        let before = try XCTUnwrap(store.sourceState(for: key))

        XCTAssertTrue(
            store.completeEffect(
                .remoteRestore, for: key, generation: current.generation, remoteLinkID: first.nodeID, at: date))

        XCTAssertEqual(store.sourceState(for: key), before)
    }

    func testRefusedOperationBindingRollsBackTheDispatchMarker() throws {
        try store.seedLegacy(key, .removed(first), at: date)
        let current = try XCTUnwrap(store.include([key], at: date)?.first)
        try withSQLiteAuthorization(
            in: store!,
            authorizing: { action, table, _ in
                action == SQLITE_INSERT && table == "remote_operation" ? SQLITE_DENY : SQLITE_OK
            },
            {
                XCTAssertNil(store.beginRestore(for: [current]))

                XCTAssertNil(
                    store.sourceState(for: key)?.remoteOperation, "an unbound operation must never be dispatched")
            }
        )
    }

    func testUnreadableOrMalformedBindingNeverAuthorizesACompletion() throws {
        for assignment in [
            "effect='future'", "effect='queueSync'", "effect=CAST(X'72656d6f746554726173680078' AS TEXT)",
            "remote_volume_id=CAST(X'ff' AS TEXT)", "remote_link_id=CAST(X'66697273740078' AS TEXT)",
            "generation='unknown'",
        ] {
            let current = try store.seedLegacy(key, .sent(first), at: date)
            let before = try XCTUnwrap(store.sourceState(for: key))
            let connection = try storeConnection(store!)
            connection.withLock {
                XCTAssertEqual(
                    sqlite3_exec(connection.database, "UPDATE remote_operation SET \(assignment);", nil, nil, nil),
                    SQLITE_OK)
            }

            XCTAssertFalse(
                store.completeEffect(
                    .remoteTrash, for: key, generation: current.generation, remoteLinkID: first.nodeID, at: date),
                assignment)
            XCTAssertFalse(store.settlePriorTrash(before, observation: .removed, at: date), assignment)

            XCTAssertEqual(store.sourceState(for: key), before, assignment)
        }
    }

    func testARefusedBindingReadOrDeleteRollsBackCompletion() throws {
        for action in [SQLITE_READ, SQLITE_DELETE] {
            let current = try store.seedLegacy(key, .sent(first), at: date)
            let before = try XCTUnwrap(store.sourceState(for: key))
            var hit = false
            try withSQLiteAuthorization(
                in: store!,
                authorizing: { operation, table, _ in
                    if !hit, operation == action, table == "remote_operation" {
                        hit = true
                        return SQLITE_DENY
                    }
                    return SQLITE_OK
                },
                {
                    let result = store.completeEffect(
                        .remoteTrash, for: key, generation: current.generation, remoteLinkID: first.nodeID, at: date)
                    XCTAssertFalse(result)
                }
            )

            XCTAssertTrue(hit)
            XCTAssertEqual(store.sourceState(for: key), before)
            try reopen()
        }
    }

    private final class BindingStepFault {
        let database: OpaquePointer
        var readingBinding = false
        var interrupted = false
        init(_ database: OpaquePointer) { self.database = database }
    }

    func testAnInterruptedBindingStepCannotBecomeLegacyAbsence() throws {
        let current = try store.seedLegacy(key, .sent(first), at: date)
        let before = try XCTUnwrap(store.sourceState(for: key))
        let connection = try storeConnection(store!)
        let fault = BindingStepFault(try XCTUnwrap(connection.database))
        let context = Unmanaged.passRetained(fault)
        connection.withLock {
            sqlite3_trace_v2(
                connection.database, UInt32(SQLITE_TRACE_STMT),
                { _, context, statement, _ in
                    guard let context, let statement, let sql = sqlite3_sql(OpaquePointer(statement)) else { return 0 }
                    Unmanaged<BindingStepFault>.fromOpaque(context).takeUnretainedValue().readingBinding =
                        String(cString: sql).hasPrefix("SELECT effect,")
                    return 0
                }, context.toOpaque())
            sqlite3_progress_handler(
                connection.database, 1,
                { context in
                    let fault = Unmanaged<BindingStepFault>.fromOpaque(context!).takeUnretainedValue()
                    guard fault.readingBinding, !fault.interrupted else { return 0 }
                    fault.interrupted = true
                    sqlite3_progress_handler(fault.database, 0, nil, nil)
                    return 1
                }, context.toOpaque())
        }
        defer {
            connection.withLock {
                sqlite3_trace_v2(connection.database, 0, nil, nil)
                sqlite3_progress_handler(connection.database, 0, nil, nil)
            }
            context.release()
        }
        XCTAssertFalse(
            store.completeEffect(
                .remoteTrash, for: key, generation: current.generation, remoteLinkID: first.nodeID, at: date))
        XCTAssertTrue(fault.interrupted, "the binding SELECT itself must be interrupted")
        XCTAssertEqual(store.sourceState(for: key), before)
    }

    func testARefusedBindingDeleteRollsBackAConfirmedRestoreRecheck() throws {
        try store.seedLegacy(key, .sent(first), at: date)
        let included = try XCTUnwrap(store.includeRestoredInProton([key], confirmedRemotes: [first], at: date)?.first)
        try withSQLiteAuthorization(
            in: store!,
            authorizing: { action, table, _ in
                action == SQLITE_DELETE && table == "remote_operation" ? SQLITE_DENY : SQLITE_OK
            },
            {
                let result = store.finishRestoreRecheck(included, outcome: .completed, at: date)
                XCTAssertFalse(result)
            }
        )
        XCTAssertEqual(store.sourceState(for: key), included)
    }

    func testAConfirmedRestoreRecheckClearsTheOperationBindingWithItsMarker() throws {
        try store.seedLegacy(key, .sent(first), at: date)
        let included = try XCTUnwrap(store.includeRestoredInProton([key], confirmedRemotes: [first], at: date)?.first)

        XCTAssertTrue(store.finishRestoreRecheck(included, outcome: .completed, at: date))

        XCTAssertNil(store.sourceState(for: key)?.remoteOperation)
        let connection = try storeConnection(store!)
        connection.withLock {
            var stmt: OpaquePointer?
            XCTAssertEqual(
                sqlite3_prepare_v2(connection.database, "SELECT count(*) FROM remote_operation;", -1, &stmt, nil),
                SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            XCTAssertEqual(sqlite3_column_int(stmt, 0), 0)
        }
    }
}
