import Foundation
import PhotosCore

/// One local backup source, independent of its revision and resources. A Live Photo pair, a burst and an
/// edited original all belong to one source and show as one pending tile.
public struct PendingSourceKey: Hashable, Sendable, Codable, Comparable {
    public let kind: UploadSourceIdentity.Kind
    public let identifier: String

    public init(kind: UploadSourceIdentity.Kind, identifier: String) {
        self.kind = kind
        self.identifier = identifier
    }

    public init(_ source: UploadSourceIdentity) {
        self.init(kind: source.kind, identifier: source.identifier)
    }

    public init?(localUID: PhotoUID) {
        switch localUID.localPendingNamespace {
        case .photoLibrary: self.init(kind: .photoLibraryAsset, identifier: localUID.nodeID)
        case .file: self.init(kind: .fileURL, identifier: localUID.nodeID)
        case nil: return nil
        }
    }

    /// The grid identity of the pending tile.
    public var localUID: PhotoUID {
        switch kind {
        case .photoLibraryAsset: PhotoUID(localPending: .photoLibrary, identifier: identifier)
        case .fileURL: PhotoUID(localPending: .file, identifier: identifier)
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.kind.rawValue == rhs.kind.rawValue
            ? lhs.identifier < rhs.identifier : lhs.kind.rawValue < rhs.kind.rawValue
    }
}

/// The upload decision and the main photos that this revision replaces.
public struct PendingUploadEvidence: Sendable, Equatable {
    public let key: PendingSourceKey
    public let revision: UploadBackupRevision
    /// Nil when this process has no replacement record for the revision.
    public let replaces: [PhotoUID]?

    public init(key: PendingSourceKey, revision: UploadBackupRevision, replaces: [PhotoUID]?) {
        self.key = key
        self.revision = revision
        self.replaces = replaces
    }
}

/// An in-memory replacement whose new main has committed, independent of pending metadata or publications.
public struct PendingReplacementHandoff: Sendable, Equatable {
    public let evidence: PendingUploadEvidence
    public let remote: PhotoUID
    public let settled: Bool

    public init(evidence: PendingUploadEvidence, remote: PhotoUID, settled: Bool = false) {
        self.evidence = evidence
        self.remote = remote
        self.settled = settled
    }
}

/// How a pending source reached Proton.
public enum PendingHandoffKind: String, Sendable, Codable, CaseIterable {
    /// This app committed the primary resource.
    case uploaded
    /// The duplicate check mapped the source to a photo that already exists in Proton.
    case deduplicated
}

/// Durable proof that one revision of a source has a Proton photo. The grid swaps the pending tile for
/// the remote tile once that photo is listed. An empty `remote.volumeID` means the account's photos volume.
public struct PendingHandoff: Sendable, Equatable {
    public let key: PendingSourceKey
    public let revision: UploadBackupRevision
    public let remote: PhotoUID
    public let kind: PendingHandoffKind
    public let createdAt: Date
    public let acknowledged: Bool

    public init(
        key: PendingSourceKey,
        revision: UploadBackupRevision,
        remote: PhotoUID,
        kind: PendingHandoffKind,
        createdAt: Date,
        acknowledged: Bool = false
    ) {
        self.key = key
        self.revision = revision
        self.remote = remote
        self.kind = kind
        self.createdAt = createdAt
        self.acknowledged = acknowledged
    }
}

/// The upload receipt was committed or the caller must keep it for another attempt.
public enum PendingHandoffOutcome: Sendable, Equatable {
    case recorded
    case failed
}

/// Presentation data kept for an excluded source, so "Zuletzt gelöscht" and the excluded list can show it
/// without the backup queue.
public struct PendingPresentationMetadata: Sendable, Equatable {
    public let captureTime: Date
    public let mediaType: String
    public let isLivePhoto: Bool
    public let durationSeconds: Double?
    public let displayName: String

