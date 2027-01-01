import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import UploadCore

// Short reads for assertions. Production code uses the `…Read` and `completeEffectResult` forms, which keep the
// "incomplete" and "failed" answers apart from "empty".

extension PendingBackupManifestStore {
    enum LegacyExclusion {
        case shortcut
        case unsent(PhotoUID)
        case sent(PhotoUID)
        case unbound(PhotoUID)
        case removed(PhotoUID)
        /// Excluded again while the restore of the earlier decision had no answer.
        case restoring(PhotoUID)
    }

    /// Reopen real v2 rows from before local-only exclusions, without dispatching a request in the fixture.
    @discardableResult
    func seedLegacy(
        _ key: PendingSourceKey, _ work: LegacyExclusion, at date: Date,
        presentation: PendingPresentationMetadata? = nil, queue: Bool = true
    ) throws -> PendingSourceState {
        let request = PendingExclusionRequest(key: key, presentation: presentation)
        _ = try XCTUnwrap(exclude([request], at: date)?.first)
        let remote: PhotoUID?
        let due: Bool
        let sent: PendingSourceEffect?
        switch work {
        case .shortcut: (remote, due, sent) = (nil, false, nil)
        case .unsent(let photo): (remote, due, sent) = (photo, true, nil)
        case .sent(let photo), .unbound(let photo): (remote, due, sent) = (photo, true, .remoteTrash)
        case .removed(let photo): (remote, due, sent) = (photo, false, nil)
        case .restoring(let photo): (remote, due, sent) = (photo, true, .remoteRestore)
        }
        let connection = try storeConnection(self)
        try connection.withLock {
            let db = connection.database
            func execute(_ sql: String, bind: (OpaquePointer?) throws -> Void = { _ in }) throws {
                var statement: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw CocoaError(.fileReadUnknown)
                }
                defer { sqlite3_finalize(statement) }
                try connection.bindText(statement, 1, key.kind.rawValue)
                try connection.bindText(statement, 2, key.identifier)
                try bind(statement)
                XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            }
            try execute(
                """
                UPDATE source_state SET needs_queue_sync=?3, needs_remote_trash=?4, remote_volume_id=?5,
                  remote_link_id=?6, remote_trashed=?7, listed_in_trash=?8, remote_op=?9
                WHERE source_kind=?1 AND source_id=?2;
                """
            ) { stmt in
                sqlite3_bind_int(stmt, 3, queue ? 1 : 0)
                sqlite3_bind_int(stmt, 4, due ? 1 : 0)
                try connection.bindText(stmt, 5, remote?.volumeID)
                try connection.bindText(stmt, 6, remote?.nodeID)
                sqlite3_bind_int(stmt, 7, !due && remote != nil ? 1 : 0)
                sqlite3_bind_int(stmt, 8, remote == nil ? 1 : 0)
                try connection.bindText(stmt, 9, sent?.rawValue)
            }
            try execute("DELETE FROM remote_operation WHERE source_kind=? AND source_id=?;")
            let binding: String? =
                switch work {
                case .sent: "generation"
                case .restoring: "generation-1"
                default: nil
                }
            if let binding {
                try execute(
                    """
                    INSERT INTO remote_operation
                    SELECT source_kind, source_id, remote_op, remote_volume_id, remote_link_id, \(binding)
                    FROM source_state WHERE source_kind=? AND source_id=?;
                    """)
            }
        }
        return try XCTUnwrap(sourceState(for: key))
    }

    /// The handoffs of a complete reverse lookup; empty when the lookup is not complete.
    func handoffs(forRemoteLinkIDs linkIDs: [String]) -> [PendingHandoff] {
        guard case .complete(let handoffs) = handoffsRead(forRemoteLinkIDs: linkIDs) else { return [] }
        return handoffs
    }

    /// The rows that decode.
    func sourceStates() -> [PendingSourceState] {
        sourceStatesRead().states
    }

    /// Sources with an effect that is due by `date`.
    func dueSourceStates(by date: Date) -> [PendingSourceState] {
        dueSourceStatesRead(by: date).states
    }

    func dueActions(by date: Date) -> [PendingAction] {
        dueActionsRead(by: date).actions
    }

    /// True unless the completion failed.
    @discardableResult
    func completeEffect(
        _ effect: PendingSourceEffect,
        for key: PendingSourceKey,
        generation: Int64,
        remoteLinkID: String? = nil,
        at date: Date
    ) -> Bool {
        completeEffectResult(effect, for: key, generation: generation, remoteLinkID: remoteLinkID, at: date) != .failed
    }
}
