import Foundation

/// Metadata for one complete read. Paging never reads the store again.
public struct BackupProblemSnapshot: Sendable {
    public struct Row: Identifiable, Equatable, Sendable {
        public enum ID: Hashable, Sendable {
            case decision(UploadSourceIdentity)
            case item(String)
        }
        public let id: ID
        public let item: BackupFailedItem
    }

    public struct Cursor: Equatable, Sendable {
        let snapshotID: UUID
        let offset: Int
    }

    public struct Page: Sendable {
        public let rows: [Row]
        public let next: Cursor?
    }

    public let id = UUID()
    public let rows: [Row]
    public let revisionsBySource: [UploadSourceIdentity: Set<UploadBackupRevision>]
    /// Every listed revision of a photo whose newest problem row stands for it in the list. A per-photo action applies
    /// to all of them, so an older revision cannot appear in its place.
    public let problemRevisionsBySource: [UploadSourceIdentity: Set<UploadBackupRevision>]
    public let decisionIssue: BackupIssueKind
    public let decisionCount: Int

    public init(
        items: [BackupFailedItem], decisionIssue: BackupIssueKind = .deletedElsewhere,
        problemRevisionsBySource: [UploadSourceIdentity: Set<UploadBackupRevision>] = [:]
    ) {
        let selection = BackupProblemPhotoSelection(items, decisionIssue: decisionIssue)
        self.decisionIssue = decisionIssue
        decisionCount = selection.items.filter { $0.issue == decisionIssue }.count
        revisionsBySource = selection.revisionsBySource
        self.problemRevisionsBySource = problemRevisionsBySource
        rows = selection.items.map { item in
            let identity: Row.ID
            if item.issue == decisionIssue, let source = item.source {
                identity = .decision(source)
            } else {
                identity = .item(item.id)
            }
            return Row(id: identity, item: item)
        }
    }

    public static func album(items: [BackupFailedItem]) -> BackupProblemSnapshot? {
        let snapshot = BackupProblemSnapshot(items: items, decisionIssue: .remoteDeletion)
        guard Set(snapshot.rows.map(\.id)).count == snapshot.rows.count else { return nil }
        return snapshot
    }

    enum CaptureEvent: String { case willRead, didRead, willBuild, didBuild }

    public static func backup(in queue: UploadBackupSyncQueueManifestStore) -> BackupProblemSnapshot? {
        capture(in: queue, onEvent: nil)
    }

    static func capture(
        in queue: UploadBackupSyncQueueManifestStore,
        onEvent: ((CaptureEvent) -> Void)?
    ) -> BackupProblemSnapshot? {
        guard queue.isOperational() else { return nil }
        let categories: [BackupIssueCategory] = [.userResolvable, .decision, .automatic, .permanent]
        var decisions: [BackupFailedItem] = []
        var other: [BackupIssueCategory: [BackupFailedItem]] = [:]
        // One row per photo: the newest problem revision stands for the photo; every listed revision is kept for its
        // actions. The rows come newest revision first.
        var listedPhotos: Set<UploadSourceIdentity> = []
        // Photos that a newer problem row other than a deletion decision stands for.
        var otherProblemPhotos: Set<UploadSourceIdentity> = []
        var revisions: [UploadSourceIdentity: Set<UploadBackupRevision>] = [:]
        func collect(_ entry: UploadBackupSyncQueueEntry) {
            // A photo that is no longer on the device or has a file type that cannot be backed up is no problem row. A
            // photo whose copy at Proton never became final is one: it is on the device and not backed up (#1733).
            let record = BackupIssueRecord.decode(entry.lastError)
            guard
                BackupPhotoGroup.of(state: entry.state, record: record, sourceKind: entry.source.kind) != .notAvailable
            else { return }
            let item = BackupFailedItem(entry: entry)
            if entry.endedDeletedInProton {
                // A photo that ended deleted in Proton Drive is listed like a photo that waits for the question, with
                // no cap. The store reads only its newest revision; Back Up Again is its one action.
                guard listedPhotos.insert(entry.source).inserted else { return }
                otherProblemPhotos.insert(entry.source)
                decisions.append(item)
                return
            }
            if item.issue == .deletedElsewhere {
                // The newest revision decides, as in the photo counts: an older decision of a photo that a newer problem
                // row already stands for is no second row. It shows once that newer row is settled.
                guard !otherProblemPhotos.contains(entry.source) else { return }
                decisions.append(item)
                // An older final row of the same photo does not get a second row.
                listedPhotos.insert(entry.source)
                return
            }
            revisions[entry.source, default: []].insert(entry.revision)
            guard listedPhotos.insert(entry.source).inserted else { return }
            otherProblemPhotos.insert(entry.source)
            if other[item.category, default: []].count < 200 {
                other[item.category, default: []].append(item)
            }
        }
        onEvent?(.willRead)
        do {
            // A list that a failed read cut short is no snapshot: a bulk action would miss the rest (#1004 B2).
            try queue.decisionForEachListedEntry { entry in
                #if canImport(ObjectiveC)
                    autoreleasepool { collect(entry) }
                #else
                    collect(entry)
                #endif
                return true
            }
        } catch {
            return nil
        }
        onEvent?(.didRead)
        guard queue.isOperational() else { return nil }
        onEvent?(.willBuild)
        defer { onEvent?(.didBuild) }
        var items = decisions + categories.flatMap { other[$0] ?? [] }.prefix(200)
        items.sort { lhs, rhs in
            let left = categories.firstIndex(of: lhs.category) ?? categories.count
            let right = categories.firstIndex(of: rhs.category) ?? categories.count
            if left != right { return left < right }
            if lhs.revision != rhs.revision {
                return (lhs.revision?.rawValue ?? Int64.min) > (rhs.revision?.rawValue ?? Int64.min)
            }
            return lhs.id < rhs.id
        }
        return BackupProblemSnapshot(items: items, problemRevisionsBySource: revisions)
    }

    public func page(after cursor: Cursor? = nil, size: Int = 200) -> Page? {
        let offset = cursor?.offset ?? 0
        guard size > 0, offset >= 0, offset <= rows.count,
            cursor.map({ $0.snapshotID == id }) ?? true
        else { return nil }
        let end = offset + min(size, rows.count - offset)
        return Page(rows: Array(rows[offset..<end]), next: end < rows.count ? Cursor(snapshotID: id, offset: end) : nil)
    }
}