    public init(
        captureTime: Date,
        mediaType: String,
        isLivePhoto: Bool = false,
        durationSeconds: Double? = nil,
        displayName: String
    ) {
        self.captureTime = captureTime
        self.mediaType = mediaType
        self.isLivePhoto = isLivePhoto
        self.durationSeconds = durationSeconds
        self.displayName = displayName
    }
}

public enum PendingDesiredState: String, Sendable, Equatable, CaseIterable {
    case excluded
    case included
}

/// One source's desired state as read from the store. A readable nil is confirmed absence; `unreadable` means the query
/// failed or the row did not decode.
public enum PendingSourceStateRead: Sendable, Equatable {
    case unreadable
    case readable(PendingSourceState?)

    public var state: PendingSourceState? {
        guard case .readable(let state) = self else { return nil }
        return state
    }
}

/// The source states that decoded, and whether the read was complete. An incomplete read can leave out owed work.
public struct PendingSourceStatesRead: Sendable, Equatable {
    public let states: [PendingSourceState]
    public let complete: Bool

    public init(states: [PendingSourceState], complete: Bool) {
        self.states = states
        self.complete = complete
    }
}

/// One handoff as read from the store, for the latest handoff of a source or for one revision.
/// A readable nil is confirmed absence; `unreadable` means the query failed or the row did not decode.
public enum PendingHandoffRead: Sendable, Equatable {
    case unreadable
    case readable(PendingHandoff?)

    public var handoff: PendingHandoff? {
        guard case .readable(let handoff) = self else { return nil }
        return handoff
    }
}

/// An exhaustive reverse lookup of handoffs. An unreadable request exposes no partial result.
public enum PendingHandoffsRead: Sendable, Equatable {
    case unreadable
    case complete([PendingHandoff])
}

/// Enqueueing alone does not settle a restored compound. Unknown or omitted keys remain unreadable.
public enum PendingBackupReturnOutcome: Sendable, Equatable {
    case completed
    case waiting(until: Date)
    case unreadable
    /// A fresh read proves that an earlier in-flight trash applied after the person's restore.
    case remoteTrashed
}

public struct PendingBackupRestoreResult: Sendable, Equatable {
    public var outcomes: [PendingSourceKey: PendingBackupReturnOutcome]
    public var discoveryComplete: Bool

    /// A pending recheck is readable; incomplete discovery or an unknown source needs an error in the host.
    public var isReadable: Bool {
        discoveryComplete && !outcomes.values.contains(.unreadable)
    }

    public init(
        outcomes: [PendingSourceKey: PendingBackupReturnOutcome] = [:], discoveryComplete: Bool = true
    ) {
        self.outcomes = outcomes
        self.discoveryComplete = discoveryComplete
    }
}

/// The actions that decoded, and whether the read was complete. An incomplete read can leave out owed actions.
public struct PendingActionsRead: Sendable, Equatable {
    public let actions: [PendingAction]
    public let complete: Bool

    public init(actions: [PendingAction], complete: Bool) {
        self.actions = actions
        self.complete = complete
    }
}

/// The desired backup state of one source and the effects that are still due. A row is never deleted
/// before its effects finish, so a crash or a failed request cannot lose a delete or a restore.
public struct PendingSourceState: Sendable, Equatable {
    public let key: PendingSourceKey
    public let desired: PendingDesiredState
    public let generation: Int64
    /// The backup queue does not yet reflect `desired` (rows removed or re-enqueued).
    public let needsQueueSync: Bool
    /// An earlier version left a move to reconcile. The only remaining work is to check its outcome.
    public let needsRemoteTrash: Bool
    /// The person returned an earlier exclusion that may need its cloud photo restored.
    public let needsRemoteRestore: Bool
    public let remote: PhotoUID?
    /// The earlier target was confirmed in the trash. This does not identify who moved it.
    public let remoteTrashed: Bool
    /// A trash or restore request was sent and its outcome is not confirmed yet. New decisions treat it as
    /// possibly done, so a crash or a late completion cannot lose a compensation.
    public let remoteOperation: PendingSourceEffect?
    public let listedInTrash: Bool
    public let excludedAt: Date?
    public let presentation: PendingPresentationMetadata?
    public let attempts: Int
    public let nextAttemptAt: Date
    public let updatedAt: Date

