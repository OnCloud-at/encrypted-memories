import Foundation

/// The one group of a photo that every backup surface shows: the status, its info, the problem list and the system
/// card. A photo belongs to the group of its newest stored revision. Only `needsPerson` is a warning; every other group
/// is calm or silent.
public enum BackupPhotoGroup: String, CaseIterable, Sendable, Equatable {
    case backedUp
    /// Work that continues by itself: checks, uploads, waits for a connection, Proton or Photos, and failed rows that the
    /// app runs again at its next launch.
    case waiting
    /// A cause that only the person can fix: Photos access, the Proton storage, or the storage of this device.
    case needsPerson
    /// Provably impossible: the photo is no longer on this device, or its file type cannot be backed up.
    case notAvailable
    /// The backup was removed from Proton Drive: a row that waits for the person's choice, and a row that ended without
    /// an upload because the photo is deleted there, by the check or by Keep Deleted. The person can back the photo up
    /// again.
    case deletedInProton
    /// The photo is on this device, but its copy at Proton stayed unfinished for a week (#1712, #1733): it is not
    /// backed up, and nothing the person can fix causes it. Calm and listed with its reason; Back Up Now checks it
    /// again.
    case incompleteInProton
    /// No further automatic attempt: hidden or held by the person, or ended after several tries or a refusal. A final
    /// failure of a photo that is still on the device is not backed up, so it ends the status as "Backup finished"
    /// (#1766); hidden, held and gone photos keep the all-clear, and so do photos deleted in Proton.
    case other

    /// Causes that only the person can fix. A failure of the app's own state is not one of them: a restart does not
    /// reliably fix it, so its row stays calm.
    static let personFixableIssues: Set<BackupIssueKind> = [.permission, .accountStorage, .deviceStorage]

    /// The group of one stored row. `record` is the decoded `last_error` of the row; `sourceKind` decides whether a
    /// failed row runs again by itself.
    public static func of(
        state: UploadBackupSyncQueueState, record: BackupIssueRecord?, sourceKind: UploadSourceIdentity.Kind
    ) -> Self {
        let kind = record?.kind
        // A copy at Proton that stayed unfinished for a week (#1712): not backed up, and a group of its own (#1733). A
        // recheck by Back Up Now parks the row again at once, so it never keeps the backup waiting. A photo that left
        // the device is not available, as every other photo that left.
        if record?.remoteCopyUnavailable == true, state != .alreadyBackedUp, state != .completed,
            state != .sourceMissing, kind != .sourceMissing
        {
            return .incompleteInProton
        }
        switch state {
        case .alreadyBackedUp, .completed:
            return .backedUp
        case .paused:
            // The person holds the row; it is no work that the backup owes.
            return .other
        case .discovered, .checking, .hashing, .duplicateChecking, .queuedForUpload, .uploading, .finalizing,
            .needsRemoteReconciliation, .blockedByDraft:
            // A photo that left the device and waits only for its check whether it came back is not shown as work.
            if kind == .sourceMissing { return .notAvailable }
            return kind.map(personFixableIssues.contains) == true ? .needsPerson : .waiting
        case .failed:
            // A file type that cannot be backed up and a photo that left the device stay impossible after any retry, so
            // they never keep the backup waiting.
            if let kind, personFixableIssues.contains(kind) { return .needsPerson }
            if kind == .deletedElsewhere || kind == .remoteDeletion { return .deletedInProton }
            if kind == .unsupported || kind == .sourceMissing { return .notAvailable }
            // Only the photo library runs every failed row again by itself: at its next launch and every six hours
            // while it runs (#1715). A folder file runs again only when the person backs up now: it waits for nothing.
            return sourceKind == .photoLibraryAsset ? .waiting : .other
        case .failedPermanent, .sourceMissing:
            switch kind ?? (state == .sourceMissing ? .sourceMissing : .remoteDraftStale) {
            case .deletedElsewhere: return .deletedInProton
            case .sourceMissing, .unsupported: return .notAvailable
            default: return state == .sourceMissing ? .notAvailable : .other
            }
        case .skippedRemoteDeletion:
            // The check found the photo deleted in Proton, or the person kept it deleted: the same photo as a row that
            // still waits for the question, and Back Up Again reopens it.
            return .deletedInProton
        case .dismissedFailure:
            return .other
        }
    }

    /// The group of a photo with several rows at its newest revision (one per resource): the most urgent one.
    static func merged(_ lhs: Self, _ rhs: Self) -> Self {
        let order: [Self] = [
            .needsPerson, .waiting, .incompleteInProton, .deletedInProton, .other, .notAvailable, .backedUp,
        ]
        return order.firstIndex(of: lhs)! <= order.firstIndex(of: rhs)! ? lhs : rhs
    }
}

/// Photos per group, each photo counted once by its newest revision.
public struct BackupPhotoGroupCounts: Sendable, Equatable {
    public var backedUp = 0
    public var waiting = 0
    public var needsPerson = 0
    public var notAvailable = 0
    public var deletedInProton = 0
    public var incompleteInProton = 0
    public var other = 0

    public init() {}

    public subscript(group: BackupPhotoGroup) -> Int {
        get {
            switch group {
            case .backedUp: backedUp
            case .waiting: waiting
            case .needsPerson: needsPerson
            case .notAvailable: notAvailable
            case .deletedInProton: deletedInProton
            case .incompleteInProton: incompleteInProton
            case .other: other
            }
        }
        set {
            switch group {
            case .backedUp: backedUp = newValue
            case .waiting: waiting = newValue
            case .needsPerson: needsPerson = newValue
            case .notAvailable: notAvailable = newValue
            case .deletedInProton: deletedInProton = newValue
            case .incompleteInProton: incompleteInProton = newValue
            case .other: other = newValue
            }
        }
    }

    /// Photos that are neither backed up nor still worked on: the gap that the info explains.
    public var excluded: Int { notAvailable + deletedInProton + incompleteInProton + other }
}
