import Foundation
import PhotosCore
import UploadCore

public extension AlbumSyncBackupReport {
    /// Reads the current album scratch queue, including respected remote deletions and photos that still wait.
    static func read(
        from queue: UploadBackupSyncQueueManifestStore, localIdentifiers: [String]
    ) throws -> AlbumSyncBackupReport {
        guard queue.isOperational() else { throw AlbumSyncError.mappingStoreUnavailable }
        let requested = Set(localIdentifiers)
        var summary = UploadBackupSyncQueueSummary()
        var problems: [String: BackupFailedItem] = [:]
        // Complete reads only: a photo missing from a cut-short problem list would count as fully backed up.
        let rows: [UploadBackupQueueRowState]
        do {
            try queue.decisionForEachProblemEntry { entry in
                if entry.source.kind == .photoLibraryAsset, requested.contains(entry.source.identifier),
                    problems[entry.source.identifier] == nil
                {
                    problems[entry.source.identifier] = BackupFailedItem(entry: entry)
                }
                return true
            }
            rows = try queue.decisionRows(kind: .photoLibraryAsset, identifiers: requested)
        } catch {
            throw AlbumSyncError.mappingStoreUnavailable
        }
        var filenames: [String: String] = [:]
        for row in rows {
            summary.include(row.state)
            let id = row.source.identifier
            // A photo can wait without a problem row, for example while its pending record cannot be read. An earlier
            // copy in Proton must not make the album complete then.
            if (row.state == .discovered && problems[id] == nil)
                || (row.state == .skippedRemoteDeletion
                    && (problems[id] == nil || row.source.resource == .primary))
            {
                let lookup: StoreLookup<UploadBackupSyncQueueEntry>
                do {
                    lookup = try queue.decisionEntry(for: row.source, revision: row.revision)
                } catch {
                    throw AlbumSyncError.mappingStoreUnavailable
                }
                switch lookup {
                case .found(let entry): problems[id] = BackupFailedItem(entry: entry)
                // An absent row left the queue after the state read, so the report would miss its problem.
                case .absent, .unknown: throw AlbumSyncError.mappingStoreUnavailable
                }
            }
            if !row.originalFilename.isEmpty, row.source.resource == .primary || filenames[id] == nil {
                filenames[id] = row.originalFilename
            }
        }
        guard queue.isOperational() else { throw AlbumSyncError.mappingStoreUnavailable }
        return AlbumSyncBackupReport(
            total: summary.total, backedUp: summary.resolved, failed: summary.failed,
            sourceMissing: summary.sourceMissing, skippedRemoteDeletion: summary.skippedRemoteDeletions,
            problems: problems, filenames: filenames)
    }
}
