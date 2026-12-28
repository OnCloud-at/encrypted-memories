import Foundation
import PhotosCore

/// Identifies the exact pending handoff checked against a Proton listing.
public struct PendingHandoffIdentity: Hashable, Sendable {
    public let key: PendingSourceKey
    public let revision: UploadBackupRevision
    public let remote: PhotoUID

    init(key: PendingSourceKey, revision: UploadBackupRevision, remote: PhotoUID) {
        self.key = key
        self.revision = revision
        self.remote = remote
    }

    public init?(_ tile: PendingTile) {
        guard tile.isSettled, let revision = tile.revision, let remote = tile.handoff else { return nil }
        self.init(key: tile.key, revision: revision, remote: remote)
    }
}

/// The upload state a pending tile shows.
public enum PendingUploadBadge: Sendable, Equatable {
    /// Waiting, checking, retrying or paused: the empty circle.
    case waiting
    /// Bytes are moving: `step` of `BackupProgressStep.count`.
    case uploading(step: Int)
    /// A failure that needs the person; the reason stays in the Backup settings.
    case attention
    /// Backed up; the checkmark shows for a moment.
    case done
    /// Backed up, and the checkmark has shown: no badge.
    case backedUp
}

/// One local photo in the grid, the trash list or the excluded list.
public struct PendingTile: Sendable, Equatable {
    public let key: PendingSourceKey
    /// The grid item. Its UID is in the local namespace and its capture time is floored to whole seconds,
    /// as Proton stores it, so the remote photo sorts into the same second.
    public let item: PhotoItem
    public let revision: UploadBackupRevision?
    /// The Proton photo of this revision, once committed or found as a duplicate. An empty volume ID means
    /// the account's photos volume.
    public let handoff: PhotoUID?
    /// The source settled successfully; the grid may retire the tile once its Proton photo is listed.
    public let isSettled: Bool
    public let badge: PendingUploadBadge
    public let displayName: String
    /// Main photos named by this revision's in-memory replacement evidence. After settlement, only its retired mains
    /// remain. The grid shows this tile or its Proton photo in their place. An empty volume ID means the photos volume.
    public let replaces: [PhotoUID]

    public init(
        key: PendingSourceKey,
        item: PhotoItem,
        revision: UploadBackupRevision?,
        handoff: PhotoUID?,
        isSettled: Bool,
        badge: PendingUploadBadge,
        displayName: String,
        replaces: [PhotoUID] = []
    ) {
        self.key = key
        self.item = item
        self.revision = revision
        self.handoff = handoff
        self.isSettled = isSettled
        self.badge = badge
        self.displayName = displayName
        self.replaces = replaces
    }
}

/// Why sources have no tile, for the support report: counts only, no photo or source identifier. The counts travel
/// with the snapshot, so they refresh when the grid or the progress publishes, not while the backup is idle.
public struct PendingGridCounts: Sendable, Equatable {
    /// Hidden sources: the thumbnail lookup found no photo, or a handoff was read while the photo had neither a
    /// catalog row nor a queue row. The second kind shows again when its queue row comes.
    public var inaccessibleSources = 0
    /// Sources with a queue row whose catalog row has not come yet.
    public var sourcesWithoutMetadata = 0
    /// Rows in the coordinator's memory that settled as backed up without a handoff, so no tile holds the photo
    /// until it is listed. A full queue reload drops settled rows from memory, and their count with them.
    public var settledWithoutHandoff = 0
    /// Handoffs in the coordinator's memory whose Proton photo was not listed yet: at most one per source.
    public var unacknowledgedHandoffs = 0
    /// Tiles that the handoff of an earlier revision holds after a newer revision settled without one.
    public var tilesHeldByEarlierHandoff = 0
    /// Tiles that left the grid when their row settled, before their Proton photo was listed. A running count.
    public var tilesDroppedAtSettle = 0
    /// Rows that failed, were paused or were blocked before their check decided, without upload evidence.
    public var parkedSources = 0
    /// Whether the known inventory permits parked photos to show after their earlier revisions are checked.
    public var parkedAdmitted = false
    /// Unchecked or parked sources whose earlier revisions could not be read; they wait out of the grid.
    public var earlierRevisionsUnknown = 0
    /// Settled photos that a complete listing lacked and that went back to the duplicate check. A running count.
    public var rechecksReopened = 0
    /// Settled photos that a complete listing lacked although the server still showed them. A running count.
    public var rechecksStillInProton = 0
    /// Rechecks that could not run, for example during a backup pass or after a failed server read. A running count.
    public var rechecksNotDone = 0
    /// How the reopened photos ended: found in Proton again, uploaded, or skipped as deleted in Proton.
    public var recheckEndedBackedUp = 0
    public var recheckEndedUploaded = 0
    public var recheckEndedSkippedDeletion = 0
    /// Whole seconds since the oldest handoff in memory was recorded; nil without one.
    public var oldestOpenHandoffAgeSeconds: Int?

