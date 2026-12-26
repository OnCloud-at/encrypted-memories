import Foundation

/// A backup keeps compact queue keys grouped by cause. Album reports own their rows.
public struct BackupProblemSnapshot: Sendable {
    public enum Reason: Int, CaseIterable, Sendable {
        case actionNeeded, deletedInProton, incompleteInProton, waiting, notAvailable, other, hidden

        init(_ group: BackupPhotoGroup, state: UploadBackupSyncQueueState) {
            if state == .dismissedFailure {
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

    public struct Cause: Hashable, Sendable {
        public let reason: Reason
        public let text: String
        public let actions: [BulkPhotoActionRunner.Action]

        init(_ item: BackupFailedItem, reason: Reason) {
            self.reason = reason
            text = item.reason
            if item.offersKeepDeleted {
                actions = [.backUpAgain, .keepDeleted]
            } else if item.offersBackUpAgain {
                actions = [.backUpAgain]
            } else if item.isHidden {
                actions = [.show]
            } else if item.isDismissable {
                actions = [.hide]
            } else {
                actions = []
            }
        }
    }

    /// SQLite can reuse a row ID. Verify its source, revision and outcome before displaying or acting on a page.
    public struct Key: Hashable, Sendable {
        let row: Int64
        let version: Int
        init(
            _ row: Int64, source: UploadSourceIdentity, revision: Int64, state: UploadBackupSyncQueueState,
            error: String?
        ) {
            self.row = row
            var hash = Hasher()
            hash.combine(source)
            hash.combine(revision)
            hash.combine(state.rawValue)
            hash.combine(error)
            version = hash.finalize()
        }
    }

    struct Index: Sendable {
        var keys: [Cause: [Key]] = [:]
        var retry: [Cause: Date] = [:]
        var siblings: [UploadSourceIdentity: Set<UploadBackupRevision>] = [:]
        var causes: [Cause] {
            keys.keys.sorted {
                if $0.reason != $1.reason { return $0.reason.rawValue < $1.reason.rawValue }
                let a = keys[$0]?.count ?? 0
                let b = keys[$1]?.count ?? 0
                if a != b { return a < b }
                return $0.text < $1.text
            }
        }

        func slice(_ range: Range<Int>, reason filter: Reason? = nil) -> [Key] {
            var ids: [Key] = []
            var offset = 0
            for cause in causes where filter == nil || cause.reason == filter {
                guard let group = keys[cause] else { continue }
                let bounds = range.clamped(to: offset..<(offset + group.count))
                ids += group[(bounds.lowerBound - offset)..<(bounds.upperBound - offset)]
                offset += group.count
            }
            return ids
        }
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public enum ID: Hashable, Sendable {
            case decision(UploadSourceIdentity)
            case item(String)
        }
        public let id: ID
        public let item: BackupFailedItem
        public internal(set) var key: Key?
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
    public var counts: [Reason: Int] {
        causes.reduce(into: [:]) { $0[$1.reason, default: 0] += count($1) }
    }
    public var causes: [Cause] { index?.causes ?? [] }
    public func remaining(_ selection: [Key: Cause]) -> [Key: Cause] {
        guard !selection.isEmpty, let index else { return [:] }
        var result: [Key: Cause] = [:]
        for (cause, keys) in index.keys {
            for key in keys where selection[key] == cause { result[key] = cause }
        }
        return result
    }
    public func count(_ cause: Cause) -> Int { index?.keys[cause]?.count ?? 0 }
    public func nextAttempt(_ cause: Cause) -> Date? { index?.retry[cause] }

    public func rows(_ cause: Cause, range: Range<Int>) -> [Row]? {
        guard let queue, let keys = index?.keys[cause], range.lowerBound >= 0, range.upperBound <= keys.count,
            range.count <= 200
        else { return nil }
        return queue.problemRows(Array(keys[range]))
    }

    public func targets(_ action: BulkPhotoActionRunner.Action, selected: Set<Key>? = nil) -> Self? {
        guard var index else { return nil }
        index.keys = index.keys.filter { $0.key.actions.contains(action) }
        if let selected {
            index.keys = index.keys.mapValues { $0.filter(selected.contains) }.filter { !$0.value.isEmpty }
        }
        guard !index.keys.isEmpty else { return nil }
        var result = self
        result.index = index
        return result
    }

    package func belongs(to store: (any UploadBackupSyncQueueStore & AnyObject)?) -> Bool { queue === store }

    func changeNotices(_ range: Range<Int>, hide: Bool) -> Int? {
        guard let queue, let index else { return nil }
        return queue.changeNotices(index.slice(range), hide: hide)
    }

    public func revisions(for item: BackupFailedItem) -> Set<UploadBackupRevision>? {
        guard let revision = item.revision, let source = item.source else { return nil }
        return index?.siblings[source] ?? [revision]
    }
    public var total: Int { index == nil ? rows.count : counts.values.reduce(0, +) }

    public static func listed(in queue: UploadBackupSyncQueueManifestStore) -> Self? {
        guard let index = queue.problemIndex(), let first = queue.problemRows(index.slice(0..<200)) else { return nil }
        var snapshot = Self(items: [])
        snapshot.rows = first
        snapshot.index = index
        snapshot.queue = queue
        return snapshot
    }

    public let id = UUID()
    public private(set) var rows: [Row]
    /// Re-read the current photo on a tap. A newer edit, a different outcome or an unreadable row refuses the action.
    public func currentRevisions(of item: BackupFailedItem) throws -> Set<UploadBackupRevision>? {
        guard let queue else { return [] }
        guard let source = item.source, let revision = item.revision else { return nil }
        let rows = try queue.decisionRows(kind: source.kind, identifiers: [source.identifier])
        guard rows.map(\.revision).max() == revision,
            case .found(let current) = try queue.decisionEntry(for: source, revision: revision),
            !current.state.isBackedUp, !current.state.isActive,
            current.remoteCommitReconciliation == nil, BackupFailedItem(entry: current, forList: true) == item
        else { return nil }
        return Set(
            rows.filter { $0.source == source && [.failedPermanent, .sourceMissing, .failed].contains($0.state) }
                .map(\.revision))
    }

    public let decisionIssue: BackupIssueKind
    private let decisions: Int
    public var decisionCount: Int {
        index == nil ? decisions : causes.filter { $0.actions.contains(.keepDeleted) }.reduce(0) { $0 + count($1) }
    }

    public init(
        items: [BackupFailedItem], decisionIssue: BackupIssueKind = .deletedElsewhere
    ) {
        let selection = BackupProblemPhotoSelection(items, decisionIssue: decisionIssue)
        self.decisionIssue = decisionIssue
        decisions = selection.items.filter { $0.issue == decisionIssue }.count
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

    /// A page of one reason always starts at the same queue key, even if an earlier photo has finished.
    func page(for reason: Reason, number: Int, size: Int) -> [Row]? {
        guard let queue, let index, (1...200).contains(size), let count = counts[reason],
            number >= 0, number <= (count - 1) / size
        else { return nil }
        let start = number * size
        return queue.problemRows(index.slice(start..<min(count, start + size), reason: reason))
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
            guard let loaded = queue.problemRows(index.slice(offset..<end)) else { return nil }
            page = loaded
        } else {
            page = Array(rows[offset..<end])
        }
        return Page(rows: page, next: end < total ? Cursor(snapshotID: id, offset: end) : nil)
    }
}
