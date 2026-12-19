import Foundation

/// Only code-owned load paths and error categories can enter a library support report.
public struct LibrarySyncSupportSnapshot: Codable, Sendable, Equatable {
    public enum SourcePath: String, Codable, Sendable {
        case preparation, authoritative, continuity, sdkCache, cache
        /// The library was rebuilt from the stored inventory because only local evidence changed. No listing ran.
        case localStore
        /// The saved library was updated from the volume events since its cursor. No listing ran.
        case eventDelta
    }

    public enum ErrorKind: String, Codable, Sendable {
        case cancellation, continuityPending, inventoryVisibility, scopeAccessLost, network, sdk, unknown
    }

    /// How the last listing of All Photos' first load ended. `superseded`: a trash, a restore or a newer source
    /// inventory overtook it, and it showed nothing.
    public enum ListingOutcome: String, Codable, Sendable {
        case published, superseded, refused, failed
    }

    public struct Load: Codable, Sendable, Equatable {
        public let timestamp: Date
        public let sourcePath: SourcePath
        public let errorKind: ErrorKind?

        public init(timestamp: Date, sourcePath: SourcePath, errorKind: ErrorKind? = nil) {
            self.timestamp = timestamp
            self.sourcePath = sourcePath
            self.errorKind = errorKind
        }
    }

    public var lastSuccessfulLoad: Load?
    public var lastFailedLoad: Load?
    public var storedEventCursorAgeSeconds: TimeInterval?
    public var storedPhotoCount: Int?
    public var listedPhotoCount: Int?
    public var photosTrashedHereAwaitingLibrary: Int?
    /// The last five saves of the library listing, oldest first.
    public var savedLibraryWrittenAt: [Date]?
    /// Whether All Photos shows the saved library (`cached`) or a current listing (`authoritative`).
    public var shownAuthority: SourceInventoryAuthority?
    public var lastListingOutcome: ListingOutcome?
    /// The duration of All Photos' first load listing.
    public var launchListingMs: Int?
    /// The checks in which updating the saved library from the volume events gave the items of the listing, and those
    /// in which it did not, for this app version, and the kinds of change of the disagreeing checks. Counts only.
    public var eventDeltaMatches: Int?
    public var eventDeltaMismatches: Int?
    public var eventDeltaMismatchedKinds: [String: Int]?
    /// The checks that ended in a comparison or a reason to list, the checks that started, and whether the details route
    /// lacked the main photo field of a link, for this app version on this device.
    public var eventDeltaChecks: Int?
    public var eventDeltaAttempts: Int?
    public var eventDeltaRoleFieldMissing: Bool?
    /// The last reason why such a check listed the whole library instead (`TimelineEventDelta.Fallback`), or why it could
    /// not run (`stateUnreadable`, `readFailed`).
    public var eventDeltaLastFallback: String?

    public init(
        lastSuccessfulLoad: Load? = nil, lastFailedLoad: Load? = nil,
        storedEventCursorAgeSeconds: TimeInterval? = nil, storedPhotoCount: Int? = nil,
        listedPhotoCount: Int? = nil, photosTrashedHereAwaitingLibrary: Int? = nil
    ) {
        self.lastSuccessfulLoad = lastSuccessfulLoad
        self.lastFailedLoad = lastFailedLoad
        self.storedEventCursorAgeSeconds = storedEventCursorAgeSeconds
        self.storedPhotoCount = storedPhotoCount
        self.listedPhotoCount = listedPhotoCount
        self.photosTrashedHereAwaitingLibrary = photosTrashedHereAwaitingLibrary
    }
}

public struct BackupQueueSupportSnapshot: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable, CaseIterable {
        case discovered, checking, hashing, duplicateChecking, queuedForUpload, uploading, finalizing
        case needsRemoteReconciliation, alreadyBackedUp, completed, skippedRemoteDeletion, sourceMissing
        case blockedByDraft, failed, failedPermanent, dismissedFailure, paused, unknown
    }

    public enum ResourceKind: String, Codable, Sendable, CaseIterable {
        case primary, livePairedVideo, originalPhoto, alternatePhoto, fullSizePhoto, originalVideo, audio
        case fullSizeVideo, pairedVideo, fullSizePairedVideo, adjustmentData, adjustmentBasePhoto
        case adjustmentBaseVideo, adjustmentBasePairedVideo, photoProxy, burstMember, burstMainReference, other
    }

    public enum Reason: String, Codable, Sendable, CaseIterable {
        case none, unclassified, network, deviceStorage, remoteDraft, remoteDraftStale, sourceMissing
        case permission, unsupported, remoteService, localState, remoteDeletion, accountStorage, unknown
        case deletedElsewhere
    }

    public struct StateCount: Codable, Sendable, Equatable {
        public let state: State
        public let count: Int
        public init(state: State, count: Int) {
            self.state = state
            self.count = count
        }
    }

    public struct ResourceCount: Codable, Sendable, Equatable {
        public let resourceKind: ResourceKind
        public let count: Int
        public init(resourceKind: ResourceKind, count: Int) {
            self.resourceKind = resourceKind
            self.count = count
        }
    }

    public struct ReasonCount: Codable, Sendable, Equatable {
        public let reason: Reason
        public let count: Int
        public init(reason: Reason, count: Int) {
            self.reason = reason
            self.count = count
        }
    }

    public var isAvailable = false
    public var total = 0
    public var countsByState: [StateCount] = []
    public var countsByResourceKind: [ResourceCount] = []
    public var waitingByReason: [ReasonCount] = []
    public var parkedByReason: [ReasonCount] = []

    public init() {}
}

public struct EditReplacementSupportSnapshot: Codable, Sendable, Equatable {
    public var sourcesWithSupersededEntries = 0
    public var totalSuperseded = 0
    public var totalRetired = 0
    public var rowsWithRetireIntent = 0

    public init() {}
}

/// What the pending grid showed in its latest merge: counts only, no photo or source identifier.
public struct PendingGridSupportSnapshot: Codable, Sendable, Equatable {
    public var merges = 0
    public var lastMergeAt: Date?
    public var pendingTiles = 0
    public var localPhotosShown = 0
    public var remotePhotosListed = 0
    public var remotePhotosHidden = 0
    public var anchoredPhotos = 0
    public var trashedEarlierPhotosHidden = 0
    public var photosWaitingForTheirTile = 0
    public var inaccessibleSources = 0
    public var sourcesWithoutMetadata = 0
    public var settledWithoutHandoff = 0
    public var unacknowledgedHandoffs = 0
    public var tilesHeldByEarlierHandoff = 0
    public var tilesDroppedAtSettle = 0
    public var parkedSources = 0
    public var parkedAdmitted = false
    public var earlierRevisionsUnknown = 0
    public var rechecksReopened = 0
    public var rechecksStillInProton = 0
    public var rechecksNotDone = 0
    public var recheckEndedBackedUp = 0
    public var recheckEndedUploaded = 0
    public var recheckEndedSkippedDeletion = 0
    public var oldestOpenHandoffAgeSeconds: Int?

    public init() {}
}

/// Sources expose only allowlisted values. Export never asks them to refresh remote state.
public protocol LibrarySyncSupportSource: AnyObject, Sendable {
    func librarySyncSupportSnapshot(now: Date) async -> LibrarySyncSupportSnapshot?
}

public protocol BackupQueueSupportSource: AnyObject, Sendable {
    func backupSupportSnapshot() -> BackupQueueSupportSnapshot
}

public protocol EditReplacementSupportSource: AnyObject, Sendable {
    func editReplacementSupportSnapshot() -> EditReplacementSupportSnapshot
}