    public init() {}
}

/// The local version the person saw before the queue confirmed it. The grid can lag the scanner
/// and the presenter can lag the grid. A deletion must use the visible version at both boundaries.
package struct PendingPhotoPreview: Sendable, Equatable {
    let revision: UploadBackupRevision
    let presentation: PendingPresentationMetadata
}

/// What the pending coordinator publishes. Membership and progress change at different rates: hosts
/// rebuild the grid only when `membershipRevision` changes and redraw badges for `progress` otherwise.
public struct PendingBackupSnapshot: Sendable, Equatable {
    public let membershipRevision: UInt64
    public let progressRevision: UInt64
    /// Grid tiles in `TimelineOrder`.
    public let tiles: [PendingTile]
    package internal(set) var previews: [PendingSourceKey: PendingPhotoPreview] = [:]
    /// Progress steps of the few sources whose bytes move right now, keyed by local UID.
    public let progress: [PhotoUID: Int]
    /// Deleted pending photos listed in "Zuletzt gelöscht", newest deletion first.
    public let trashTiles: [PendingTile]
    /// Every excluded, accessible photo for the Backup settings list, newest deletion first.
    public let excludedTiles: [PendingTile]
    /// Desired favorite states of pending photos, keyed by local UID.
    public let favoriteIntents: [PhotoUID: Bool]
    public let counts: PendingGridCounts

    public init(
        membershipRevision: UInt64 = 0,
        progressRevision: UInt64 = 0,
        tiles: [PendingTile] = [],
        progress: [PhotoUID: Int] = [:],
        trashTiles: [PendingTile] = [],
        excludedTiles: [PendingTile] = [],
        favoriteIntents: [PhotoUID: Bool] = [:],
        counts: PendingGridCounts = PendingGridCounts()
    ) {
        self.membershipRevision = membershipRevision
        self.progressRevision = progressRevision
        self.tiles = tiles
        self.progress = progress
        self.trashTiles = trashTiles
        self.excludedTiles = excludedTiles
        self.favoriteIntents = favoriteIntents
        self.counts = counts
    }

    public static let empty = PendingBackupSnapshot()

    /// The badge for a local tile, including live progress.
    public func badge(for tile: PendingTile) -> PendingUploadBadge {
        if let step = progress[tile.item.uid] { return .uploading(step: step) }
        return tile.badge
    }
}

/// Metadata for pending tiles, supplied by the platform adapter (Photos catalog or file attributes).
public protocol PendingSourceMetadataProviding: Sendable {
    /// Metadata of the sources that are still accessible. A missing key means not accessible (deleted,
    /// or outside a limited Photos selection).
    func metadata(for keys: [PendingSourceKey]) async -> [PendingSourceKey: PendingPresentationMetadata]
    /// The same metadata plus the sources whose own read failed. An unknown source is neither accessible nor gone, so
    /// it keeps its earlier answer (#1004).
    func metadataAnswer(for keys: [PendingSourceKey]) async -> PendingSourceMetadataAnswer
}

public extension PendingSourceMetadataProviding {
    /// A provider without failed reads answers every key it does not list as not accessible.
    func metadataAnswer(for keys: [PendingSourceKey]) async -> PendingSourceMetadataAnswer {
        PendingSourceMetadataAnswer(metadata: await metadata(for: keys))
    }
}

public struct PendingSourceMetadataAnswer: Sendable, Equatable {
    public var metadata: [PendingSourceKey: PendingPresentationMetadata]
    /// Requested sources whose read failed: neither accessible nor proven gone.
    public var unknown: Set<PendingSourceKey>

    public init(metadata: [PendingSourceKey: PendingPresentationMetadata] = [:], unknown: Set<PendingSourceKey> = []) {
        self.metadata = metadata
        self.unknown = unknown
    }

    /// Joins the answers of separate providers; the first answer keeps a key that both list, as metadata or as a
    /// failed read.
    public mutating func merge(_ other: PendingSourceMetadataAnswer) {
        let answered = unknown.union(metadata.keys)
        metadata.merge(other.metadata.filter { !answered.contains($0.key) }) { current, _ in current }
        unknown.formUnion(other.unknown.subtracting(answered))
    }
}