    public init(
        key: PendingSourceKey,
        desired: PendingDesiredState,
        generation: Int64,
        needsQueueSync: Bool,
        needsRemoteTrash: Bool,
        needsRemoteRestore: Bool,
        remote: PhotoUID?,
        remoteTrashed: Bool,
        remoteOperation: PendingSourceEffect? = nil,
        listedInTrash: Bool,
        excludedAt: Date?,
        presentation: PendingPresentationMetadata?,
        attempts: Int,
        nextAttemptAt: Date,
        updatedAt: Date
    ) {
        self.key = key
        self.desired = desired
        self.generation = generation
        self.needsQueueSync = needsQueueSync
        self.needsRemoteTrash = needsRemoteTrash
        self.needsRemoteRestore = needsRemoteRestore
        self.remote = remote
        self.remoteTrashed = remoteTrashed
        self.remoteOperation = remoteOperation
        self.listedInTrash = listedInTrash
        self.excludedAt = excludedAt
        self.presentation = presentation
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.updatedAt = updatedAt
    }
}

/// One exclusion request from a delete in the app.
public struct PendingExclusionRequest: Sendable, Equatable {
    public let key: PendingSourceKey
    public let presentation: PendingPresentationMetadata?
    /// Only a tile revision can release its in-progress replacement. A preview identifies access separately.
    public let revision: UploadBackupRevision?
    let checkingRevision: UploadBackupRevision?

    init(checking key: PendingSourceKey, revision: UploadBackupRevision, presentation: PendingPresentationMetadata) {
        self.key = key
        self.presentation = presentation
        self.checkingRevision = revision
        self.revision = nil
    }

    public init(
        key: PendingSourceKey, presentation: PendingPresentationMetadata?, revision: UploadBackupRevision? = nil
    ) {
        self.key = key
        self.presentation = presentation
        self.revision = revision
        self.checkingRevision = nil
    }
}

/// The effect a reconciler finished for one source generation.
public enum PendingSourceEffect: String, Sendable, Equatable, CaseIterable {
    case queueSync
    case remoteTrash
    case remoteRestore
}

public enum PendingActionKind: String, Sendable, Codable {
    case favorite
    case addToAlbum
}

/// A deferred action on a pending tile. The app applies it once the source's Proton photo is listed.
public struct PendingAction: Sendable, Equatable {
    public let key: PendingSourceKey
    public let kind: PendingActionKind
    /// Empty for favorites.
    public let albumID: String
    /// Favorite: the desired favorite state. Album: always true.
    public let desired: Bool
    public let createdAt: Date
    public let attempts: Int
    public let nextAttemptAt: Date
    public let failed: Bool

    public init(
        key: PendingSourceKey,
        kind: PendingActionKind,
        albumID: String,
        desired: Bool,
        createdAt: Date,
        attempts: Int = 0,
        nextAttemptAt: Date,
        failed: Bool = false
    ) {
        self.key = key
        self.kind = kind
        self.albumID = albumID
        self.desired = desired
        self.createdAt = createdAt
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.failed = failed
    }
}

/// Retry schedule shared by source effects and deferred actions: 1 min, 5 min, 30 min, 2 h, then 6 h.
public enum PendingRetrySchedule {
    public static func delay(afterAttempts attempts: Int) -> TimeInterval {
        switch attempts {
        case ..<1: 60
        case 1: 5 * 60
        case 2: 30 * 60
        case 3: 2 * 60 * 60
        default: 6 * 60 * 60
        }
    }
}
