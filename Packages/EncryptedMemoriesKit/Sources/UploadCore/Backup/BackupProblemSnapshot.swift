import Foundation

/// A backup keeps only the queue keys grouped by reason. Album reports and explicit bulk confirmations own their rows.
public struct BackupProblemSnapshot: Sendable {
    public enum Reason: Int, CaseIterable, Sendable {
        case actionNeeded, deletedInProton, incompleteInProton, waiting, notAvailable, other, hidden

        init(_ group: BackupPhotoGroup, state: UploadBackupSyncQueueState) {
            if state == .dismissedFailure || (group == .notAvailable && (state == .discovered || state == .checking)) {
                self = .hidden
                return
            }
            switch group {
            case .needsPerson: self = .actionNeeded
            case .deletedInProton: self = .deletedInProton
            case .incompleteInProton: self = .incompleteInProton
            case .notAvailable: self = .notAvailable
            case .other: self = .other
            case .waiting, .backedUp: self = .waiting
            }
        }
    }

    struct Index: Sendable {
        var keys: [Reason: [Int64]] = [:]
        var decisions = 0

        func page(
            in queue: UploadBackupSyncQueueManifestStore, range: Range<Int>, reason filter: Reason? = nil
        ) -> [Row]? {
            var ids: [(Int64, Reason)] = []
            var offset = 0
            for reason in Reason.allCases where filter == nil || reason == filter {
                guard let group = keys[reason] else { continue }
                let bounds = range.clamped(to: offset..<(offset + group.count))
                ids += group[(bounds.lowerBound - offset)..<(bounds.upperBound - offset)].map { ($0, reason) }
                offset += group.count
            }
            return queue.problemRows(ids)
        }
    }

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

    private var queue: UploadBackupSyncQueueManifestStore?
    private var index: Index?
    public var counts: [Reason: Int] { index?.keys.mapValues(\.count) ?? [:] }
    public var total: Int { index == nil ? rows.count : counts.values.reduce(0, +) }

    public static func listed(in queue: UploadBackupSyncQueueManifestStore) -> Self? {
        guard let index = queue.problemIndex(), let first = index.page(in: queue, range: 0..<200) else { return nil }
        var snapshot = Self(items: first.map(\.item))
        snapshot.index = index
        snapshot.queue = queue
        return snapshot
    }

    public let id = UUID()
    public let rows: [Row]
    public let revisionsBySource: [UploadSourceIdentity: Set<UploadBackupRevision>]
    /// Re-read the current photo on a tap. A newer edit, a different outcome or an unreadable row refuses the action.
    func currentRevisions(of item: BackupFailedItem) throws -> Set<UploadBackupRevision>? {
        guard let queue else { return [] }
        guard let source = item.source, let revision = item.revision else { return nil }
        let rows = try queue.decisionRows(kind: source.kind, identifiers: [source.identifier])
        guard rows.map(\.revision).max() == revision,
            case .found(let current) = try queue.decisionEntry(for: source, revision: revision),
            !current.state.isBackedUp, !current.state.isActive,
            !item.isHidden, BackupFailedItem(entry: current, forList: true) == item
        else { return nil }
        return Set(
            rows.filter { $0.source == source && [.failedPermanent, .sourceMissing, .failed].contains($0.state) }
                .map(\.revision))
    }

    public let decisionIssue: BackupIssueKind
    private let decisions: Int
    public var decisionCount: Int { index?.decisions ?? decisions }

    public init(
        items: [BackupFailedItem], decisionIssue: BackupIssueKind = .deletedElsewhere
    ) {
        let selection = BackupProblemPhotoSelection(items, decisionIssue: decisionIssue)
        self.decisionIssue = decisionIssue
        decisions = selection.items.filter { $0.issue == decisionIssue }.count
        revisionsBySource = selection.revisionsBySource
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
        // Bulk confirmation owns all sibling decisions but never the paged display or its transient row IDs.
        var decisions: [BackupFailedItem] = []
        var newerProblems = Set<UploadSourceIdentity>()
        var listedDecisions = Set<UploadSourceIdentity>()
        func collect(_ entry: UploadBackupSyncQueueEntry) {
            guard !newerProblems.contains(entry.source) else { return }
            if entry.waitsForDeletionQuestion {
                decisions.append(BackupFailedItem(entry: entry))
                listedDecisions.insert(entry.source)
            } else if !listedDecisions.contains(entry.source),
                BackupPhotoGroup.of(
                    state: entry.state, record: BackupIssueRecord.decode(entry.lastError),
                    sourceKind: entry.source.kind) != .notAvailable
            {
                newerProblems.insert(entry.source)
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
        return BackupProblemSnapshot(items: decisions)
    }

    /// A page of one reason always starts at the same queue key, even if an earlier photo has finished.
    func page(for reason: Reason, number: Int, size: Int) -> [Row]? {
        guard let queue, let index, (1...200).contains(size), let count = counts[reason],
            number >= 0, number <= (count - 1) / size
        else { return nil }
        let start = number * size
        return index.page(in: queue, range: start..<min(count, start + size), reason: reason)
    }

    /// The initial read already included the first page, including its check for an unexpectedly empty result.
    func firstPage(size: Int) -> Page? {
        guard index != nil else { return page(size: size) }
        let end = min(size, 200, total)
        return Page(rows: Array(rows.prefix(end)), next: end < total ? Cursor(snapshotID: id, offset: end) : nil)
    }

    public func page(after cursor: Cursor? = nil, size: Int = 200) -> Page? {
        let offset = cursor?.offset ?? 0
        guard size > 0, offset >= 0, offset <= total,
            cursor.map({ $0.snapshotID == id }) ?? true
        else { return nil }
        let end = offset + min(index == nil ? size : min(size, 200), total - offset)
        let page: [Row]
        if let queue, let index {
            guard let loaded = index.page(in: queue, range: offset..<end) else { return nil }
            page = loaded
        } else {
            page = Array(rows[offset..<end])
        }
        return Page(rows: page, next: end < total ? Cursor(snapshotID: id, offset: end) : nil)
    }
}