/// Outcome of one remote effect.
public enum PendingEffectResult: Sendable, Equatable {
    case done
    /// A transport error, a status that `ProtonFailureClassifier.httpStatus` calls temporary, or an unknown error.
    case retry
    /// A confirmed terminal condition, for example a deleted album.
    case permanentFailure
}

/// Outcome of one batched trash or restore: the photos to try again. Every other photo is settled, either done or
/// refused by Proton (for example a photo that is already in or out of the trash).
public struct PendingBatchEffectResult: Sendable, Equatable {
    public var retry: Set<PhotoUID>
    /// Only these retries are known not to have changed anything on the server.
    public private(set) var notApplied = Set<PhotoUID>()

    public init(retry: Set<PhotoUID> = []) {
        self.retry = retry
    }

    public static let done = PendingBatchEffectResult()

    public static func retrying(_ uids: [PhotoUID]) -> PendingBatchEffectResult {
        PendingBatchEffectResult(retry: Set(uids))
    }

    public static func refused(_ uids: [PhotoUID]) -> PendingBatchEffectResult {
        var result = retrying(uids)
        result.notApplied = result.retry
        return result
    }
}

/// The side effects of pending-grid decisions. The account host implements them with the backup runner,
/// the Photos adapter and the Proton backend.
public protocol PendingBackupEffects: Sendable {
    /// Removes the sources from queued and in-flight backup work.
    func removeFromBackup(kind: UploadSourceIdentity.Kind, identifiers: [String]) async -> Bool
    /// Enqueues the sources again after a restore. Returns the keys whose return is settled; every other key
    /// keeps its queue duty and is tried again.
    func returnToBackup(_ keys: [PendingSourceKey]) async -> Set<PendingSourceKey>
    /// Settles the exact included decisions, including their restored-photo provenance.
    func returnToBackup(_ states: [PendingSourceState]) async -> [PendingSourceKey: PendingBackupReturnOutcome]
    /// The account's photos volume, used for link-only handoffs. Nil while unknown.
    func photosVolumeID() async -> String?
    func trashRemote(_ uids: [PhotoUID]) async -> PendingBatchEffectResult
    func restoreRemote(_ uids: [PhotoUID]) async -> PendingBatchEffectResult
    func setFavorite(_ uid: PhotoUID, favorite: Bool) async -> PendingEffectResult
    func addToAlbum(_ uid: PhotoUID, albumID: String) async -> PendingEffectResult
    /// Puts these settled photos back for the duplicate check: a complete listing no longer showed the Proton photo
    /// that settled them. Answers per photo; a photo without an answer counts as `notDone`.
    func recheckBackup(_ requests: [PendingBackupRecheck]) async -> [PendingSourceKey: PendingBackupRecheckOutcome]
}

/// A settled photo whose Proton photo a complete listing did not show.
public struct PendingBackupRecheck: Sendable, Equatable {
    public let key: PendingSourceKey
    /// The settled queue row that goes back to the duplicate check.
    public let row: UploadBackupQueueRowState
    /// The Proton photo that the listing did not show.
    public let remote: PhotoUID

    public init(key: PendingSourceKey, row: UploadBackupQueueRowState, remote: PhotoUID) {
        self.key = key
        self.row = row
        self.remote = remote
    }
}

public enum PendingBackupRecheckOutcome: Sendable, Equatable {
    /// The row waits for its duplicate check again.
    case reopened
    /// The server still shows the photo as an active photo of the library: the listing lagged.
    case stillInProton
    /// Nothing to do: the photo left the library, or a newer revision has its own check.
    case unchanged
    /// The recheck could not run now; the next complete listing asks again.
    case notDone
}

public extension PendingBackupEffects {
    func returnToBackup(_ states: [PendingSourceState]) async -> [PendingSourceKey: PendingBackupReturnOutcome] {
        Dictionary(uniqueKeysWithValues: states.map { ($0.key, .unreadable) })
    }

    func recheckBackup(_ requests: [PendingBackupRecheck]) async -> [PendingSourceKey: PendingBackupRecheckOutcome] {
        [:]
    }
}

/// The Proton side of pending decisions, implemented by the backend. Each call reports whether to retry.
public protocol PendingRemoteEffects: Sendable {
    func trash(_ uids: [PhotoUID]) async -> PendingBatchEffectResult
    func restore(_ uids: [PhotoUID]) async -> PendingBatchEffectResult
    func setFavorite(_ uid: PhotoUID, favorite: Bool) async -> PendingEffectResult
    func addToAlbum(_ uid: PhotoUID, albumID: String) async -> PendingEffectResult
}
