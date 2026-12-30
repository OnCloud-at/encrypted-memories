import Foundation
import PhotosCore

/// One item the backup could not save, projected for a user-facing list. `reason` is always a clear,
/// already-localized sentence (never a raw error code); `isPermanent` marks the ones where retrying
/// cannot help (the local file is gone) so the UI can say so honestly and not offer a pointless retry.
public struct BackupFailedItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let filename: String
    public let reason: String
    public let category: BackupIssueCategory
    /// The list section. A queue row takes it from its outcome; a row without a queue row takes its category's.
    public let section: BackupIssueSection
    /// Raw detail is for support reports, never for the list.
    public let technicalDetail: String?
    public let isPermanent: Bool
    public let issue: BackupIssueKind
    public let nextAttemptAt: Date?
    public let isRetryable: Bool
    public let source: UploadSourceIdentity?
    public let revision: UploadBackupRevision?

    /// Only the list distinguishes a hidden note from an actionable failure. Retry policy stays with the queue.
    public var isHidden: Bool { listReason == .hidden }
    private(set) var listReason: BackupProblemSnapshot.Reason?
    private var canRestoreNotice = true
    private var deletionAction = true
    public var isDismissable: Bool {
        canRestoreNotice && isPermanent && issue != .deletedElsewhere
            && (listReason == nil || (listReason == .other && issue != .unknown && issue != .remoteDeletion))
    }

    /// The list shows the row's symbol in the warning color: a row that a retry can help. A copy at Proton that never
    /// became final is no cause that the person can fix, so its row stays calm, in the color of its reason (#1733).
    public var showsWarningColor: Bool {
        if let listReason { return listReason == .actionNeeded }
        return !isPermanent && section != .incompleteInProton && section != .deletedInProton
    }

    /// Only an open question offers Keep Deleted.
    public var offersKeepDeleted: Bool {
        deletionAction && (listReason == nil || listReason == .deletedInProton) && issue == .deletedElsewhere
    }

    /// The backup list offers Back Up Again for a photo that waits for the question and for a photo that ended deleted
    /// in Proton (`remoteDeletion`). The album list also uses `remoteDeletion`; it offers Restore there instead.
    public var offersBackUpAgain: Bool {
        deletionAction && (listReason == nil || listReason == .deletedInProton)
            && (issue == .deletedElsewhere || issue == .remoteDeletion)
    }

    /// Shared localized retry copy used by both native settings shells.
    public var retryDescription: String? {
        guard category == .automatic else { return nil }
        return BackupRetryPresentation.localizedDescription(for: nextAttemptAt)
    }

    public init(
        id: String,
        filename: String,
        reason: String,
        isPermanent: Bool,
        issue: BackupIssueKind = .unknown,
        nextAttemptAt: Date? = nil,
        isRetryable: Bool? = nil,
        source: UploadSourceIdentity? = nil,
        revision: UploadBackupRevision? = nil,
        category: BackupIssueCategory? = nil,
        technicalDetail: String? = nil,
        section: BackupIssueSection? = nil
    ) {
        let outcome = BackupItemOutcome(issue: issue)
        self.category = category ?? outcome.category
        self.section = section ?? self.category.section
        self.technicalDetail = technicalDetail
        self.id = id
        self.filename = filename
        self.reason = reason
        self.isPermanent = isPermanent || self.category == .permanent
        self.issue = issue
        self.nextAttemptAt = nextAttemptAt
        self.isRetryable = isRetryable ?? (!self.isPermanent && outcome.isRetryable)
        self.source = source
        self.revision = revision
    }

    /// `now` decides whether a wait already lasted a week; tests that run on their own clock pass it.
    public init(entry: UploadBackupSyncQueueEntry, now: Date = Date(), forList: Bool = false) {
        self.init(entry: entry, record: BackupIssueRecord.decode(entry.lastError), now: now, forList: forList)
    }

    init(entry: UploadBackupSyncQueueEntry, record: BackupIssueRecord?, now: Date, forList: Bool, receipt: Bool = false)
    {
        let restored = Self.noticeState(record)
        let hidden = forList && entry.state == .dismissedFailure
        let unproven = hidden && restored == nil
        let reconciling = forList && (receipt || entry.remoteCommitReconciliation != nil)
        let state = reconciling ? .needsRemoteReconciliation : hidden ? restored ?? entry.state : entry.state
        let outcome =
            unproven && !reconciling
            ? BackupItemOutcome(issue: .unknown)
            : BackupItemOutcome(state: state, record: reconciling ? nil : record, now: now)
        self.init(
            id: "\(entry.source.kind.rawValue)/\(entry.source.identifier)/\(entry.source.resource.rawValue)"
                + "#\(entry.revision.rawValue)",
            filename: entry.originalFilename, reason: outcome.reason, isPermanent: outcome.isPermanent,
            issue: outcome.issue, nextAttemptAt: Self.effectiveNextAttempt(record, entry: entry),
            isRetryable: outcome.isRetryable, source: entry.source, revision: entry.revision,
            category: outcome.category, technicalDetail: record?.detail ?? entry.lastError, section: outcome.section)
        if forList {
            deletionAction = entry.acceptsDeletionChoice(.backUpAgain) && !reconciling
            if reconciling || unproven {
                listReason = reconciling ? .waiting : .other
                canRestoreNotice = false
                return
            }
            canRestoreNotice = restored != nil && entry.state == .failedPermanent
            listReason = .init(
                BackupPhotoGroup.of(state: entry.state, record: record, sourceKind: entry.source.kind),
                state: entry.state)
        }
    }

    /// A manual retry makes a row due before the date that its reason names; the row's own date then wins.
    public static func effectiveNextAttempt(_ record: BackupIssueRecord?, entry: UploadBackupSyncQueueEntry) -> Date? {
        guard let next = record?.nextAttemptAt else { return nil }
        guard entry.state == .discovered || entry.state == .queuedForUpload || entry.state == .blockedByDraft
        else { return next }
        return min(next, entry.updatedAt)
    }

    /// An obsolete edit also uses dismissedFailure, without a notice. Never turn it back into work.
    static func noticeState(_ record: BackupIssueRecord?) -> UploadBackupSyncQueueState? {
        guard let kind = record?.kind,
            kind != .unknown, kind != .remoteDeletion, kind != .deletedElsewhere
        else { return nil }
        return kind == .sourceMissing ? .sourceMissing : .failedPermanent
    }
}

extension BackupIssueSection {
    public var localizedTitle: String {
        switch self {
        case .actionNeeded: L10n.string("backup.section_action_needed")
        case .deletedInProton: L10n.string("backup.section_deleted_in_proton")
        case .incompleteInProton: L10n.string("backup.section_incomplete_in_proton")
        case .continuesByItself: L10n.string("backup.section_continues_by_itself")
        case .notPossible: L10n.string("backup.section_not_possible")
        }
    }
}
