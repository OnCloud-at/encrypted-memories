import Foundation
import PhotosCore

/// A partially applied trash can fail some groups and confirm others in the same response.
public protocol DuplicateTrashFailure: Error {
    func failure(for links: Set<String>) -> (any Error)?
}

public protocol RelatedFileTransferring: Sendable {
    /// The sharing state and the size of each photo, from one node read for each photo. A trash ends the sharing.
    func nodeFacts(of uids: [PhotoUID]) async throws -> [PhotoUID: ExactDuplicateNodeFacts]
    /// Downloads one related file into caller-owned staging and returns its source metadata. The caller owns cleanup.
    func downloadRelatedFile(
        _ uid: PhotoUID, to destination: URL, allowsExpensiveNetwork: Bool
    ) async throws -> SeriesMemberSource
    /// Uploads staged bytes as a related file of the kept main, with the supplied integrity digest.
    /// The conformer reserves the network using `request.allowsExpensiveNetwork`.
    func uploadRelatedFile(_ request: PhotoUploadRequest) async throws -> PhotoUID
}

/// Remote reads, related-file transfers and the trash write of the duplicate merge.
public protocol ExactDuplicateRemote: PhotoCarryOverRemote, PhotoTagAdding, RelatedFileTransferring {
    /// Moves the duplicates to the Proton trash on the path of the person's own trash, so Recently Deleted shows them.
    func trashDuplicates(_ uids: [PhotoUID]) async throws
    /// Restores photos that a merge moved to the trash, on the path of the person's own restore.
    func restoreDuplicates(_ uids: [PhotoUID]) async throws
    /// The capture dates that the device already knows, without a request. Unknown photos are left out.
    func captureDates(of uids: [PhotoUID]) async -> [PhotoUID: Date]
    /// The photos of the device's stored timeline, without a request. Nil while no stored timeline can be read.
    func libraryItems() async -> [PhotoItem]?
    /// Backend-specific signals that interrupt a whole read, even when reported for one photo.
    func requestFailure(_ error: any Error) -> FailureCause?
    func rankingFacts(of uids: [PhotoUID]) async throws -> DuplicateRankingFacts
}

/// A ranking page may lack members. A merge always needs a separate strict read.
public struct DuplicateRankingFacts: Sendable {
    public let members: [PhotoUID: ExactDuplicateNodeFacts]
    public init(_ members: [PhotoUID: ExactDuplicateNodeFacts]) { self.members = members }
}

extension ExactDuplicateRemote {
    public func requestFailure(_ error: any Error) -> FailureCause? { nil }

    public func rankingFacts(of uids: [PhotoUID]) async throws -> DuplicateRankingFacts {
        try await DuplicateRankingFacts(nodeFacts(of: uids))
    }
}

/// A remote that has no related-file transfer implementation must never report a successful copy.
public enum ExactDuplicateRelatedFileTransferError: Error, Sendable, Equatable {
    case unavailable
    case copyFailed(Failure)
    case waitingForWiFi

    public enum Failure: Sendable, Equatable {
        case staging
        case destination
        case size
        case capacity
        /// The device did not answer how much space is free.
        case capacityUnknown
        /// The person's Proton storage cannot hold the file.
        case accountStorage
        case integrity
        case transfer
        case cleanup
    }
}

/// What one node read tells about a photo.
public struct ExactDuplicateNodeFacts: Sendable, Equatable {
    /// The person shares the photo with other people or by a link.
    public let isShared: Bool
    /// The size of the photo's file in bytes, as its uploader stated it. Nil when the node has none.
    public let byteSize: Int64?
    /// Every album that contains the photo, shared albums included.
    public let albums: [SeriesAlbumReference]
    /// The metadata of the photo that the app shows. A node without metadata has a fingerprint without values.
    public let fingerprint: ExactDuplicateFingerprint
    /// A metadata section of the node, such as its place, exists but could not be read. The fingerprint then lacks
    /// that detail although the photo has it.
    public let hasUnreadableDetails: Bool
    /// Every field of every stored metadata section that is a detail of the photo, including the fields that the
    /// fingerprint does not compare, such as the orientation or the iCloud identifier. See `StoredDetail.isDetail`.
    public let storedDetails: Set<StoredDetail>
    public let isFavorite: Bool?
    public let categoryTags: Set<Int>?
    public let relatedFileCount: Int
    /// The merge can add an attached file to the photo. Proton refuses one for a photo that is in an album (code
    /// 200303), while an album takes a photo together with its files. Only own albums count: for an album of another
    /// person the refusal is not proven, so Proton decides. A shared photo would show the file to others.
    func takesFiles(ownVolumeID: String) -> Bool {
        Self.takesFiles(isShared: isShared, isInOwnAlbum: isInOwnAlbum(ownVolumeID: ownVolumeID))
    }

    func isInOwnAlbum(ownVolumeID: String) -> Bool { albums.contains { $0.volumeID == ownVolumeID } }

    /// The albums of another person that hold the photo.
    func sharedAlbums(ownVolumeID: String) -> Set<SeriesAlbumReference> {
        Set(albums.filter { $0.volumeID != ownVolumeID })
    }

    /// The stored turn of the picture. More than one value is a damaged node.
    var orientations: Set<StoredDetail> { storedDetails.filter { $0.names("Camera", "Orientation") } }

    static func takesFiles(isShared: Bool, isInOwnAlbum: Bool) -> Bool { !isShared && !isInOwnAlbum }

    public init(
        isShared: Bool, byteSize: Int64?, albums: [SeriesAlbumReference] = [],
        fingerprint: ExactDuplicateFingerprint = ExactDuplicateFingerprint(), hasUnreadableDetails: Bool = false,
        storedDetails: Set<StoredDetail> = [], isFavorite: Bool? = nil, categoryTags: Set<Int>? = nil,
        relatedFileCount: Int = 0
    ) {
        self.isShared = isShared
        self.byteSize = byteSize
        self.albums = albums
        self.fingerprint = fingerprint
        self.hasUnreadableDetails = hasUnreadableDetails || !storedDetails.readableCamera
        self.storedDetails = storedDetails.filter { $0.isDetail(capturedAt: fingerprint.captureTime) }
        self.isFavorite = isFavorite
        self.categoryTags = categoryTags
        self.relatedFileCount = relatedFileCount
    }
}

extension Set where Element == StoredDetail {
    /// An opaque Camera object may contain duplicate keys. The reader wraps each canonical JSON field in an array.
    var readableCamera: Bool {
        var seen = Set<Data>()
        for detail in self where detail.section == Data("Camera".utf8) {
            guard let field = detail.field, seen.insert(field).inserted else { return false }
            if detail.names("Camera", "Orientation") {
                let value = try? JSONDecoder().decode([Int].self, from: detail.value)
                guard value?.count == 1, let turn = value?.first, (1...8).contains(turn) else { return false }
            }
        }
        return true
    }
}

/// One field of a stored metadata section with its value. Each part holds its exact UTF-8 bytes, so two names that
/// look alike but differ in their bytes, such as a precomposed and a decomposed "é", are different, and a dot in a
/// section name cannot make two fields look the same.
public struct StoredDetail: Hashable, Sendable, Encodable {
    /// The name of the section.
    public let section: Data
    /// The name of the field. Nil for a section that is no JSON object; then `value` is the whole section.
    public let field: Data?
    /// The value as canonical JSON, or the raw bytes of a section that is no JSON or whose fields repeat a name.
    public let value: Data

    public init(section: String, field: String?, value: Data) {
        self.section = Data(section.utf8)
        self.field = field.map { Data($0.utf8) }
        self.value = value
    }

    func names(_ section: String, _ field: String) -> Bool {
        self.section == Data(section.utf8) && self.field == Data(field.utf8)
    }

    /// False for two fields in which uploads of one photo differ: the time of its last change in the photo library,
    /// and a capture time in the second `captureTime`, which the fingerprint compares already.
    fileprivate func isDetail(capturedAt captureTime: Date?) -> Bool {
        if names("iOS.photos", "ModificationTime") { return false }
        guard names("Camera", "CaptureTime"), let captureTime,
            let text = (try? JSONDecoder().decode([String].self, from: value))?.first,
            let date = InternetDateParser().date(from: text)
        else { return true }
        return date.timeIntervalSince1970.rounded(.down) != captureTime.timeIntervalSince1970.rounded(.down)
    }
}

/// Two or more main photos of the own library with the same bytes, and after the node reads also the same metadata.
public struct ExactDuplicateGroup: Sendable, Equatable, Identifiable {
    /// The content hash, until the group splits by metadata. See `split(by:keepingIDWith:)`.
    public let id: String
    /// The keyed content hash that all members share.
    public let contentHash: String
    /// The key epoch of `contentHash`. A merge under another key reads nothing and writes nothing.
    public let hashKeyEpoch: String
    /// Active main photos, sorted by link ID.
    public let members: [PhotoUID]
    /// The metadata that every member has. Nil while the members' nodes were not read, as after a scan.
    public let fingerprint: ExactDuplicateFingerprint?

    var spansTrashRequests: Bool { ExactDuplicateFinder.spansTrashRequests(members.count) }

    public init(
        contentHash: String, hashKeyEpoch: String, members: [PhotoUID],
        fingerprint: ExactDuplicateFingerprint? = nil, id: String? = nil
    ) {
        self.id = id ?? contentHash
        self.contentHash = contentHash
        self.hashKeyEpoch = hashKeyEpoch
        self.members = members
        self.fingerprint = fingerprint
    }
}

/// How far the scan has read the state of the candidate photos.
public struct ExactDuplicateScanProgress: Sendable, Equatable {
    public let completed: Int
    public let total: Int

    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
}

/// The members of some groups in the order of the photo to keep, with the number of groups that the page covers. Every
/// dictionary is keyed by group ID. A group whose facts could not be read is not in `members` and keeps its fallback
/// order.
public struct ExactDuplicateRankingPage: Sendable, Equatable {
    public let members: [String: [PhotoUID]]
    public let groupCount: Int
    /// The size of one copy of each group in bytes, from the node reads of the ranking.
    public let byteSizes: [String: Int64]
    /// The shared members of each ranked group. A trash would end their sharing.
    public let shared: [String: Set<PhotoUID>]
    /// The facts of each member of each ranked group, as the ranking read them for the order.
    public let facts: [String: [PhotoUID: ExactDuplicateKeepFacts]]
    /// The size of each member of each ranked group in bytes, where its node states one.
    public let memberByteSizes: [String: [PhotoUID: Int64]]
    /// The metadata of each member of each ranked group. Only members with equal metadata are duplicates; a member
    /// without an entry is no duplicate.
    public let fingerprints: [String: [PhotoUID: ExactDuplicateFingerprint]]
    /// The stored fields of each member that the ranking read, including those that the fingerprint does not compare.
    public let storedDetails: [String: [PhotoUID: Set<StoredDetail>]]
    /// A checked member without tags has an incomplete read. Offline readers can omit this field.
    public let checkedRawTagMembers: Set<PhotoUID>
    public let rawTags: [PhotoUID: Set<Int>]
    /// The ranking ended with this page, because the connection was lost.
    public let connectionLost: Bool
    public let interruption: FailureCause?

    public init(
        members: [String: [PhotoUID]], groupCount: Int, byteSizes: [String: Int64] = [:],
        shared: [String: Set<PhotoUID>] = [:], facts: [String: [PhotoUID: ExactDuplicateKeepFacts]] = [:],
        memberByteSizes: [String: [PhotoUID: Int64]] = [:],
        fingerprints: [String: [PhotoUID: ExactDuplicateFingerprint]] = [:],
        storedDetails: [String: [PhotoUID: Set<StoredDetail>]] = [:],
        checkedRawTagMembers: Set<PhotoUID> = [], rawTags: [PhotoUID: Set<Int>] = [:],
        connectionLost: Bool = false, interruption: FailureCause? = nil
    ) {
        self.members = members
        self.groupCount = groupCount
        self.byteSizes = byteSizes
        self.shared = shared
        self.facts = facts
        self.memberByteSizes = memberByteSizes
        self.fingerprints = fingerprints
        self.storedDetails = storedDetails
        self.checkedRawTagMembers = checkedRawTagMembers
        self.rawTags = rawTags
        self.connectionLost = connectionLost
        self.interruption = interruption ?? (connectionLost ? .network : nil)
    }
}

/// How much of the library the content index covered when the groups were read. Every group found is exact; an
/// incomplete index can only miss groups.
public enum ExactDuplicateCoverage: Sendable, Equatable {
    case complete
    /// Photos whose content hash could not be read are missing.
    case incomplete(unresolvedCount: Int)
    /// The index is not built yet, or the check of its state failed.
    case indexing

    public var isComplete: Bool { self == .complete }
}

public struct ExactDuplicateScan: Sendable, Equatable {
    public let groups: [ExactDuplicateGroup]
    public let coverage: ExactDuplicateCoverage
    /// The size of one copy of a group in bytes, by content hash, where the local upload manifest knows it.
    public let byteSizes: [String: Int64]

    public init(groups: [ExactDuplicateGroup], coverage: ExactDuplicateCoverage, byteSizes: [String: Int64] = [:]) {
        self.groups = groups
        self.coverage = coverage
        self.byteSizes = byteSizes
    }
}

/// Why a merge leaves a duplicate in the library.
public enum ExactDuplicateKeepReason: String, Sendable, Equatable {
    /// The server did not return the complete photo, or its bytes differ from the group.
    case unreadable
    /// A related file, such as a Live Photo video or an original, has no copy under the kept photo.
    case relatedFileWithoutTwin
    /// The kept photo is in an album, so Proton takes no related file for it. The same merge fails again each time.
    case albumRefusesFile
    /// The extra file could not be copied safely; its source remains active.
    case copyFailed
    case copyStopped
    /// The copy waits for a known path without Low Data Mode.
    case waitingForWiFi
    /// The device has too little free space to stage the extra file; its source remains active.
    case deviceStorageFull
    /// The person's Proton storage cannot hold the extra file; its source remains active.
    case protonStorageFull
    /// The replacement of an edited photo still tracks the photo.
    case pendingEditReplacement
    /// A local source counts the photo as its backup, and the manifest cannot move that row to the kept photo.
    case neededByLocalSource
    /// The person shares the photo. A trash would end that sharing.
    case shared
    /// The metadata of the photo, such as its date or place, differ from the kept photo, so it is no duplicate.
    case differentDetails
    /// The group merges only as a whole, and another of its duplicates stays for its own reason.
    case keptWithItsGroup

    /// The extra file could not be copied now, so the same merge can work later.
    var isUnfinishedCopy: Bool {
        [.copyStopped, .copyFailed, .waitingForWiFi, .deviceStorageFull, .protonStorageFull].contains(self)
    }
}

public enum ExactDuplicateSkipReason: String, Sendable, Equatable {
    /// The photo to keep is no member of the group.
    case keptNotInGroup
    /// The photos root key changed after the scan.
    case keyChanged
    /// The photo to keep left the library.
    case keptLeftLibrary
    /// Fewer than two members are still in the library.
    case noDuplicateLeft
    /// The server did not return the complete photo to keep.
    case keptUnreadable
    /// The photo to keep left the library while the merge moved the duplicates to the trash, for example by a merge
    /// on another device that kept another member. The merge restored its duplicates and moved their rows back.
    case keptLeftLibraryDuringMerge
    /// The metadata of the photo to keep changed since the screen read them.
    case keptDetailsChanged
    /// The screen preselected the photo to keep, and another copy ranks first by the server facts of now, for example
    /// after a favorite was set on another device.
    case preselectionChanged
    /// A copy of a group that merges only as a whole left the library since the screen showed the group.
    case groupChanged
}

public typealias ExactDuplicateMergeAnswer = (id: String, result: Result<ExactDuplicateMergeOutcome, any Error>)

/// One group to merge and the photo to keep.
public struct ExactDuplicateMergeRequest: Sendable {
    public let group: ExactDuplicateGroup
    public let kept: PhotoUID
    /// Which metadata of a duplicate let the merge move it to the trash. Under `.keptCarriesEvery` the group merges
    /// only as a whole: when one copy cannot move, no copy moves.
    public let details: ExactDuplicateDetailRule
    /// Each action freezes the complete group. Only individual confirmation allows a shown difference.
    var shownDetails: [PhotoUID: (ExactDuplicateFingerprint, Set<StoredDetail>)]?

    /// A merge of copies with equal metadata.
    public init(group: ExactDuplicateGroup, kept: PhotoUID) {
        self.group = group
        self.kept = kept
        details = .equal
    }

    /// The merge that keeps the suggested copy of a review list, which carries every detail of the others.
    public init(group: ExactDuplicateGroup, suggestedKept kept: PhotoUID) {
        self.group = group
        self.kept = kept
        details = .keptCarriesEvery
    }

    /// The merge that keeps the marked copy after the person confirmed that details of the others leave. `shown` are the
    /// details of every copy that the list showed, and `givenUp` the other ones that it read and that leave.
    public init(
        group: ExactDuplicateGroup, confirmedChoice kept: PhotoUID, shown: [PhotoUID: ExactDuplicateFingerprint],
        givenUp: Set<Data> = []
    ) {
        self.group = group
        self.kept = kept
        details = .chosen(shown: shown, givenUp: givenUp)
    }
}

/// Which metadata of a duplicate, as the merge reads them again, let the merge move it to the trash.
public enum ExactDuplicateDetailRule: Sendable, Equatable {
    /// The duplicate has the same metadata as the kept photo.
    case equal
    /// The kept photo carries every detail that the duplicate carries. The review list of copies whose details differ
    /// keeps its suggested copy by this rule. The group merges only as a whole: a copy that is shared or in a shared
    /// album, whose metadata cannot all be read, or whose related file, such as a Live Photo video, cannot be copied to
    /// the kept photo keeps every copy of its group. The merge writes nothing unless the kept photo still carries every
    /// detail by the fresh metadata.
    case keptCarriesEvery
    /// The person confirmed the marked copy, and that the differing details of the other photos and of their
    /// attached files leave with them. The fresh details of every member must be the ones in `shown`, which the list
    /// showed. A stored field of a photo or a detail of an attached file leaves only when `givenUp` names it, see
    /// `ExactDuplicateKeepFacts`: one that came after the list read the copies keeps the group. Attached files, and the
    /// tags and albums of the photos, still have to reach the kept photo, and the group merges only as a whole. A stored
    /// orientation is subject to the same per-file confirmation as any other field.
    case chosen(shown: [PhotoUID: ExactDuplicateFingerprint], givenUp: Set<Data>)

    var isChosen: Bool {
        if case .chosen = self { return true }
        return false
    }

    var givenUp: Set<Data> {
        if case .chosen(_, let givenUp) = self { return givenUp }
        return []
    }

    /// The group merges only as a whole.
    var mergesOnlyAsWhole: Bool { self != .equal }

    /// A duplicate with `fingerprint` may move to the trash while `kept` stays. Under `.keptCarriesEvery` the whole
    /// group has passed `suggests(_:among:facts:)`, which already proves that `kept` carries every detail of
    /// each duplicate, so this rule adds nothing there.
    func admits(_ fingerprint: ExactDuplicateFingerprint, keeping kept: ExactDuplicateFingerprint) -> Bool {
        switch self {
        case .equal: fingerprint == kept
        case .keptCarriesEvery, .chosen: true
        }
    }

    /// The fresh metadata in `facts` still allow what the screen confirmed for `kept` among `members`.
    func suggests(
        _ kept: PhotoUID, among members: [PhotoUID], facts: [PhotoUID: ExactDuplicateNodeFacts]
    ) -> Bool {
        switch self {
        case .equal: return true
        case .chosen(let shown, let givenUp):
            guard let kept = facts[kept] else { return false }
            return members.allSatisfy { member in
                guard let fact = facts[member], shown[member] == fact.fingerprint else { return false }
                let lost = try? ExactDuplicateFinder.givenUp(
                    fact.storedDetails, of: member.nodeID, keeping: kept.storedDetails)
                return lost?.isSubset(of: givenUp) == true
            }
        case .keptCarriesEvery:
            guard let kept = facts[kept] else { return false }
            return members.allSatisfy {
                guard let fact = facts[$0], !fact.hasUnreadableDetails, !fact.fingerprint.matchesOnlyItsNode else {
                    return false
                }
                return fact.fingerprint.copyDetails.isSubset(of: kept.fingerprint.copyDetails)
                    && fact.storedDetails.isSubset(of: kept.storedDetails)
            }
        }
    }
}

public enum ExactDuplicateMergeOutcome: Sendable, Equatable {
    case merged(kept: PhotoUID, trashed: [PhotoUID], keptDuplicates: [PhotoUID: ExactDuplicateKeepReason])
    case skipped(ExactDuplicateSkipReason)
}

/// The facts that rank the members of a group for the photo to keep.
public struct ExactDuplicateKeepFacts: Sendable, Equatable {
    /// The person shares the photo with other people or by a link.
    public var isShared: Bool
    /// The photo is in an album that another person shares, so a trash would end its place there.
    public var isInSharedAlbum: Bool
    public var isInOwnAlbum: Bool
    public var isFavorite: Bool
    /// A local source of this device counts the photo as its backup. Only information: another device counts other
    /// copies, so this fact never ranks.
    public var isNamedByManifest: Bool
    public var captureDate: Date?
    /// What keeping this copy means for the attached files of the others. Nil when they could not be read.
    public var fileLoss: ExactDuplicateFileLoss?
    /// The details of the attached files, and the stored fields of the photos, that leave when this copy stays: a digest
    /// for each, bound to its photo or file. Only what was read is in it, and a confirmation gives up exactly these.
    public var givenUp: Set<Data>

    public init(
        isInOwnAlbum: Bool, isFavorite: Bool, isNamedByManifest: Bool, captureDate: Date?, isShared: Bool = false,
        isInSharedAlbum: Bool = false, fileLoss: ExactDuplicateFileLoss? = .init(), givenUp: Set<Data> = []
    ) {
        self.isShared = isShared
        self.isInSharedAlbum = isInSharedAlbum
        self.isInOwnAlbum = isInOwnAlbum
        self.isFavorite = isFavorite
        self.isNamedByManifest = isNamedByManifest
        self.captureDate = captureDate
        self.fileLoss = fileLoss
        self.givenUp = givenUp
    }
}

/// Finds exact duplicates in the own Proton library and merges them.
///
/// A group holds two or more active main photos with the same content hash in the current key epoch. The content
/// index of the backup dedupe supplies the hashes, so the scan reads no media bytes. The node reads of the ranking add
/// the metadata of each member (`ExactDuplicateFingerprint`); only members with equal metadata stay one group. Related files, photos of shared
/// albums, trashed photos, and drafts are never members. A merge keeps one member, gives it the favorite tag and the
/// own albums of the others, moves the rows of the upload manifest to it, and moves the others to Recently Deleted.
/// Every merge reads the server state again, so a retry after a failure repeats no write.
public struct ExactDuplicateFinder: Sendable {
    let checker: any UploadDuplicateChecking
    /// The backup's duplicate check. Its cached remote state still names the trashed duplicates after a merge.
    let resolver: any UploadIdentityResolving
    let index: any UploadRemoteContentIndexStore
    let identities: any UploadIdentityStore
    let journal: any EditReplacementJournaling
    /// The merges whose trash ran and whose kept photo was not confirmed yet.
    let mergeJournal: any ExactDuplicateMergeJournaling
    let remote: any ExactDuplicateRemote
    let albums: any SeriesAlbumCarryOver
    /// Receives the duration and the request count of each phase, never an identifier.
    let log: @Sendable (String) -> Void
    /// The metadata of earlier rankings, valid while the content index stands at the same cursor. Nil: every
    /// launch reads the nodes of all candidate groups again.
    let fingerprintCache: ExactDuplicateFingerprintCache?
    /// A user-initiated merge checks Low Data Mode before each download and upload.
    var copyNetwork: @Sendable () -> LibraryNetworkState = { LibraryRuntimeState.shared.snapshot().network }
    /// The heat and the memory pressure of the device; tests set their own.
    var runtimeState = LibraryRuntimeState.shared
    /// The parent of the related-file staging folder; tests give each case its own.
    var relatedFileStagingParent = FileManager.default.temporaryDirectory
    /// The volume and the favorites that the ranking reads once and shares across its pages.
    let rankingContext = ExactDuplicateRankingContext()
    /// The merges of this finder between their record and the check of their kept photo.
    let mergesInFlight = ExactDuplicateMergesInFlight()
    /// The checks of the pending merges, one at a time.
    let pendingChecks = ExactDuplicateTurns()
    /// The merges and the emptyings of Recently Deleted, one at a time.
    let mergeTurns = ExactDuplicateTurns()

    public init(
        checker: any UploadDuplicateChecking,
        resolver: any UploadIdentityResolving,
        index: any UploadRemoteContentIndexStore,
        identities: any UploadIdentityStore,
        journal: any EditReplacementJournaling,
        mergeJournal: any ExactDuplicateMergeJournaling,
        remote: any ExactDuplicateRemote,
        albums: any SeriesAlbumCarryOver,
        fingerprintCache: ExactDuplicateFingerprintCache? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.checker = checker
        self.resolver = resolver
        self.index = index
        self.identities = identities
        self.journal = journal
        self.mergeJournal = mergeJournal
        self.remote = remote
        self.albums = albums
        self.fingerprintCache = fingerprintCache
        self.log = log
    }

    /// Visibility reads that run at once. Each reads up to `UploadDedupePipeline.protonDuplicateBatchSize` links.
    static let visibilityConcurrency = 4
    /// Maximum concurrent reads for groups that need separate checks.
    static let rankingConcurrency = 4
    /// Groups in one page of the ranking.
    static let rankingPageSize = 24

    /// The groups of the current key epoch, largest first. The scan reads the index as it is: `prepareIndex` builds
    /// it, and the scan reports `.indexing` until a build has finished. The coverage comes from the local index, so a
    /// running build never holds the scan. A merge that waits for the check of its kept photo is checked first.
    /// `progress` receives how many candidate photos the visibility read has covered.
    public func duplicateGroups(
        progress: @escaping @Sendable (ExactDuplicateScanProgress) async -> Void = { _ in }
    ) async throws -> ExactDuplicateScan {
        await resolvePendingMerges()
        let start = ContinuousClock.now
        let epoch = try await checker.hashKeyEpoch()
        // The cursor of the content index comes before every read of this scan: saved details belong to it.
        let cursor = index.remoteContentIndexCheckpoint(hashKeyEpoch: epoch)?.eventID
        let coverage = coverage(hashKeyEpoch: epoch)
        // Known related files, such as Live Photo videos and originals, never are members.
        guard let candidates = index.remoteContentDuplicateGroups(hashKeyEpoch: epoch) else {
            throw UploadError.internalFailure(.identityManifestNotRead)
        }
        guard !candidates.isEmpty else {
            rankingContext.scope([], epoch: epoch)
            return ExactDuplicateScan(groups: [], coverage: coverage)
        }
        let volumeID = try await remote.ownPhotosVolumeID()
        fingerprintCache?.begin(volumeID: volumeID, hashKeyEpoch: epoch, eventID: cursor)
        let links = Set(candidates.values.joined()).sorted()
        let (visibility, requests) = try await visibility(of: links, progress: progress)
        log(
            "[Duplicates] scan candidates=\(candidates.count) links=\(links.count) visibilityRequests=\(requests) "
                + "duration=\(start.duration(to: .now))")
        let groups = candidates.compactMap { contentHash, links -> ExactDuplicateGroup? in
            let members = links.filter { visibility[$0]?.isActiveMain == true }.sorted()
            guard members.count > 1 else { return nil }
            return ExactDuplicateGroup(
                contentHash: contentHash, hashKeyEpoch: epoch,
                members: members.map { PhotoUID(volumeID: volumeID, nodeID: $0) })
        }
        let sorted = groups.sorted {
            $0.members.count != $1.members.count ? $0.members.count > $1.members.count : $0.contentHash < $1.contentHash
        }
        rankingContext.scope(sorted.flatMap(\.members), epoch: epoch)
        // The copies hold the same bytes, so a manifest row of any copy gives the size of all of them.
        let sizes = (index.remoteContentDuplicateSizes(hashKeyEpoch: epoch) ?? [:]).filter { candidates[$0.key] != nil }
        return ExactDuplicateScan(groups: sorted, coverage: coverage, byteSizes: sizes)
    }

    /// Reads the visibility of `links` in batches, `visibilityConcurrency` at once. Returns the request count too.
    private func visibility(
        of links: [String], progress: @escaping @Sendable (ExactDuplicateScanProgress) async -> Void
    ) async throws -> ([String: RemoteLinkVisibility], Int) {
        let size = UploadDedupePipeline.protonDuplicateBatchSize
        let batches = stride(from: 0, to: links.count, by: size).map { Array(links[$0..<min($0 + size, links.count)]) }
        await progress(ExactDuplicateScanProgress(completed: 0, total: links.count))
        let checker = checker
        let report: @Sendable (Int) async -> Void = { completed in
            await progress(
                ExactDuplicateScanProgress(completed: min(completed * size, links.count), total: links.count))
        }
        let reads = try await BoundedConcurrency.throwingMap(
            batches, limit: Self.visibilityConcurrency, progress: report
        ) {
            try await checker.linkVisibility(of: $0, requiresCompleteResponse: false)
        }
        let visibility = reads.reduce(into: [String: RemoteLinkVisibility]()) { $0.merge($1) { _, new in new } }
        return (visibility, batches.count)
    }

    /// Builds the content index when none exists, or brings it up to date, with the build of the backup. While the
    /// backup builds the index, this waits for that build and reports its progress; it never starts a second one.
    /// True when the index changed, so a new scan can find other groups. The build runs through the backup's resolver,
    /// so the sign-out waits for it like for a backup build.
    public func prepareIndex(
        progress: @escaping @Sendable (UploadRemoteIndexPreparationProgress) async -> Void
    ) async throws -> Bool {
        let epoch = try await checker.hashKeyEpoch()
        let before = (index.remoteContentIndexCheckpoint(hashKeyEpoch: epoch)?.eventID, indexHealth(epoch))
        try await resolver.prepareRemoteIndex(progress: progress)
        let after = (index.remoteContentIndexCheckpoint(hashKeyEpoch: epoch)?.eventID, indexHealth(epoch))
        return before != after
    }

    private func indexHealth(_ epoch: String) -> UploadRemoteContentIndexHealth {
        index.remoteContentIndexHealth(hashKeyEpoch: epoch)
    }

    private func coverage(hashKeyEpoch epoch: String) -> ExactDuplicateCoverage {
        guard index.remoteContentIndexCheckpoint(hashKeyEpoch: epoch) != nil else { return .indexing }
        switch indexHealth(epoch) {
        case .complete: return .complete
        case .degraded(_, let unresolved): return .incomplete(unresolvedCount: unresolved)
        case .unavailable: return .indexing
        }
    }

    /// The metadata that earlier rankings read for the members of `groups`, for each group whose members all have
    /// current details. The screen splits those groups by them before it reads any node.
    public func storedFingerprints(of groups: [ExactDuplicateGroup]) async -> [PhotoUID: ExactDuplicateFingerprint] {
        fingerprintCache?.details(of: groups) ?? [:]
    }

    /// The members of each group in an order that needs no request: the earliest capture date that the device knows,
    /// then the smallest link ID. The screens show it until the ranking has read the facts of the group.
    @concurrent public func fallbackMembers(of groups: [ExactDuplicateGroup]) async -> [String: [PhotoUID]] {
        let dates = await remote.captureDates(of: groups.flatMap(\.members))
        var facts: [PhotoUID: ExactDuplicateKeepFacts] = [:]
        for (uid, date) in dates {
            facts[uid] = ExactDuplicateKeepFacts(
                isInOwnAlbum: false, isFavorite: false, isNamedByManifest: false, captureDate: date)
        }
        return Dictionary(
            groups.map { ($0.id, Self.keepOrder($0.members, facts: facts)) },
            uniquingKeysWith: { first, _ in first })
    }

    /// Ranks the members of each group, page by page, and hands each page to `ranked`. One favorites listing and one
    /// manifest scan serve all groups. Each page reads album membership and sharing state together. Attached file reads
    /// run by group when more than one copy has files. A failed group read leaves its group in the fallback order.
    /// An interruption of the request stops the ranking.
    public func rankMembers(
        of groups: [ExactDuplicateGroup], ranked: @escaping @Sendable (ExactDuplicateRankingPage) async -> Void
    ) async {
        guard let epoch = groups.first?.hashKeyEpoch, groups.allSatisfy({ $0.hashKeyEpoch == epoch }) else { return }
        let start = ContinuousClock.now
        // The details of the scan that this ranking belongs to, taken before the first node read.
        let snapshot = fingerprintCache?.currentSnapshot()
        let members = groups.flatMap(\.members)
        let context: (volumeID: String, favorites: Set<PhotoUID>)
        await runtimeState.waitForDuplicateCheck(until: Self.permitsMerge, log: log)
        guard !Task.isCancelled else { return }
        do {
            context = try await rankingContext.value(for: members, epoch: epoch, remote: remote)
        } catch {
            log("[Duplicates] ranking without favorites; every group keeps its fallback order")
            await ranked(
                ExactDuplicateRankingPage(
                    members: [:], groupCount: groups.count,
                    connectionLost: ConnectionLossWait.isConnectionFailure(error), interruption: interruption(error)))
            return
        }
        let owners = identities.sources(withRemoteLinkIDs: Set(members.map(\.nodeID)))
        var failed = 0
        for pageStart in stride(from: 0, to: groups.count, by: Self.rankingPageSize) {
            await runtimeState.waitForDuplicateCheck(until: Self.permitsMerge, log: log)
            guard !Task.isCancelled else { return }
            let page = Array(groups[pageStart..<min(pageStart + Self.rankingPageSize, groups.count)])
            let facts: [String: GroupFacts]
            let fileLosses: [String: FileLosses]
            do {
                let reads = try await groupFacts(of: page.map(\.members))
                facts = Dictionary(
                    uniqueKeysWithValues: zip(page, reads).compactMap { group, read in read.map { (group.id, $0) } })
                fileLosses = try await attachedFileLosses(of: page, facts: facts, volumeID: context.volumeID)
            } catch {
                guard !Task.isCancelled else { return }
                log("[Duplicates] ranking interrupted")
                await ranked(
                    ExactDuplicateRankingPage(
                        members: [:], groupCount: groups.count - pageStart,
                        connectionLost: ConnectionLossWait.isConnectionFailure(error),
                        interruption: interruption(error) ?? .unknown))
                return
            }
            var order: [String: [PhotoUID]] = [:]
            var sizes: [String: Int64] = [:]
            var sharedMembers: [String: Set<PhotoUID>] = [:]
            var pageFacts: [String: [PhotoUID: ExactDuplicateKeepFacts]] = [:]
            var memberSizes: [String: [PhotoUID: Int64]] = [:]
            var fingerprints: [String: [PhotoUID: ExactDuplicateFingerprint]] = [:]
            var storedDetails: [String: [PhotoUID: Set<StoredDetail>]] = [:]
            var savedSizes: [String: [PhotoUID: Int64]] = [:]
            for group in page {
                guard let read = facts[group.id], let files = fileLosses[group.id] else {
                    failed += 1
                    continue
                }
                let shared = Set(group.members.filter { read[$0]?.isShared == true })
                if !shared.isEmpty { sharedMembers[group.id] = shared }
                if let size = group.members.lazy.compactMap({ read[$0]?.byteSize }).first(where: { $0 > 0 }) {
                    sizes[group.id] = size
                }
                let known = group.members.compactMap { member in
                    read[member]?.byteSize.flatMap { $0 > 0 ? (member, $0) : nil }
                }
                if !known.isEmpty {
                    memberSizes[group.id] = Dictionary(known, uniquingKeysWith: { first, _ in first })
                }
                fingerprints[group.id] = read.mapValues(\.fingerprint)
                storedDetails[group.id] = read.filter { !$0.value.hasUnreadableDetails }.mapValues(\.storedDetails)
                savedSizes[group.id] = read.mapValues(Self.savedSize)
                let losses = files.losses(among: group.members)
                let givenUp = Self.givenUp(nodes: read, files: files)
                var memberFacts: [PhotoUID: ExactDuplicateKeepFacts] = [:]
                for member in group.members {
                    memberFacts[member] = Self.keepFacts(
                        of: member, node: read[member], ownVolumeID: context.volumeID, favorites: context.favorites,
                        isNamedByManifest: !(owners?[member.nodeID] ?? []).isEmpty,
                        fileLoss: losses[member], givenUp: givenUp[member] ?? [])
                }
                // Each part with equal details becomes a group of its own, so each one starts with its copy to keep.
                let marked = Set(
                    Dictionary(grouping: group.members) { read[$0]?.fingerprint }.values.compactMap {
                        Self.preselected(
                            among: $0, nodes: read, facts: memberFacts, files: files,
                            volumeID: context.volumeID)
                    })
                let ranked = Self.keepOrder(group.members, facts: memberFacts)
                order[group.id] = ranked.filter(marked.contains) + ranked.filter { !marked.contains($0) }
                pageFacts[group.id] = memberFacts
            }
            guard !Task.isCancelled else { return }
            // Details of a successful read only, and only while the index still stands at the cursor of the scan.
            if let cache = fingerprintCache, let epoch = page.first?.hashKeyEpoch {
                cache.record(
                    fingerprints.values.reduce(into: [:]) { $0.merge($1) { first, _ in first } },
                    byteSizes: savedSizes.values.reduce(into: [:]) { $0.merge($1) { first, _ in first } },
                    for: snapshot, currentEventID: index.remoteContentIndexCheckpoint(hashKeyEpoch: epoch)?.eventID)
            }
            let reviewMembers = Set(
                page.flatMap { group -> [PhotoUID] in
                    guard let details = fingerprints[group.id],
                        group.fingerprint != nil || Set(details.values).count > 1
                    else { return [] }
                    return group.members
                })
            var stopped: (any Error)?
            let raw: [PhotoUID: Set<Int>]?
            do {
                raw = try await reviewTags(of: reviewMembers)
            } catch {
                stopped = error
                raw = nil
            }
            guard !Task.isCancelled else { return }
            await ranked(
                ExactDuplicateRankingPage(
                    members: order, groupCount: page.count, byteSizes: sizes, shared: sharedMembers,
                    facts: pageFacts, memberByteSizes: memberSizes, fingerprints: fingerprints,
                    storedDetails: storedDetails, checkedRawTagMembers: raw == nil ? [] : reviewMembers,
                    rawTags: raw ?? [:], connectionLost: stopped.map(ConnectionLossWait.isConnectionFailure) ?? false,
                    interruption: stopped.flatMap(interruption)))
            if stopped != nil { return }
        }
        log(
            "[Duplicates] ranking groups=\(groups.count) members=\(members.count) failedGroups=\(failed) "
                + "duration=\(start.duration(to: .now))")
    }

    private func reviewTags(of members: Set<PhotoUID>) async throws -> [PhotoUID: Set<Int>]? {
        guard !members.isEmpty else { return nil }
        do {
            guard let raw = try await checker.reviewTags(ofMainLinks: members.map(\.nodeID)) else { return nil }
            return Dictionary(
                uniqueKeysWithValues: members.compactMap { member in
                    raw[member.nodeID].map { (member, $0) }
                })
        } catch {
            if interruption(error) != nil { throw error }
            return [:]
        }
    }

    public func possibleCheckValidity() async -> @Sendable () -> Bool {
        let snapshot = await possibleDuplicateSnapshot()
        return { allowsReads(of: .standard, savedAt: snapshot) }
    }

    /// Different files of the library that belong together by `policy`. The candidates come from the
    /// stored timeline without a request. Each page reads only the unsaved members of its groups.
    /// Each known group contributes at most its first copy.
    /// When the read of a candidate group fails, or the check reached the read limit of `policy`, the copies of that
    /// group that needed a read are left out of the result. The check holds the details of one part of the candidates at
    /// a time and ends at the list limit. A missing prerequisite defers the check without replacing earlier results.
    public func possibleDuplicates(
        excluding known: [[PhotoUID]], policy: PossibleDuplicatePolicy
    ) async -> PossibleDuplicateCheck {
        let start = ContinuousClock.now
        guard let items = await remote.libraryItems() else { return .failed }
        guard !Task.isCancelled else { return .deferred }
        let candidates = policy.candidates(of: items, excluding: known)
        // Every part uses the same cursor, including any narrower reads of incomplete groups.
        let snapshot = candidates.isEmpty ? nil : await possibleDuplicateSnapshot()
        var groups: [PossibleDuplicateGroup] = []
        var fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [:]
        var sizes: [PhotoUID: Int64] = [:]
        var readsLeft = policy.readLimit
        var next = candidates.startIndex
        while next < candidates.endIndex, fingerprints.count < policy.listLimit, !Task.isCancelled {
            let first = next
            var photos = 0
            repeat {
                photos += candidates[next].count
                next += 1
            } while next < candidates.endIndex && photos + candidates[next].count <= policy.readLimit
            let part = Array(candidates[first..<next])
            let details: (fingerprints: [PhotoUID: ExactDuplicateFingerprint], byteSizes: [PhotoUID: Int64])
            do {
                guard
                    let read = try await self.details(
                        of: part, policy: policy, readsLeft: &readsLeft, snapshot: snapshot)
                else {
                    return .deferred
                }
                details = read
            } catch is CheckDeferred {
                return .deferred
            } catch {
                return .interrupted(interruption(error) ?? .unknown)
            }
            for group in policy.groups(of: part, fingerprints: details.fingerprints)
            where fingerprints.count < policy.listLimit {
                groups.append(group)
                for member in group.members {
                    fingerprints[member] = details.fingerprints[member]
                    sizes[member] = details.byteSizes[member]
                }
            }
        }
        guard !Task.isCancelled else { return .deferred }
        log(
            "possible duplicates candidates=\(candidates.count) checked=\(next) "
                + "nodeReads=\(policy.readLimit - readsLeft) groups=\(groups.count) duration=\(start.duration(to: .now))"
        )
        return .checked(PossibleDuplicateScan(groups: groups, byteSizes: sizes, fingerprints: fingerprints))
    }

    /// The details and sizes of `candidates`, saved ones first, then those of at most `readsLeft` node reads. Nil when
    /// `policy` allows no read now or needs saved details that are not there.
    private func details(
        of candidates: [[PhotoUID]], policy: PossibleDuplicatePolicy, readsLeft: inout Int,
        snapshot: ExactDuplicateFingerprintStore.Snapshot?
    ) async throws -> (fingerprints: [PhotoUID: ExactDuplicateFingerprint], byteSizes: [PhotoUID: Int64])? {
        guard allowsReads(of: policy, savedAt: snapshot) else { return nil }
        let lookup = fingerprintCache.map { $0.facts(of: candidates.flatMap { $0 }, in: snapshot) }
        let saved: [PhotoUID: ExactDuplicateFingerprintStore.Facts]
        let cache: ExactDuplicateFingerprintCache?
        // Without its saved details, the check of the same moment would replace its list with a few groups or none.
        if policy.rule == .sameMoment { guard case .found? = lookup else { return nil } }
        switch lookup {
        case .found(let facts):
            saved = facts
            cache = fingerprintCache
        case .absent, nil:
            saved = [:]
            cache = fingerprintCache
        case .unknown:
            // The saved facts cannot be read: every candidate is read again, and nothing is saved to that store.
            saved = [:]
            cache = nil
        }
        let unread = candidates.compactMap { members -> [PhotoUID]? in
            // A saved row without size information, such as one from before sizes were saved, is read again. A row of
            // a node that states no size holds zero, and a node without photo details matches no other copy; neither
            // is read again.
            let unsaved = members.filter { member in
                guard let row = saved[member] else { return true }
                return row.byteSize == nil && !row.fingerprint.matchesOnlyItsNode
            }
            guard !unsaved.isEmpty, unsaved.count <= readsLeft else { return nil }
            readsLeft -= unsaved.count
            return unsaved
        }
        var fingerprints = saved.mapValues(\.fingerprint)
        var sizes = saved.compactMapValues { Self.shownSize($0.byteSize) }
        var start = 0
        while start < unread.count {
            // Keep each candidate whole, even if a single group exceeds one node request.
            var end = start + 1
            var count = unread[start].count
            while end < unread.count, end - start < Self.rankingPageSize,
                count + unread[end].count <= PhotoUID.nodeBatchSize
            {
                count += unread[end].count
                end += 1
            }
            let page = Array(unread[start..<end])
            start = end
            let reads = try await groupFacts(
                of: page,
                reserveRetry: { count in
                    guard page.count > 1, count <= readsLeft else { return false }
                    readsLeft -= count
                    return true
                },
                beforeRead: {
                    // A merge that is already waiting has priority over the next page or fallback.
                    try await mergeTurns.runOrThrow {}
                    guard allowsReads(of: policy, savedAt: snapshot) else { throw CheckDeferred() }
                },
                save: { read in
                    guard let cache, let snapshot else { return }
                    let own = read.filter { $0.key.volumeID == snapshot.scope.volumeID }
                    cache.record(
                        own.mapValues(\.fingerprint), byteSizes: own.mapValues(Self.savedSize), for: snapshot,
                        currentEventID: index.remoteContentIndexCheckpoint(hashKeyEpoch: snapshot.scope.hashKeyEpoch)?
                            .eventID)
                })
            for case let read? in reads {
                fingerprints.merge(read.mapValues(\.fingerprint)) { _, read in read }
                sizes.merge(read.compactMapValues(Self.positiveSize)) { _, read in read }
            }
        }
        guard allowsReads(of: policy, savedAt: snapshot) else { return nil }
        return (fingerprints, sizes)
    }

    private struct CheckDeferred: Error {}

    /// Photos of the same moment also require a cool device, enough memory and a writable snapshot.
    private func allowsReads(
        of policy: PossibleDuplicatePolicy, savedAt snapshot: ExactDuplicateFingerprintStore.Snapshot?
    ) -> Bool {
        guard !Task.isCancelled, fingerprintCache?.currentSnapshot() == snapshot else { return false }
        if policy.rule == .sameMoment, snapshot == nil || !runtimeState.snapshot().allowsDuplicateCheck { return false }
        guard let snapshot else { return true }
        return index.remoteContentIndexCheckpoint(hashKeyEpoch: snapshot.scope.hashKeyEpoch)?.eventID
            == snapshot.eventID
    }

    /// A size above zero; zero and no size are never shown.
    private static func shownSize(_ size: Int64?) -> Int64? {
        size.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The size that a node states, when it states one above zero.
    private static func positiveSize(_ facts: ExactDuplicateNodeFacts) -> Int64? {
        shownSize(facts.byteSize)
    }

    /// The size to save for a node that was read: its size above zero, or zero for a node that states none, so the
    /// next check knows that the node was read and does not read it again. Zero is never shown.
    private static func savedSize(_ facts: ExactDuplicateNodeFacts) -> Int64 {
        positiveSize(facts) ?? 0
    }

    /// The snapshot of the latest scan, or a new one at the current cursor of the content index. Nil without a cache
    /// or a cursor: the check then reads every candidate and saves nothing.
    private func possibleDuplicateSnapshot() async -> ExactDuplicateFingerprintStore.Snapshot? {
        guard let fingerprintCache else { return nil }
        if let current = fingerprintCache.currentSnapshot() { return current }
        guard let epoch = try? await checker.hashKeyEpoch(), let volumeID = try? await remote.ownPhotosVolumeID()
        else { return nil }
        return fingerprintCache.currentSnapshot(
            orBeginAt: volumeID, hashKeyEpoch: epoch,
            eventID: index.remoteContentIndexCheckpoint(hashKeyEpoch: epoch)?.eventID)
    }

    private func interruption(_ error: any Error) -> FailureCause? {
        if Task.isCancelled || UploadError.isCancellation(error) { return .cancelled }
        let cause = (error as? any FailureClassifiable)?.failureCause
        if cause == .authentication || cause == .serviceTemporary || cause == .rateLimited { return cause }
        if UploadError.isTransientReadFailure(error) { return .network }
        return remote.requestFailure(error)
    }

    /// Only a failure specific to the photos permits a narrower read.
    private func isolatingNodes<Value>(_ read: () async throws -> Value) async throws -> Value? {
        do {
            return try await read()
        } catch {
            if interruption(error) != nil { throw error }
            return nil
        }
    }

    private typealias GroupFacts = [PhotoUID: ExactDuplicateNodeFacts]

    private func completeFacts(of members: [PhotoUID]) async throws -> GroupFacts {
        let read = try await remote.nodeFacts(of: members)
        guard Set(read.keys) == Set(members) else { throw UploadError.internalFailure(.linkVisibilityIncomplete) }
        return read
    }

    /// Keep complete groups in input order. Save them before a failure can interrupt the narrower reads.
    /// Ranking also retries a lone group. A similar-photo check only retries when it can narrow the request.
    private func groupFacts(
        of groups: [[PhotoUID]], reserveRetry: (Int) -> Bool = { _ in true },
        beforeRead: @escaping @Sendable () async throws -> Void = {},
        save: (@Sendable (GroupFacts) -> Void)? = nil
    ) async throws -> [GroupFacts?] {
        let members = groups.flatMap { $0 }
        try await beforeRead()
        let page = try await isolatingNodes { try await remote.rankingFacts(of: members) }
        var result = [GroupFacts?](repeating: nil, count: groups.count)
        try Task.checkCancellation()
        if let page, Set(page.members.keys).isSubset(of: members) {
            for (index, group) in groups.enumerated() where group.allSatisfy({ page.members[$0] != nil }) {
                result[index] = group.reduce(into: [:]) { $0[$1] = page.members[$1] }
            }
            save?(result.compactMap { $0 }.reduce(into: [:]) { $0.merge($1) { first, _ in first } })
        }
        let missing = groups.indices.filter { result[$0] == nil && reserveRetry(groups[$0].count) }
        guard !missing.isEmpty else { return result }
        let reads = try await BoundedConcurrency.throwingMap(missing, limit: Self.rankingConcurrency) {
            index -> GroupFacts? in
            try await beforeRead()
            let group = groups[index]
            guard let read = try await isolatingNodes({ try await completeFacts(of: group) }) else { return nil }
            try Task.checkCancellation()
            save?(read)
            return read
        }
        for (index, read) in zip(missing, reads) { result[index] = read }
        return result
    }

    /// What keeping one copy means for the attached files of the others.
    private struct FileLosses {
        typealias Loss = (count: ExactDuplicateFileLoss, givenUp: Set<Data>)
        /// The number of files of each copy that has some.
        let files: [PhotoUID: Int]
        /// Copies whose files have the same bytes and details share a set. A copy whose files cannot be read has none.
        var sets: [PhotoUID: Int] = [:]
        /// By the set of the kept copy and another set: what each copy of that set loses, and the details that leave
        /// with all of them.
        var pairs: [Int: [Int: Loss]] = [:]

        /// By kept copy. A copy is missing when its files or those of another one of `members` cannot be read.
        func losses(among members: [PhotoUID]) -> [PhotoUID: ExactDuplicateFileLoss] {
            let sources = members.filter { files[$0] != nil }
            let all = sources.reduce(0) { $0 + (files[$1] ?? 0) }
            let known = sources.compactMap { sets[$0] }
            let counts = Dictionary(grouping: known) { $0 }.mapValues(\.count)
            let bySet = counts.keys.reduce(into: [Int: ExactDuplicateFileLoss]()) { result, kept in
                let lost = counts.compactMap { source, count in pairs[kept]?[source].map { ($0.count, count) } }
                result[kept] = .init(
                    missing: lost.reduce(0) { $0 + $1.0.missing * $1.1 },
                    lesser: lost.reduce(0) { $0 + $1.0.lesser * $1.1 },
                    losesOrientation: lost.contains { $0.0.losesOrientation })
            }
            return members.reduce(into: [:]) { result, kept in
                if files[kept] == nil {
                    result[kept] = .init(missing: all)
                } else if sources.count == 1 {
                    result[kept] = .init()
                } else if known.count == sources.count {
                    result[kept] = sets[kept].flatMap { bySet[$0] }
                }
            }
        }
    }

    /// The ranking and the merge read the attached files with this function, so both mark the same copy. Only when more
    /// than one copy has files do we need their compounds and a node read of the files. A failed display read can
    /// leave a group unranked. During merge, a failed read must stop selection.
    private func fileLosses(
        of members: [PhotoUID], facts: GroupFacts, volumeID: String,
        mergeReads: [String: UploadCompoundSnapshot]? = nil
    ) async throws -> FileLosses {
        let files = members.reduce(into: [PhotoUID: Int]()) { files, member in
            if let count = facts[member]?.relatedFileCount, count > 0 { files[member] = count }
        }
        guard files.count > 1 else { return FileLosses(files: files) }
        let attached = members.filter { files[$0] != nil }
        // Display reads just these mains together. A merge already read its own fresh snapshots at this stage.
        let reads: [String: UploadCompoundSnapshot]
        if let mergeReads {
            reads = mergeReads
        } else {
            reads = try await checker.compounds(of: attached.map(\.nodeID), trashed: [], strict: false)
        }
        var compounds: [(member: PhotoUID, compound: UploadRemoteCompound)] = []
        for member in attached {
            let read = reads[member.nodeID]?.compound
            if mergeReads == nil,
                read?.main.linkID != member.nodeID || read?.related.count != files[member]
            {
                throw UploadError.internalFailure(.linkVisibilityIncomplete)
            }
            if let read { compounds.append((member, read)) }
        }
        let details = try await attachedFileDetails(
            of: compounds.map(\.compound), volumeID: volumeID, readsAlone: mergeReads == nil)
        return try Self.fileLosses(files: files, compounds: compounds, details: details)
    }

    private static func fileLosses(
        files: [PhotoUID: Int], compounds reads: [(member: PhotoUID, compound: UploadRemoteCompound)],
        details: [String: RelatedDetails]
    ) throws -> FileLosses {
        var losses = FileLosses(files: files)
        var numbers: [[[String]]: Int] = [:]
        var sets: [[UploadRemoteCompound]] = []
        for (member, compound) in reads {
            let key = Self.ordered(compound.related, by: details).compactMap { file in
                details[file.linkID].map { [file.contentHash, $0.order] }
            }
            guard key.count == compound.related.count else { continue }
            let number = numbers[key] ?? sets.count
            if number == sets.count {
                numbers[key] = number
                sets.append([])
            }
            sets[number].append(compound)
            losses.sets[member] = number
        }
        for (kept, keepers) in sets.enumerated() {
            for (source, copies) in sets.enumerated() where source != kept {
                var loss: FileLosses.Loss = (.init(), [])
                for copy in copies {
                    try Task.checkCancellation()
                    let twins = try Self.twins(of: copy, under: keepers[0], details: details)
                    loss.count = twins.loss
                    // Only details that leave name the copy that they leave with.
                    if twins.givenUp.isEmpty { break }
                    loss.givenUp.formUnion(twins.givenUp)
                }
                losses.pairs[kept, default: [:]][source] = loss
            }
        }
        return losses
    }

    /// `fileLosses` of each group by group ID, `rankingConcurrency` groups at once. A group whose read failed is missing.
    private func attachedFileLosses(
        of groups: [ExactDuplicateGroup], facts: [String: GroupFacts], volumeID: String
    ) async throws -> [String: FileLosses] {
        let losses = try await BoundedConcurrency.throwingMap(groups, limit: Self.rankingConcurrency) {
            group -> FileLosses? in
            guard let facts = facts[group.id] else { return nil }
            return try await isolatingNodes {
                try await fileLosses(of: group.members, facts: facts, volumeID: volumeID)
            }
        }
        return Dictionary(
            uniqueKeysWithValues: zip(groups, losses).compactMap { group, loss in loss.map { (group.id, $0) } })
    }

    /// See `ExactDuplicateKeepFacts.givenUp`. A field that cannot be encoded is left out, so no merge gives it up.
    private static func givenUp(nodes: GroupFacts, files: FileLosses) -> [PhotoUID: Set<Data>] {
        let alike = Dictionary(grouping: nodes) { $0.value.storedDetails }
        let fields = alike.keys.reduce(into: [Set<StoredDetail>: Set<Data>]()) { result, kept in
            for (source, copies) in alike where !source.isSubset(of: kept) && !Task.isCancelled {
                for copy in copies {
                    result[kept, default: []].formUnion(
                        (try? Self.givenUp(source, of: copy.key.nodeID, keeping: kept)) ?? [])
                }
            }
        }
        let attached = files.pairs.mapValues { $0.values.reduce(into: Set<Data>()) { $0.formUnion($1.givenUp) } }
        return nodes.reduce(into: [:]) { result, node in
            result[node.key] = (fields[node.value.storedDetails] ?? [])
                .union(files.sets[node.key].flatMap { attached[$0] } ?? [])
        }
    }

    private static func keepRanking(
        _ active: [PhotoUID], facts: GroupFacts, volumeID: String, favorites: Set<PhotoUID>, files: FileLosses
    ) -> [PhotoUID: ExactDuplicateKeepFacts] {
        let losses = files.losses(among: active)
        return Dictionary(
            uniqueKeysWithValues: active.map {
                (
                    $0,
                    Self.keepFacts(
                        of: $0, node: facts[$0], ownVolumeID: volumeID, favorites: favorites,
                        fileLoss: losses[$0])
                )
            })
    }

    /// The copy to keep of `members`: the first by `keepOrder`, unless another copy with the same shown details carries
    /// the stored fields and the attached files of the others and the first one does not. Files can be copied to the
    /// kept photo and stored fields cannot, so a copy with the fields of every other copy comes before one with every
    /// file. The ranking marks this copy, and the merge keeps it only while it is still the same one.
    private static func preselected(
        among members: [PhotoUID], nodes: GroupFacts, facts: [PhotoUID: ExactDuplicateKeepFacts], files: FileLosses,
        volumeID: String
    ) -> PhotoUID? {
        let first = keepOrder(members, facts: facts).first
        guard let first, let node = nodes[first], !node.isShared else { return first }
        let comparable = members.filter {
            nodes[$0]?.fingerprint == node.fingerprint && nodes[$0]?.isShared == false
        }
        let losses = files.losses(among: comparable)
        let covers = { losses[$0] == .init() }
        // The other copy never gives up a shared album of the first one: that copy would stay, and its group would stay
        // in the list. Without such a copy the first one stays and gets the missing files.
        let sharedAlbums = node.sharedAlbums(ownVolumeID: volumeID)
        let able = comparable.filter {
            guard let candidate = nodes[$0], !candidate.hasUnreadableDetails else { return false }
            return sharedAlbums.isSubset(of: candidate.albums)
                && node.storedDetails.isSubset(of: candidate.storedDetails)
        }
        let stored = comparable.reduce(into: Set<StoredDetail>()) { $0.formUnion(nodes[$1]?.storedDetails ?? []) }
        let detailed = able.filter { nodes[$0]?.storedDetails.isSuperset(of: stored) == true }
        let receiving = detailed.filter { nodes[$0]?.takesFiles(ownVolumeID: volumeID) == true }
        let choices =
            [detailed.filter(covers), receiving.contains(first) ? [first] : receiving, able.filter(covers)]
            .first { !$0.isEmpty } ?? []
        return keepOrder(choices, facts: facts).first ?? first
    }

    /// The details of the attached files of `compounds`, one node read for all. With `readsAlone`, a failed read makes
    /// each copy read alone. A request failure or an incomplete individual read stops the comparison.
    private func attachedFileDetails(
        of compounds: [UploadRemoteCompound], volumeID: String, readsAlone: Bool
    ) async throws -> [String: RelatedDetails] {
        let files = compounds.flatMap(\.related)
        do {
            let facts = try await completeFacts(of: files.map { PhotoUID(volumeID: volumeID, nodeID: $0.linkID) })
            return try Self.relatedDetails(for: files, facts: facts, volumeID: volumeID)
        } catch {
            guard readsAlone, compounds.count > 1, interruption(error) == nil else { throw error }
        }
        var details: [String: RelatedDetails] = [:]
        for compound in compounds {
            details.merge(try await attachedFileDetails(of: [compound], volumeID: volumeID, readsAlone: true)) {
                first, _ in first
            }
        }
        return details
    }

    /// The facts that rank `member`, from its node read and the favorites. Only the capture time of the node counts: a
    /// date that this device knows must not decide.
    static func keepFacts(
        of member: PhotoUID, node: ExactDuplicateNodeFacts?, ownVolumeID: String, favorites: Set<PhotoUID>,
        isNamedByManifest: Bool = false, fileLoss: ExactDuplicateFileLoss? = .init(),
        givenUp: Set<Data> = []
    ) -> ExactDuplicateKeepFacts {
        ExactDuplicateKeepFacts(
            isInOwnAlbum: node?.isInOwnAlbum(ownVolumeID: ownVolumeID) == true,
            isFavorite: favorites.contains(member), isNamedByManifest: isNamedByManifest,
            captureDate: node?.fingerprint.captureTime, isShared: node?.isShared == true,
            isInSharedAlbum: node?.sharedAlbums(ownVolumeID: ownVolumeID).isEmpty == false,
            fileLoss: fileLoss, givenUp: givenUp)
    }

    /// Ranks the photo to keep first: a shared photo, a photo in an album that another person shares, a photo in an
    /// own album, a favorite, the earliest capture date, and then the smallest link ID. A missing fact ranks last.
    /// Every device reads these facts the same from the server, so every device ranks the same copy first. Whether
    /// this device backed a copy up does not count.
    public static func keepOrder(_ members: [PhotoUID], facts: [PhotoUID: ExactDuplicateKeepFacts]) -> [PhotoUID] {
        members.sorted { lhs, rhs in
            let left = facts[lhs]
            let right = facts[rhs]
            for (l, r) in [
                (left?.isShared, right?.isShared), (left?.isInSharedAlbum, right?.isInSharedAlbum),
                (left?.isInOwnAlbum, right?.isInOwnAlbum), (left?.isFavorite, right?.isFavorite),
            ] where (l ?? false) != (r ?? false) {
                return l ?? false
            }
            switch (left?.captureDate, right?.captureDate) {
            case (let l?, let r?) where l != r: return l < r
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.nodeID < rhs.nodeID
            }
        }
    }

    /// Attempts of the read of `kept` after the trash. When every attempt fails, the merge stays in `mergeJournal`,
    /// and the next scan or merge reads `kept` again.
    static let keptReadAttempts = 3
    /// Maximum source links in one Proton trash request.
    public static let maximumTrashRequestSize = 50
    /// The copies of a group with this many members do not fit into one trash request.
    static func spansTrashRequests(_ members: Int) -> Bool { members - 1 > maximumTrashRequestSize }
    /// One Stop can leave at most this many groups in the request already on its way.
    static let maximumGroupsPerTrash = 4
    /// The wait between two attempts of that read.
    var keptReadRetryDelay: Duration = .milliseconds(500)

    /// Keeps `kept` and moves the other members of `group` to Recently Deleted.
    ///
    /// The merge reads every member again and leaves a member whose trash could lose data: a photo whose metadata
    /// differ from `kept`, a related file without a copy under `kept`, a photo that the edit replacement still tracks,
    /// or a photo that a local source needs and whose manifest row cannot move. The favorite tag and the own albums move to `kept` first, then the manifest
    /// rows, and then the trash. A crash after any step leaves the next step to a retry: the carried state reads as
    /// done, moved rows name `kept`, and trashed members are no members anymore. When `kept` left the library during
    /// the trash, the merge restores the duplicates, so one copy always stays. A merge records its trash in
    /// `mergeJournal` first: after a failed trash, a failed read, or the end of the process, the next scan or merge
    /// reads `kept` again.
    /// The merge keeps the marked copy only while the fresh ranking still selects it.
    public func merge(_ group: ExactDuplicateGroup, keeping kept: PhotoUID) async throws -> ExactDuplicateMergeOutcome {
        try await merge([ExactDuplicateMergeRequest(group: group, kept: kept)])[0].get()
    }

    /// Independent groups can share a trash request. A large group keeps one choice across requests.
    public func merge(
        _ requests: [ExactDuplicateMergeRequest]
    ) async -> [Result<ExactDuplicateMergeOutcome, any Error>] {
        await merge(requests, in: ExactDuplicateMergeRun(members: requests.flatMap(\.group.members))).map(\.result)
    }

    /// Merges groups in bounded windows. The favorites
    /// listing and the album listing come from `run`, which reads each once for all its batches.
    ///
    /// Each group reads its server state, checks its local rows, and carries over the required files and details.
    /// A group records its intent before it moves rows and sends its trash request. On cancellation, remaining groups
    /// stop writing and return `CancellationError` when they have no outcome.
    ///
    /// A preselected photo to keep is ranked again with the favorites of the run: the ranking of the screen can predate
    /// a favorite set since. A failed listing fails its group. The carry-over also takes the favorite tags that the
    /// compound reads of the group show, so a favorite set elsewhere during the run moves to the kept photo.
    ///
    /// A merge waits while Recently Deleted is emptied (`excludingMerges(_:)`), and the emptying waits for a running
    /// merge.
    ///
    /// A lost connection or a stop of `run` ends the merge: the answer then has no results for the requests after the last
    /// one that ran. In the background, each group waits while the device is hot or short of memory.
    public func merge(
        _ requests: [ExactDuplicateMergeRequest], in run: ExactDuplicateMergeRun
    ) async -> [ExactDuplicateMergeAnswer] {
        do {
            return try await mergeTurns.runOrThrow {
                var results: [ExactDuplicateMergeAnswer] = []
                var windowEnd = 0
                while results.count < requests.count {
                    await waitForDevice(in: run)
                    guard !run.admissionClosed else { break }
                    if Task.isCancelled {
                        results += requests.dropFirst(results.count).map {
                            ($0.group.id, .failure(CancellationError()))
                        }
                        break
                    }
                    // A fallback can finish only a prefix. Never admit new groups into that window.
                    if results.count == windowEnd { windowEnd += Self.windowSize(requests[windowEnd...]) }
                    let answers = await mergeInTurn(Array(requests[results.count..<windowEnd]), in: run)
                    results += answers
                    // The model counts failures before the first write once it decides which groups to defer.
                    for answer in answers where run.networkBeforeWriteFailure(answer.id) == nil {
                        run.finishGroup()
                    }
                    if answers.endsWithLostConnection || run.admissionClosed
                        || (answers.isEmpty && Task.isCancelled)
                    {
                        break
                    }
                }
                return results
            }
        } catch {
            return requests.map { ($0.group.id, .failure(error)) }
        }
    }

    private static func permitsMerge(_ state: LibraryRuntimeSnapshot) -> Bool {
        state.executionOpportunity < .backgroundPermitted || state.allowsDuplicateCheck
    }

    /// Runs `body`, which empties Recently Deleted, while no merge of this finder runs, and holds new merges until it
    /// ends. A merge that trashed its copies between the check of the open merges and the emptying would lose them for
    /// good. Throws `CancellationError` without running `body` when the task is cancelled while it waits, also when the
    /// cancellation arrives as the turn passes to it: a cancelled emptying deletes nothing.
    public func excludingMerges(_ body: () async throws -> Void) async throws {
        try await mergeTurns.runOrThrow {
            try Task.checkCancellation()
            try await body()
        }
    }

    private func waitForDevice(in run: ExactDuplicateMergeRun) async {
        guard !Self.permitsMerge(runtimeState.snapshot()) else { return }
        await run.waitForDevice { await runtimeState.waitForDuplicateCheck(until: Self.permitsMerge) }
    }

    private func admits(_ run: ExactDuplicateMergeRun, finishingFile: Bool = false) -> Bool {
        let closed = finishingFile ? run.copiesStopped : run.admissionClosed
        return !Task.isCancelled && !closed && Self.permitsMerge(runtimeState.snapshot())
    }

    /// Keep a large group whole. A repeated main or a different volume or epoch starts another window.
    private static func windowSize(_ requests: ArraySlice<ExactDuplicateMergeRequest>) -> Int {
        let first = requests[requests.startIndex]
        var links = Set<String>()
        var count = 0
        for request in requests.prefix(maximumGroupsPerTrash) {
            let group = request.group
            guard !request.details.isChosen, group.hashKeyEpoch == first.group.hashKeyEpoch,
                group.members.contains(request.kept), group.members.count > 1,
                group.members.count + links.count <= maximumTrashRequestSize,
                group.members.allSatisfy({ $0.volumeID == first.kept.volumeID && links.insert($0.nodeID).inserted })
            else { break }
            count += 1
        }
        return max(1, count)
    }

    /// Bind the answer to the frozen request before planning can skip a group or split the window.
    private struct MergeSlot {
        let id: String
        var result: Result<ExactDuplicateMergeOutcome, any Error>?

        func answer(or error: any Error) -> ExactDuplicateMergeAnswer {
            (id, result ?? .failure(error))
        }
    }

    private func mergeInTurn(
        _ requests: [ExactDuplicateMergeRequest], in run: ExactDuplicateMergeRun
    ) async -> [ExactDuplicateMergeAnswer] {
        // Staging left by an ended process goes before this batch's first copy. A run with a registered copy, or a
        // folder that stays unclean, makes no copy in this batch.
        let stagingClear =
            !run.hasRegisteredCopies
            && BackupLocalDataPurge.emptyRelatedFileStaging(temporaryDirectory: relatedFileStagingParent)
        // A shared read may fall back to one group. Only the final attempt can prove a safe failure.
        run.beginAttempt(requests)
        let recoveryHadNoWork = mergeJournal.pendingMerges()?.isEmpty == true
        await resolvePendingMerges()
        var results = requests.map { MergeSlot(id: $0.group.id) }
        let journalError = UploadError.internalFailure(.duplicateMergeJournalNotUpdated)
        guard let pending = mergeJournal.pendingMerges(), mergeJournal.prepareForWrites() == .ready else {
            return results.map { $0.answer(or: journalError) }
        }
        var pendingLinks: [String: Set<String>] = [:]
        for intent in pending { pendingLinks[intent.volumeID, default: []].formUnion(intent.links) }
        var favorites: Set<PhotoUID> = []
        let members = requests.flatMap(\.group.members)
        if !members.isEmpty, !Task.isCancelled {
            do {
                favorites = try await run.favorites(among: members, remote: remote)
            } catch {
                if recoveryHadNoWork {
                    run.noteUnchangedFailures(requests.map(\.group.id), network: runtimeState.snapshot().network)
                }
                let count = ConnectionLossWait.isConnectionFailure(error) ? 1 : results.count
                return results.prefix(count).map { $0.answer(or: error) }
            }
        }
        var shared = requests.count > 1
        var reading: MergeRead?
        if shared {
            do {
                guard try await checker.hashKeyEpoch() == requests[0].group.hashKeyEpoch,
                    try await remote.ownPhotosVolumeID() == requests[0].kept.volumeID
                else {
                    return await mergeInTurn([requests[0]], in: run)
                }
                let read = try await readMembers(members, strict: false)
                // A missing compound can also mean that one main in the page is no longer active.
                if members.contains(where: { read.compounds[$0.nodeID]?.compound == nil }) {
                    return await mergeInTurn([requests[0]], in: run)
                }
                reading = read
            } catch {
                if ConnectionLossWait.isConnectionFailure(error) {
                    if recoveryHadNoWork {
                        run.noteUnchangedFailures([requests[0].group.id], network: runtimeState.snapshot().network)
                    }
                    return [results[0].answer(or: error)]
                }
                return await mergeInTurn([requests[0]], in: run)
            }
        }
        var plans: [(index: Int, plan: PlannedMerge)] = []
        planning: for (index, request) in requests.enumerated() where !Task.isCancelled {
            guard request.group.members.allSatisfy({ pendingLinks[$0.volumeID]?.contains($0.nodeID) != true }) else {
                results[index].result = .failure(journalError)
                continue
            }
            if request.details.isChosen && request.group.spansTrashRequests {
                results[index].result = .success(.skipped(.groupChanged))
                continue
            }
            do {
                switch try await plan(
                    request, rankingFavorites: favorites, reading: reading)
                {
                case .skipped(let reason):
                    results[index].result = .success(.skipped(reason))
                    // The screen ranks the group again and must not take the favorites that it holds.
                    if reason == .preselectionChanged { rankingContext.invalidate() }
                case .planned(let plan):
                    // Files with verified twins can stay in the window. A transfer or an album write
                    // runs alone. Reuse this plan when it is first, otherwise finish the prefix.
                    if shared
                        && (!plan.relatedCopies.isEmpty
                            || plan.candidates.contains(where: { candidate in
                                plan.nodeFacts[candidate.member]?.isInOwnAlbum(ownVolumeID: plan.volumeID) == true
                            }))
                    {
                        results.removeSubrange(max(1, index)...)
                        if index == 0 {
                            shared = false
                            plans.append((index, plan))
                        }
                        break planning
                    }
                    plans.append((index, plan))
                }
            } catch {
                let disconnected = ConnectionLossWait.isConnectionFailure(error)
                if recoveryHadNoWork {
                    // Only a disconnect abandons the earlier plans before they can write.
                    let unsent = disconnected ? plans.map { results[$0.index].id } : []
                    run.noteUnchangedFailures(unsent + [request.group.id], network: runtimeState.snapshot().network)
                }
                results[index].result = .failure(error)
                if disconnected {
                    return results.prefix(index + 1).map { $0.answer(or: error) }
                }
            }
        }
        if !Task.isCancelled, !plans.isEmpty {
            // One manifest scan serves every member. A store that cannot tell keeps every duplicate.
            let owners = identities.sources(
                withRemoteLinkIDs: Set(
                    plans.flatMap {
                        $0.plan.candidates.flatMap(\.links) + $0.plan.relatedCopies.flatMap(\.links)
                    }))
            for position in plans.indices {
                do {
                    // A group that copies files runs alone. Prove all its twins again after the last upload.
                    let copied = try await preserveRelatedFiles(
                        in: &plans[position].plan, owners: owners, run: run, stagingClear: stagingClear)
                    try await proveCopies(copied, in: &plans[position].plan, run: run)
                } catch is CheckDeferred {
                    return []
                } catch {
                    results[plans[position].index].result = .failure(error)
                    continue
                }
                // Copy work awaited remote changes; re-read local owners for those groups before deciding moves.
                let currentOwners =
                    plans[position].plan.relatedCopies.isEmpty
                    ? owners
                    : identities.sources(
                        withRemoteLinkIDs: Set(plans[position].plan.candidates.flatMap(\.links)))
                decide(&plans[position].plan, owners: currentOwners)
                if plans[position].plan.keepsWholeGroup {
                    // One duplicate stays, so every duplicate of the group stays, and the outcome names each of them.
                    let plan = plans[position].plan
                    for member in plan.submitted where member != plan.kept && plan.keptDuplicates[member] == nil {
                        plans[position].plan.keptDuplicates[member] = .keptWithItsGroup
                    }
                    plans[position].plan.trashable = []
                    plans[position].plan.moves = []
                    plans[position].plan.members = []
                }
                let plan = plans[position].plan
                if plan.trashable.isEmpty {
                    results[plans[position].index].result = .success(
                        .merged(kept: plan.kept, trashed: [], keptDuplicates: plan.keptDuplicates))
                }
            }
            let writes = plans.filter { !$0.plan.trashable.isEmpty }
            if !writes.isEmpty {
                do {
                    // Every candidate has a complete tag list. A stale listing must not add back a removed star.
                    let written = writes.flatMap { $0.plan.trashable + [$0.plan.kept] }
                    let tagged = Set(writes.flatMap(\.plan.taggedFavorites)).intersection(written)
                    if !favorites.intersection(written).isSubset(of: tagged) { rankingContext.invalidate() }
                    rankingContext.noteFavorites(tagged)
                    // One album listing serves the run: an own album whose cover leaves gets the kept photo.
                    let covers = try await run.covers(albums: albums)
                    if shared {
                        let memberships = try await CurrentAlbumCarryOver(base: albums).ownAlbumIDsByPhoto(
                            containing: writes.flatMap(\.plan.trashable), ownVolumeID: requests[0].kept.volumeID)
                        if let special = writes.first(where: { _, plan in
                            !plan.missingTags.isEmpty
                                || plan.trashable.contains { member in
                                    memberships[member]?.isEmpty == false || covers.values.contains(member.nodeID)
                                        || (tagged.contains(member) && !tagged.contains(plan.kept))
                                }
                        }) {
                            return await mergeInTurn(Array(requests.prefix(max(1, special.index))), in: run)
                        }
                    }
                    guard !shared || admits(run) else { return [] }
                    switch await write(
                        writes, shared: shared, favorites: tagged, covers: covers, owners: owners, run: run,
                        into: &results)
                    {
                    case .finished: break
                    case .isolate: return await mergeInTurn([requests[0]], in: run)
                    case .sharedReadFailed(let error): throw error
                    case .held: return results.prefix { $0.result != nil }.map { $0.answer(or: CancellationError()) }
                    }
                } catch {
                    if shared {
                        guard ConnectionLossWait.isConnectionFailure(error) else {
                            return await mergeInTurn([requests[0]], in: run)
                        }
                        // Shared album and final reads precede all writes. A prior skip keeps its own answer.
                        if recoveryHadNoWork {
                            run.noteUnchangedFailures(
                                writes.map { results[$0.index].id }, network: runtimeState.snapshot().network)
                        }
                    }
                    for (index, _) in writes { results[index].result = .failure(error) }
                }
            }
        }
        return results.map { $0.answer(or: CancellationError()) }
    }

    /// A group whose server state allows a merge, with the members that a trash could take.
    private struct PlannedMerge {
        let kept: PhotoUID
        let contentHash: String
        let epoch: String
        let volumeID: String
        /// The active copies of the group, without those that stay on their own.
        var submitted: [PhotoUID]
        var candidates: [(member: PhotoUID, links: Set<String>, moves: [UploadRemoteLinkMove])] = []
        var relatedCopies: [RelatedCopy] = []
        var keptDuplicates: [PhotoUID: ExactDuplicateKeepReason] = [:]
        /// The members that the trash takes, and the rows that move with them. `decide` fills both.
        var trashable: [PhotoUID] = []
        var moves: [UploadRemoteLinkMove] = []
        /// The trashable members with their moves, as `mergeJournal` records them.
        var members: [ExactDuplicateMergeIntent.Member] = []
        /// The kept photo and the candidates whose compound read shows Proton's favorite tag.
        var taggedFavorites: [PhotoUID] = []
        /// The tags of the kept photo and of each candidate, as the compound reads show them.
        var keptTags: Set<Int> = []
        var memberTags: [PhotoUID: Set<Int>] = [:]
        var relatedAtPlanning: [PhotoUID: Set<String>] = [:]

        /// The category tags of the members that the trash takes and the kept photo lacks. The favorite tag is no
        /// category: the carry-over of the favorite writes it.
        var missingTags: [Int] {
            trashable.reduce(into: Set<Int>()) { $0.formUnion(memberTags[$1] ?? []) }
                .subtracting(keptTags).subtracting([PhotoTag.favorites.rawValue]).sorted()
        }
        var carriedAlbums: Set<SeriesAlbumReference>?
        var expectedAlbums: Set<SeriesAlbumReference> {
            let own = trashable.flatMap { nodeFacts[$0]?.albums ?? [] }.filter { $0.volumeID == volumeID }
            return Set(nodeFacts[kept]?.albums ?? []).union(own)
        }
        var detailRule = ExactDuplicateDetailRule.equal
        var dispatchRequirements: [String: RecoveryRequirements] = [:]
        var waivedDetails: Set<Data>?
        var nodeFacts: [PhotoUID: ExactDuplicateNodeFacts] = [:]
        /// The whole group chose the kept photo, so no request of a large group leaves a copy out.
        var spansTrashRequests = false
        var mergesOnlyAsWhole: Bool { spansTrashRequests || detailRule.mergesOnlyAsWhole }
        /// One submitted copy stays, so every one of them stays.
        var keepsWholeGroup: Bool {
            mergesOnlyAsWhole && !keptDuplicates.isEmpty && submitted.contains { keptDuplicates[$0] != nil }
        }

        /// Report stopped file copies separately. The admission check also blocks every unsent trash.
        func excludingStoppedCopies(in run: ExactDuplicateMergeRun) -> PlannedMerge {
            guard run.copiesStopped else { return self }
            var filtered = self
            filtered.keepMembers(relatedCopies.reduce(into: [:]) { $0[$1.member] = .copyStopped })
            return filtered
        }

        mutating func keepMembers(_ reasons: [PhotoUID: ExactDuplicateKeepReason]) {
            guard !reasons.isEmpty else { return }
            var excluded: Set<String> = []
            for member in trashable {
                guard let reason = reasons[member] ?? (mergesOnlyAsWhole ? .keptWithItsGroup : nil) else { continue }
                keptDuplicates[member] = reason
                excluded.insert(member.nodeID)
            }
            trashable.removeAll { excluded.contains($0.nodeID) }
            members.removeAll { excluded.contains($0.link) }
            moves = members.flatMap(\.moves)
        }

        /// The members that can move, also those whose files are not copied yet, with their links and content hashes.
        var sources: [(member: PhotoUID, links: Set<String>, hashes: [String: String])] {
            candidates.map { candidate in
                let hashes = candidate.moves.map { ($0.from, $0.contentHash) }
                return (candidate.member, candidate.links, Dictionary(hashes, uniquingKeysWith: { first, _ in first }))
            } + relatedCopies.map { ($0.member, $0.links, $0.hashes) }
        }

        func intent(trashedAt: Int64, successors: [String]?) -> ExactDuplicateMergeIntent {
            ExactDuplicateMergeIntent(
                volumeID: volumeID, kept: kept.nodeID, contentHash: contentHash, hashKeyEpoch: epoch, members: members,
                trashedAt: trashedAt, successors: successors,
                recoveryRequirements: dispatchRequirements.filter { link, _ in
                    link == kept.nodeID || members.contains { $0.link == link }
                }, waivedDetails: waivedDetails)
        }
    }

    private enum MergePlan {
        case skipped(ExactDuplicateSkipReason)
        case planned(PlannedMerge)
    }

    /// A snapshot belongs to one stage only. Dispatch always reads again after all carry-over work.
    private struct MergeRead {
        let visibility: [String: RemoteLinkVisibility]
        let compounds: [String: UploadCompoundSnapshot]
        let facts: GroupFacts
    }

    private func readMembers(_ members: [PhotoUID], strict: Bool) async throws -> MergeRead {
        let links = members.map(\.nodeID)
        let visibility = try await checker.linkVisibility(batching: links, requiresCompleteResponse: true)
        if strict { try Self.requireMainRoles(visibility.values) }
        guard let volume = members.first?.volumeID, links.allSatisfy({ visibility[$0]?.isActiveMain == true }) else {
            return MergeRead(visibility: visibility, compounds: [:], facts: [:])
        }
        let compounds = try await checker.compounds(of: links, trashed: [], strict: strict)
        let related = strict ? Set(compounds.values.flatMap { $0.compound?.related.map(\.linkID) ?? [] }) : []
        let facts = try await remote.nodeFacts(
            of: members + related.sorted().map { PhotoUID(volumeID: volume, nodeID: $0) })
        return MergeRead(visibility: visibility, compounds: compounds, facts: facts)
    }

    /// Reads the server state of the group again: the key, the members in the library, and each compound. `details`
    /// decides which duplicates the fresh metadata let the trash take. With `rankingFavorites`, `kept` is a
    /// preselection, and the active members are ranked again with these favorites.
    private func plan(
        _ request: ExactDuplicateMergeRequest, rankingFavorites: Set<PhotoUID>?, reading: MergeRead? = nil
    ) async throws -> MergePlan {
        let (group, kept, details) = (request.group, request.kept, request.details)
        guard group.members.contains(kept) else { return .skipped(.keptNotInGroup) }
        let epoch = try await checker.hashKeyEpoch()
        guard epoch == group.hashKeyEpoch else { return .skipped(.keyChanged) }
        let volumeID = try await remote.ownPhotosVolumeID()
        guard group.members.allSatisfy({ $0.volumeID == volumeID }), Set(group.members).count == group.members.count
        else { return .skipped(.groupChanged) }
        let read: MergeRead
        do {
            if let reading { read = reading } else { read = try await readMembers(group.members, strict: false) }
        } catch UploadError.internalFailure(.linkVisibilityIncomplete) {
            return .skipped(.groupChanged)
        } catch is DecodingError {
            return .skipped(.groupChanged)
        }
        let visibility = read.visibility
        let active = group.members.filter { member in
            guard let state = visibility[member.nodeID] else { return false }
            return Self.isExplicitMain(state) && state.isActive
        }
        guard active.contains(kept) else { return .skipped(.keptLeftLibrary) }
        guard active.count == group.members.count else {
            let others = group.members.filter { $0 != kept }
            let left = others.allSatisfy { member in
                guard let state = visibility[member.nodeID] else { return false }
                return Self.isExplicitMain(state) && !state.isActive
            }
            return .skipped(left && !details.mergesOnlyAsWhole ? .noDuplicateLeft : .groupChanged)
        }
        guard active.count > 1 else { return .skipped(.noDuplicateLeft) }
        let compounds = read.compounds
        guard let keptCompound = compounds[kept.nodeID]?.compound,
            keptCompound.main.contentHash == group.contentHash,
            Self.agreesWithRelatedNames(visibility[kept.nodeID], compound: keptCompound)
        else { return .skipped(.keptUnreadable) }

        var plan = PlannedMerge(
            kept: kept, contentHash: group.contentHash, epoch: epoch, volumeID: volumeID, submitted: active)
        // One node read for each member of this group gives the metadata and the sharing state.
        let activeMembers = Set(active)
        let facts = read.facts.filter { activeMembers.contains($0.key) }
        // The screen offered the group for the metadata that it read. When the kept photo has other metadata now, the
        // screen reads the group again.
        guard let keptFingerprint = facts[kept]?.fingerprint else { return .skipped(.keptUnreadable) }
        guard let keptFacts = facts[kept], !keptFacts.hasUnreadableDetails else {
            return .skipped(.keptUnreadable)
        }
        if let shown = request.shownDetails {
            for member in active {
                guard let node = facts[member], !node.hasUnreadableDetails, let expected = shown[member],
                    node.fingerprint == expected.0, node.storedDetails == expected.1
                else { return .skipped(.groupChanged) }
            }
        }
        if details.mergesOnlyAsWhole {
            for member in active where member != kept {
                guard let source = facts[member],
                    let reason = Self.detailsKeepReason(
                        source, keeping: keptFacts, rule: details, volumeID: volumeID), reason != .differentDetails
                else { continue }
                plan.keptDuplicates[member] = reason
            }
            // Report the shared or unreadable copy and keep the whole group.
            if !plan.keptDuplicates.isEmpty {
                for member in active where member != kept && plan.keptDuplicates[member] == nil {
                    plan.keptDuplicates[member] = .keptWithItsGroup
                }
                return .planned(plan)
            }
        }
        guard details.suggests(kept, among: active, facts: facts) else { return .skipped(.groupChanged) }
        if let shown = group.fingerprint, shown != keptFingerprint { return .skipped(.keptDetailsChanged) }
        let hasEqualDetails = active.allSatisfy { facts[$0]?.fingerprint == keptFingerprint }
        var hasUnreadableCopy = false
        // Every device ranks the same server facts, so every device that keeps the marked copy keeps the same one.
        if let listed = rankingFavorites {
            // The favorites of a run can predate a favorite that another device set or removed since. The compound
            // reads are fresh, so their favorite tags rank. Only a member without a compound ranks by the listing.
            let favorites = Set(
                active.filter { member in
                    guard let compound = compounds[member.nodeID]?.compound else { return listed.contains(member) }
                    return compound.isFavorite
                })
            let files = try await fileLosses(
                of: active, facts: facts, volumeID: volumeID, mergeReads: compounds)
            let ranking = Self.keepRanking(active, facts: facts, volumeID: volumeID, favorites: favorites, files: files)
            let isMarked: Bool
            if details == .equal || hasEqualDetails {
                isMarked =
                    Self.preselected(among: active, nodes: facts, facts: ranking, files: files, volumeID: volumeID)
                    == kept
                // With unknown files, another device can mark another copy.
                hasUnreadableCopy = ranking.values.contains { $0.fileLoss == nil }
            } else if case .keep(kept, _)? = ExactDuplicateKeepSuggestion.decide(
                in: active, fingerprintOf: { facts[$0]?.fingerprint },
                storedDetailsOf: { facts[$0]?.storedDetails }, factsOf: { ranking[$0] })
            {
                isMarked = true
            } else {
                isMarked = false
            }
            // Another copy than the screen marked: nothing moves, and the screen reads the group again.
            guard isMarked else { return .skipped(.preselectionChanged) }
        }
        if keptCompound.isFavorite { plan.taggedFavorites.append(kept) }
        plan.keptTags = keptCompound.tags
        plan.relatedAtPlanning[kept] = Set(keptCompound.related.map(\.linkID))
        plan.detailRule = details
        plan.spansTrashRequests = group.spansTrashRequests
        plan.nodeFacts = facts
        // The group's link states are read at the first unreadable member. A complete answer stands for the later
        // unreadable members; an answer that omits a member does not, so the next one reads again.
        var checkedLinkStates = false
        for member in plan.submitted where member != kept {
            try Task.checkCancellation()
            guard let source = facts[member] else {
                plan.keptDuplicates[member] = .unreadable
                continue
            }
            let reason = Self.detailsKeepReason(source, keeping: keptFacts, rule: details, volumeID: volumeID)
            let read = compounds[member.nodeID]?.compound
            if read == nil, !checkedLinkStates {
                let current = try await checker.linkVisibility(batching: group.members.map(\.nodeID))
                checkedLinkStates = group.members.allSatisfy { current[$0.nodeID] != nil }
                if let currentKept = current[kept.nodeID], currentKept.hasExplicitPhotoState,
                    currentKept.isActiveMain,
                    group.members.filter({ $0 != kept }).allSatisfy({ other in
                        guard let state = current[other.nodeID], state.hasExplicitPhotoState else { return false }
                        return !state.isActive
                    })
                {
                    return .skipped(.noDuplicateLeft)
                }
            }
            guard let compound = read, compound.main.contentHash == group.contentHash,
                Self.agreesWithRelatedNames(visibility[member.nodeID], compound: compound)
            else {
                hasUnreadableCopy = true
                plan.keptDuplicates[member] = reason == .shared ? .shared : .unreadable
                continue
            }
            plan.relatedAtPlanning[member] = Set(compound.related.map(\.linkID))
            plan.memberTags[member] = compound.tags
            if let reason {
                plan.keptDuplicates[member] = reason
                continue
            }
            let missingTags = compound.tags.subtracting(keptCompound.tags)
            guard missingTags.allSatisfy({ PhotoTag(rawValue: $0) != nil }) else {
                plan.keptDuplicates[member] = .differentDetails
                continue
            }
            // The trash takes the related files along. Each needs a copy under the kept photo.
            guard let twins = UploadRemoteReplacementSafety.relatedTwins(of: compound, under: keptCompound) else {
                if facts[kept]?.takesFiles(ownVolumeID: volumeID) == true {
                    plan.relatedCopies.append(
                        RelatedCopy(
                            member: member, source: compound,
                            missing: Self.missingRelated(compound, under: keptCompound)))
                } else {
                    plan.keptDuplicates[member] =
                        facts[kept]?.isShared == true ? .relatedFileWithoutTwin : .albumRefusesFile
                }
                continue
            }
            let memberMoves =
                [UploadRemoteLinkMove(from: member.nodeID, to: kept.nodeID, contentHash: group.contentHash)]
                + compound.related.compactMap { file in
                    twins[file.linkID].map {
                        UploadRemoteLinkMove(from: file.linkID, to: $0.linkID, contentHash: file.contentHash)
                    }
                }
            plan.candidates.append((member, Set([member.nodeID] + compound.related.map(\.linkID)), memberMoves))
            if compound.isFavorite { plan.taggedFavorites.append(member) }
        }
        // A copy that stays keeps a group that merges only as a whole, so no file is copied for it.
        if hasUnreadableCopy || active.contains(where: { facts[$0]?.hasUnreadableDetails != false })
            || plan.keepsWholeGroup
        {
            for member in active where member != kept && plan.keptDuplicates[member] == nil {
                plan.keptDuplicates[member] = .keptWithItsGroup
            }
            plan.candidates.removeAll()
            plan.relatedCopies.removeAll()
        }
        return .planned(plan)
    }

    private static func detailsKeepReason(
        _ source: ExactDuplicateNodeFacts, keeping kept: ExactDuplicateNodeFacts,
        rule: ExactDuplicateDetailRule, volumeID: String
    ) -> ExactDuplicateKeepReason? {
        guard rule.admits(source.fingerprint, keeping: kept.fingerprint) else { return .differentDetails }
        if endsSharing(of: source, keeping: kept, rule: rule, volumeID: volumeID) { return .shared }
        guard !source.hasUnreadableDetails, !kept.hasUnreadableDetails else { return .unreadable }
        guard rule.isChosen || source.storedDetails.isSubset(of: kept.storedDetails) else { return .differentDetails }
        return nil
    }

    /// The trash of `source` would end its sharing. Carry-over can only add the kept photo to albums in the own volume.
    private static func endsSharing(
        of source: ExactDuplicateNodeFacts, keeping kept: ExactDuplicateNodeFacts, rule: ExactDuplicateDetailRule,
        volumeID: String
    ) -> Bool {
        let albums = source.sharedAlbums(ownVolumeID: volumeID)
        return source.isShared || (rule.mergesOnlyAsWhole ? !albums.isEmpty : !albums.isSubset(of: kept.albums))
    }

    private struct RelatedCopy {
        let member: PhotoUID
        let source: UploadRemoteCompound
        let missing: [UploadRemoteCompound.File]
        var links: Set<String> { Set([member.nodeID] + source.related.map(\.linkID)) }
        var hashes: [String: String] {
            Dictionary(
                ([source.main] + source.related).map { ($0.linkID, $0.contentHash) },
                uniquingKeysWith: { first, _ in first })
        }
    }

    /// One twin satisfies one occurrence only; the kept main never stands for a related file.
    private static func missingRelated(
        _ source: UploadRemoteCompound, under kept: UploadRemoteCompound
    ) -> [UploadRemoteCompound.File] {
        var used: Set<String> = []
        return source.related.filter {
            UploadRemoteReplacementSafety.contentTwin(of: $0, among: kept.related, used: &used) == nil
        }
    }

    /// A member whose copies ended verified, with the twins that its own check found.
    private struct CopiedRelatedFiles {
        let copy: RelatedCopy
        var twins: [String: UploadRemoteCompound.File]
    }

    /// Returns the verified copies; `proveCopies` adds them as candidates. A failed member remains active while
    /// already-added twins may remain.
    private func preserveRelatedFiles(
        in plan: inout PlannedMerge, owners: [String: [UploadSourceIdentity]]?, run: ExactDuplicateMergeRun,
        stagingClear: Bool
    ) async throws -> [CopiedRelatedFiles] {
        var copied: [CopiedRelatedFiles] = []
        if plan.mergesOnlyAsWhole {
            for source in plan.sources {
                plan.keptDuplicates[source.member] = localKeepReason(
                    links: source.links, hashes: source.hashes, epoch: plan.epoch, owners: owners)
            }
        }
        run.expectFiles(plan.relatedCopies.reduce(0) { $0 + $1.missing.count })
        for copy in plan.relatedCopies {
            if plan.keepsWholeGroup { break }
            try Task.checkCancellation()
            if let reason = localKeepReason(links: copy.links, hashes: copy.hashes, epoch: plan.epoch, owners: owners) {
                plan.keptDuplicates[copy.member] = reason
                continue
            }
            guard stagingClear else {
                plan.keptDuplicates[copy.member] = .copyFailed
                continue
            }
            do {
                let snapshot = plan
                let twins = try await run.copying { try await self.copyRelatedFiles(copy, under: snapshot, in: run) }
                copied.append(CopiedRelatedFiles(copy: copy, twins: twins))
            } catch {
                try keepSource(copy.member, after: error, in: &plan, run: run)
            }
        }
        return copied
    }

    /// Reads every copied member again after all copies of the batch, and adds only the members whose twins still
    /// cover their source.
    private func proveCopies(
        _ copied: [CopiedRelatedFiles], in plan: inout PlannedMerge, run: ExactDuplicateMergeRun
    ) async throws {
        var proven = copied
        var failed: Set<PhotoUID> = []
        for index in proven.indices {
            let copy = proven[index].copy
            do {
                let snapshot = plan
                proven[index].twins = try await run.copying {
                    try await self.verifiedTwins(copy, under: snapshot, in: run)
                }
            } catch {
                failed.insert(copy.member)
                try keepSource(copy.member, after: error, in: &plan, run: run)
            }
        }
        for (copy, twins) in proven.map({ ($0.copy, $0.twins) }) where !failed.contains(copy.member) {
            let moves =
                [UploadRemoteLinkMove(from: copy.member.nodeID, to: plan.kept.nodeID, contentHash: plan.contentHash)]
                + copy.source.related.compactMap { file in
                    twins[file.linkID].map {
                        UploadRemoteLinkMove(from: file.linkID, to: $0.linkID, contentHash: file.contentHash)
                    }
                }
            plan.candidates.append((copy.member, copy.links, moves))
            plan.memberTags[copy.member] = copy.source.tags
            if copy.source.isFavorite { plan.taggedFavorites.append(copy.member) }
        }
    }

    /// A failed or stopped copy keeps its source active; a cancelled task ends the merge, also when the cleanup of its
    /// staging failed.
    private func keepSource(
        _ member: PhotoUID, after error: any Error, in plan: inout PlannedMerge, run: ExactDuplicateMergeRun
    ) throws {
        try Task.checkCancellation()
        if run.copiesStopped && UploadError.isCancellation(error) {
            plan.keptDuplicates[member] = .copyStopped
            return
        }
        if error is CheckDeferred || error is CancellationError || ConnectionLossWait.isConnectionFailure(error) {
            throw error
        }
        // The transfer names no cause, so the network state does.
        if error as? ExactDuplicateRelatedFileTransferError == .copyFailed(.transfer),
            !copyNetwork().isReachable
        {
            throw URLError(.notConnectedToInternet)
        }
        plan.keptDuplicates[member] = Self.keepReason(for: error as? ExactDuplicateRelatedFileTransferError)
    }

    /// Only a typed transfer failure names its cause; every other failure is a plain copy failure.
    private static func keepReason(for error: ExactDuplicateRelatedFileTransferError?) -> ExactDuplicateKeepReason {
        switch error {
        case .waitingForWiFi: .waitingForWiFi
        case .copyFailed(.capacity): .deviceStorageFull
        case .copyFailed(.accountStorage): .protonStorageFull
        default: .copyFailed
        }
    }

    private func copyRelatedFiles(
        _ copy: RelatedCopy, under plan: PlannedMerge, in run: ExactDuplicateMergeRun
    ) async throws -> [String: UploadRemoteCompound.File] {
        for file in copy.missing {
            try Task.checkCancellation()
            defer { run.finishFile() }
            guard let tags = file.copyTags else {
                throw ExactDuplicateRelatedFileTransferError.copyFailed(.integrity)
            }
            let current = try await copyContext(copy, under: plan, in: run)
            guard Self.missingRelated(copy.source, under: current).contains(where: { $0.linkID == file.linkID }) else {
                continue
            }
            try await remote.copyRelatedFile(
                file, tags: tags, to: plan.kept, checker: checker,
                folder: BackupLocalDataPurge.relatedFileStagingDirectory(temporaryDirectory: relatedFileStagingParent),
                checkNetwork: checkCopyNetwork, progress: run.transfer
            ) {
                // A pause alone lets the staged file finish so resume needs no second download.
                let fresh = try await copyContext(copy, under: plan, in: run, finishingFile: true)
                return Self.missingRelated(copy.source, under: fresh).contains { $0.linkID == file.linkID }
            }
        }
        return try await verifiedTwins(copy, under: plan, in: run)
    }

    /// A fresh read of both compounds; every related file of the source needs its own twin under the kept photo.
    private func verifiedTwins(
        _ copy: RelatedCopy, under plan: PlannedMerge, in run: ExactDuplicateMergeRun
    ) async throws -> [String: UploadRemoteCompound.File] {
        let verified = try await copyContext(copy, under: plan, in: run)
        guard let twins = UploadRemoteReplacementSafety.relatedTwins(of: copy.source, under: verified) else {
            throw ExactDuplicateRelatedFileTransferError.copyFailed(.integrity)
        }
        try Task.checkCancellation()
        return twins
    }

    /// Both mains, sharing, source membership and key epoch must still support this additive copy.
    /// Read the kept compound last, immediately before the caller's upload decision or final verification.
    private func copyContext(
        _ copy: RelatedCopy, under plan: PlannedMerge, in run: ExactDuplicateMergeRun, finishingFile: Bool = false
    ) async throws -> UploadRemoteCompound {
        await waitForDevice(in: run)
        try Task.checkCancellation()
        guard admits(run, finishingFile: finishingFile) else { throw CheckDeferred() }
        guard try await checker.hashKeyEpoch() == plan.epoch else {
            throw ExactDuplicateRelatedFileTransferError.copyFailed(.integrity)
        }
        let visibility = try await checker.linkVisibility(batching: [copy.member.nodeID, plan.kept.nodeID])
        let facts = try await remote.nodeFacts(of: [copy.member, plan.kept])
        guard visibility[copy.member.nodeID]?.isActiveMain == true,
            visibility[plan.kept.nodeID]?.isActiveMain == true,
            let sourceFacts = facts[copy.member], let keptFacts = facts[plan.kept], !keptFacts.isShared,
            Self.detailsKeepReason(sourceFacts, keeping: keptFacts, rule: plan.detailRule, volumeID: plan.volumeID)
                == nil,
            let source = try await checker.compound(ofMainLink: copy.member.nodeID),
            source.tags == copy.source.tags,
            source.main.contentHash == plan.contentHash, source.related.count == copy.source.related.count,
            copy.source.related.allSatisfy({ expected in
                source.related.contains { $0.linkID == expected.linkID && $0.contentHash == expected.contentHash }
            }),
            let kept = try await checker.compound(ofMainLink: plan.kept.nodeID),
            kept.main.contentHash == plan.contentHash
        else { throw ExactDuplicateRelatedFileTransferError.copyFailed(.transfer) }
        try Task.checkCancellation()
        return kept
    }

    private func checkCopyNetwork() async throws {
        try await ConnectionLossWait.shared.untilConnected()
        try ExactDuplicateRelatedFileTransfer.requireMergeNetwork(copyNetwork())
    }

    /// The same local guard admits copy work and decides the final verified row moves.
    private func localKeepReason(
        links: Set<String>, hashes: [String: String], epoch: String, owners: [String: [UploadSourceIdentity]]?
    ) -> ExactDuplicateKeepReason? {
        guard !journal.namesAnyLink(links) else { return .pendingEditReplacement }
        let isCovered = { (row: UploadSourceIdentity, linkID: String) -> Bool in
            guard let record = identities.record(for: row), record.provesUpload, record.remoteLinkID == linkID,
                record.hashKeyEpoch == epoch
            else { return false }
            return hashes[linkID] == record.contentHash
        }
        guard !identities.isNeededElsewhere(links, except: isCovered, sources: { owners?[$0] }) else {
            return .neededByLocalSource
        }
        return nil
    }

    /// Local identity/edit guards run again after copy work before admitting any verified candidate to trash.
    private func decide(_ plan: inout PlannedMerge, owners: [String: [UploadSourceIdentity]]?) {
        for candidate in plan.candidates {
            let hashes = Dictionary(
                candidate.moves.map { ($0.from, $0.contentHash) }, uniquingKeysWith: { first, _ in first })
            if let reason = localKeepReason(links: candidate.links, hashes: hashes, epoch: plan.epoch, owners: owners) {
                plan.keptDuplicates[candidate.member] = reason
                continue
            }
            plan.trashable.append(candidate.member)
            plan.moves += candidate.moves
            plan.members.append(.init(link: candidate.member.nodeID, moves: candidate.moves))
        }
    }

    private func localDispatchRefusals(
        for plan: PlannedMerge, owners: [String: [UploadSourceIdentity]]?
    ) -> [PhotoUID: ExactDuplicateKeepReason] {
        let members = Dictionary(uniqueKeysWithValues: plan.members.map { ($0.link, $0.moves) })
        var reasons: [PhotoUID: ExactDuplicateKeepReason] = [:]
        for member in plan.trashable {
            let moves = members[member.nodeID] ?? []
            let hashes = Dictionary(uniqueKeysWithValues: moves.map { ($0.from, $0.contentHash) })
            reasons[member] = localKeepReason(
                links: Set(hashes.keys), hashes: hashes, epoch: plan.epoch, owners: owners)
        }
        return reasons
    }

    private enum RankingChange: Error { case changed }

    private struct DispatchProof {
        var refused: [PhotoUID: ExactDuplicateKeepReason] = [:]
        var requirements: [String: RecoveryRequirements] = [:]
        var members: [ExactDuplicateMergeIntent.Member] = []
        /// The details that the check after the trash does not ask for: those that the person gives up with the confirmed
        /// choice, and those of an attached file whose twin stays.
        var waivedDetails: Set<Data>?
    }

    private static func agreesWithRelatedNames(
        _ visibility: RemoteLinkVisibility?, compound: UploadRemoteCompound
    ) -> Bool {
        guard let names = visibility?.relatedPhotoLinkIDs else { return true }
        return names == Set(compound.related.map(\.linkID))
    }

    private func dispatchProof(
        for plan: PlannedMerge, marksFavorite: Bool, read: MergeRead, epoch: String
    ) throws -> DispatchProof {
        let members = plan.submitted
        let links = Set(members.map(\.nodeID))
        let visibility = read.visibility
        let compounds = read.compounds.filter { links.contains($0.key) }.compactMapValues(\.compound)
        let related = Set(compounds.values.flatMap { $0.related.map(\.linkID) })
        let facts = read.facts.filter { links.contains($0.key.nodeID) || related.contains($0.key.nodeID) }
        let copyMembers = Set(plan.relatedCopies.map(\.member))
        let refuseGroup = { (reason: ExactDuplicateKeepReason) in
            Dictionary(
                uniqueKeysWithValues: plan.trashable.map { ($0, copyMembers.contains($0) ? .copyFailed : reason) })
        }
        let childDetails = try Self.relatedDetails(
            for: compounds.values.flatMap(\.related), facts: facts, volumeID: plan.volumeID)
        if plan.detailRule == .equal && epoch == plan.epoch && compounds.count == members.count {
            let attached = members.compactMap { member -> (PhotoUID, UploadRemoteCompound)? in
                guard let compound = compounds[member.nodeID], !compound.related.isEmpty else { return nil }
                return (member, compound)
            }
            let files = try Self.fileLosses(
                files: Dictionary(uniqueKeysWithValues: attached.map { ($0.0, $0.1.related.count) }),
                compounds: attached, details: childDetails)
            let favorites = Set(members.filter { compounds[$0.nodeID]?.isFavorite == true })
            let ranking = Self.keepRanking(
                members, facts: facts, volumeID: plan.volumeID, favorites: favorites, files: files)
            guard !ranking.values.contains(where: { $0.fileLoss == nil }),
                Self.preselected(among: members, nodes: facts, facts: ranking, files: files, volumeID: plan.volumeID)
                    == plan.kept
            else { throw RankingChange.changed }
        }
        guard epoch == plan.epoch,
            members.allSatisfy({ member in
                guard let compound = compounds[member.nodeID], compound.main.linkID == member.nodeID,
                    let node = facts[member], node.relatedFileCount == compound.related.count,
                    Self.singleValues(for: compound, facts: node) != nil,
                    Self.agreesWithRelatedNames(visibility[member.nodeID], compound: compound),
                    let planned = plan.relatedAtPlanning[member]
                else { return false }
                let named = Set(compound.related.map(\.linkID))
                return visibility[member.nodeID]?.isActiveMain == true && compound.main.contentHash == plan.contentHash
                    && (member == plan.kept ? planned.isSubset(of: named) : planned == named)
                    && (member == plan.kept || compound.tags == plan.memberTags[member])
            }), let kept = compounds[plan.kept.nodeID], kept.main.contentHash == plan.contentHash,
            let keptFacts = facts[plan.kept], let keeperValues = Self.singleValues(for: kept, facts: keptFacts)
        else { return .init(refused: refuseGroup(.unreadable)) }
        if plan.trashable.contains(where: { member in
            guard let current = facts[member] else { return false }
            return Self.endsSharing(of: current, keeping: keptFacts, rule: plan.detailRule, volumeID: plan.volumeID)
        }) {
            return .init(refused: refuseGroup(.shared))
        }
        let expectedAlbums = plan.carriedAlbums ?? plan.expectedAlbums
        let favorite = PhotoTag.favorites.rawValue
        let expectedTags = plan.keptTags.union(plan.missingTags).union(marksFavorite ? [favorite] : [])
        guard Set(keptFacts.albums) == expectedAlbums, kept.tags == expectedTags,
            members.allSatisfy({ member in
                guard let current = facts[member], let planned = plan.nodeFacts[member] else { return false }
                return current.fingerprint == planned.fingerprint && current.storedDetails == planned.storedDetails
                    && current.isShared == planned.isShared
                    && (member == plan.kept || Set(current.albums) == Set(planned.albums))
            })
        else { return .init(refused: refuseGroup(.differentDetails)) }
        if plan.mergesOnlyAsWhole,
            !plan.detailRule.suggests(plan.kept, among: members, facts: facts)
        {
            return .init(refused: refuseGroup(.differentDetails))
        }
        guard related.allSatisfy({ childDetails[$0] != nil }) else { return .init(refused: refuseGroup(.unreadable)) }
        let bindings = Dictionary(uniqueKeysWithValues: plan.members.map { ($0.link, $0.moves) })
        var proof = DispatchProof()
        var waived: Set<Data> = []
        let keeper = try Self.recoveryRequirements(
            for: kept, facts: keptFacts, related: childDetails, sharedChild: false)
        proof.requirements[plan.kept.nodeID] = keeper
        for member in plan.trashable {
            guard let compound = compounds[member.nodeID], let sourceFacts = facts[member],
                let moves = bindings[member.nodeID],
                let values = Self.singleValues(for: compound, facts: sourceFacts)
            else { return .init(refused: refuseGroup(.unreadable)) }
            if let reason = Self.detailsKeepReason(
                sourceFacts, keeping: keptFacts, rule: plan.detailRule, volumeID: plan.volumeID)
            {
                return .init(refused: refuseGroup(reason))
            }
            guard plan.detailRule.isChosen || keeperValues.preserved.contains(values),
                Set(sourceFacts.albums).isSubset(of: keptFacts.albums),
                compound.tags == plan.memberTags[member], compound.tags.isSubset(of: kept.tags),
                !copyMembers.contains(member) || !keptFacts.isShared,
                Self.confirmsDispatchBindings(moves, from: compound, to: kept),
                compound.related.allSatisfy({
                    facts[PhotoUID(volumeID: plan.volumeID, nodeID: $0.linkID)]?.isShared == false
                }),
                let verifiedMoves = try Self.dispatchMoves(
                    from: compound, to: kept, childDetails: childDetails, rule: plan.detailRule)
            else { return .init(refused: refuseGroup(.differentDetails)) }
            // The check after the trash asks for the details of the file that stays, not of the one that leaves.
            var expected = childDetails
            for move in verifiedMoves where move.from != member.nodeID {
                guard let left = childDetails[move.from], let twin = childDetails[move.to],
                    left.signature != twin.signature
                else { continue }
                expected[move.from] = twin
                waived.formUnion(left.signature.map { RecoveryRequirements.waiver(of: $0, on: move.from) })
            }
            proof.requirements[member.nodeID] = try Self.recoveryRequirements(
                for: compound, facts: sourceFacts, related: expected, sharedChild: false)
            proof.members.append(.init(link: member.nodeID, moves: verifiedMoves))
        }
        if plan.detailRule.isChosen {
            let carried = try keeper.mainDetails.union(RecoveryRequirements.detailDigests(keeperValues.preserved))
            for source in plan.trashable {
                let lost = (proof.requirements[source.nodeID]?.mainDetails ?? []).subtracting(carried)
                waived.formUnion(lost.map { RecoveryRequirements.waiver(of: $0, on: source.nodeID) })
            }
        }
        if !waived.isEmpty { proof.waivedDetails = waived }
        return proof
    }

    /// Link IDs differ between copies, so content and details decide the order of their files.
    private static func ordered(
        _ files: [UploadRemoteCompound.File], by details: [String: RelatedDetails]
    ) -> [UploadRemoteCompound.File] {
        func key(_ file: UploadRemoteCompound.File) -> (String, String, String) {
            (file.contentHash, details[file.linkID]?.order ?? "", file.linkID)
        }
        return files.sorted { key($0) < key($1) }
    }

    /// Gives each attached file its own twin with the same bytes under the kept photo. As many files as possible get one
    /// that carries every detail, preferably one with the same details; the others get any twin that is left.
    private static func twins(
        of source: UploadRemoteCompound, under kept: UploadRemoteCompound, details: [String: RelatedDetails]
    ) throws -> (moves: [UploadRemoteLinkMove], loss: ExactDuplicateFileLoss, givenUp: Set<Data>) {
        let available = Dictionary(grouping: Self.ordered(kept.related, by: details), by: \.contentHash)
        var fileOfTwin: [String: UploadRemoteCompound.File] = [:]
        /// Takes a twin that carries `file`, and moves the file that has it to another one when that frees it.
        func place(_ file: UploadRemoteCompound.File, _ tried: inout Set<String>) -> Bool {
            guard let own = details[file.linkID] else { return false }
            let carrying = (available[file.contentHash] ?? []).filter {
                details[$0.linkID].map { own.fields.isSubset(of: $0.fields) } == true
            }
            let same = { (twin: UploadRemoteCompound.File) in details[twin.linkID]?.signature == own.signature }
            for twin in carrying.filter(same) + carrying.filter({ !same($0) })
            where tried.insert(twin.linkID).inserted {
                if let other = fileOfTwin[twin.linkID], !place(other, &tried) { continue }
                fileOfTwin[twin.linkID] = file
                return true
            }
            return false
        }
        let rest = Self.ordered(source.related, by: details).filter { file in
            var tried: Set<String> = []
            return !place(file, &tried)
        }
        var lesser = 0
        var losesOrientation = false
        var givenUp: Set<Data> = []
        for file in rest {
            guard let twin = available[file.contentHash]?.first(where: { fileOfTwin[$0.linkID] == nil }) else {
                continue
            }
            fileOfTwin[twin.linkID] = file
            lesser += 1
            if let own = details[file.linkID], let left = details[twin.linkID] {
                for case .stored(let field) in own.fields.subtracting(left.fields)
                where field.names("Camera", "Orientation") { losesOrientation = true }
                givenUp.formUnion(try Self.givenUp(own.fields, of: file.linkID, keeping: left.fields))
            }
        }
        let twinOfFile = Dictionary(uniqueKeysWithValues: fileOfTwin.map { ($1.linkID, $0) })
        let moves = source.related.compactMap { file in
            twinOfFile[file.linkID].map {
                UploadRemoteLinkMove(from: file.linkID, to: $0, contentHash: file.contentHash)
            }
        }
        let loss = ExactDuplicateFileLoss(
            missing: source.related.count - moves.count, lesser: lesser, losesOrientation: losesOrientation)
        return (moves, loss, givenUp)
    }

    /// The details of the photo or file `link` that `kept` does not carry. Each one is bound to its link.
    fileprivate static func givenUp<Detail: Hashable & Encodable>(
        _ details: Set<Detail>, of link: String, keeping kept: Set<Detail>
    ) throws -> Set<Data> {
        Set(
            try RecoveryRequirements.detailDigests(details.subtracting(kept))
                .map { RecoveryRequirements.waiver(of: $0, on: link) })
    }

    /// The moves of a photo and its attached files. Nil when a file has no twin, or when its twin lacks a detail that the
    /// person did not give up.
    private static func dispatchMoves(
        from source: UploadRemoteCompound, to kept: UploadRemoteCompound, childDetails: [String: RelatedDetails],
        rule: ExactDuplicateDetailRule
    ) throws -> [UploadRemoteLinkMove]? {
        let twins = try twins(of: source, under: kept, details: childDetails)
        guard twins.loss.missing == 0,
            twins.loss.lesser == 0
                || (!twins.givenUp.isEmpty && twins.givenUp.isSubset(of: rule.givenUp))
        else { return nil }
        let main = UploadRemoteLinkMove(
            from: source.main.linkID, to: kept.main.linkID, contentHash: source.main.contentHash)
        return [main] + twins.moves
    }

    private static func confirmsDispatchBindings(
        _ moves: [UploadRemoteLinkMove], from source: UploadRemoteCompound, to kept: UploadRemoteCompound
    ) -> Bool {
        let files = [source.main] + source.related
        guard files.count == moves.count, Set(moves.map(\.to)).count == moves.count,
            Set(moves.map(\.from)).count == moves.count,
            moves.contains(.init(from: source.main.linkID, to: kept.main.linkID, contentHash: source.main.contentHash))
        else { return false }
        let bindings = Dictionary(uniqueKeysWithValues: moves.map { ($0.from, $0) })
        let target = Dictionary(
            kept.related.map { ($0.linkID, $0.contentHash) }, uniquingKeysWith: { first, _ in first })
        return source.main.contentHash == kept.main.contentHash
            && source.related.allSatisfy { file in
                guard let move = bindings[file.linkID] else { return false }
                return move.contentHash == file.contentHash && target[move.to] == move.contentHash
            }
    }

    private enum WriteResult {
        case finished, held, isolate
        case sharedReadFailed(any Error)
    }

    /// Carries the favorite tag, the own albums, and the album covers over before any trash. Each group proves its
    /// own sources immediately before its trash. The post-trash visibility reads and recovery can share a batch.
    private func write(
        _ writes: [(index: Int, plan: PlannedMerge)], shared: Bool, favorites: Set<PhotoUID>, covers: [String: String],
        owners: [String: [UploadSourceIdentity]]?, run: ExactDuplicateMergeRun,
        into results: inout [MergeSlot]
    ) async -> WriteResult {
        var trashing: [(index: Int, plan: PlannedMerge, marksFavorite: Bool)] = []
        for (index, original) in writes where !Task.isCancelled {
            var plan = original.excludingStoppedCopies(in: run)
            guard !plan.trashable.isEmpty else {
                results[index].result = .success(
                    .merged(kept: plan.kept, trashed: [], keptDuplicates: plan.keptDuplicates))
                continue
            }
            // The carry-over tags the kept photo as favorite when a trashed duplicate is one.
            if shared {
                trashing.append((index, plan, false))
                continue
            }
            let marksFavorite = !favorites.contains(plan.kept) && plan.trashable.contains(where: favorites.contains)
            do {
                // The albums of the duplicates are read fresh: a cached read can predate an album added since.
                try await remote.carryOver(
                    from: plan.trashable, to: plan.kept, ownVolumeID: plan.volumeID,
                    albums: CurrentAlbumCarryOver(base: albums), favorites: favorites)
                plan = plan.excludingStoppedCopies(in: run)
                // The kept photo gets the category tags of the copies that leave, such as Screenshots or Portraits, so
                // no collection loses the photo. A retry reads the tags again and finds them written.
                if !plan.missingTags.isEmpty { try await remote.addTags(plan.missingTags, to: plan.kept) }
                if marksFavorite {
                    run.noteFavorites([plan.kept])
                    rankingContext.noteFavorites([plan.kept])
                }
                // The carry-over added the kept photo to these albums. A retry finds the kept photo as their cover.
                let trashedLinks = Set(plan.trashable.map(\.nodeID))
                let affected = covers.filter { trashedLinks.contains($0.value) }
                let current = affected.isEmpty ? [:] : try await albums.ownAlbumCovers()
                for (albumID, cover) in affected.sorted(by: { $0.key < $1.key }) where current[albumID] == cover {
                    try Task.checkCancellation()
                    try await albums.setCover(plan.kept, ofOwnAlbum: albumID)
                    run.noteCover(plan.kept.nodeID, ofOwnAlbum: albumID)
                }
                plan = plan.excludingStoppedCopies(in: run)
                guard !plan.trashable.isEmpty else {
                    results[index].result = .success(
                        .merged(kept: plan.kept, trashed: [], keptDuplicates: plan.keptDuplicates))
                    continue
                }
                trashing.append((index, plan, marksFavorite))
            } catch {
                // A failed carry-over can have tagged the kept photo, so the next read of the favorites tells.
                if marksFavorite {
                    run.forgetFavorites()
                    rankingContext.invalidate()
                }
                results[index].result = .failure(error)
            }
        }
        guard !trashing.isEmpty, !Task.isCancelled else { return .finished }
        guard let (index, whole, marksFavorite) = trashing.first,
            whole.trashable.count > Self.maximumTrashRequestSize
        else {
            return await dispatch(trashing, shared: shared, owners: owners, run: run, into: &results)
        }

        // Large groups occupy a window alone. Carry over once, then prove, journal and settle one
        // request at a time. A stopped or changed batch never authorizes the following batch.
        var remaining = whole.trashable[...]
        var moved: [PhotoUID] = []
        var reasons: [PhotoUID: ExactDuplicateKeepReason] = [:]
        let copied = Dictionary(uniqueKeysWithValues: whole.relatedCopies.map { ($0.member, $0) })
        let albums = whole.expectedAlbums
        let tags = whole.keptTags.union(whole.missingTags)
        while !remaining.isEmpty {
            await waitForDevice(in: run)
            guard admits(run) else { break }
            let batch = Array(remaining.prefix(Self.maximumTrashRequestSize))
            var part = whole
            part.submitted = [whole.kept] + batch
            part.trashable = batch
            part.members = Array(whole.members[moved.count..<(moved.count + batch.count)])
            part.moves = part.members.flatMap(\.moves)
            part.relatedCopies = batch.compactMap { copied[$0] }
            part.carriedAlbums = albums
            part.keptTags = tags
            results[index].result = nil
            let batchOwners = part.moves.reduce(into: [String: [UploadSourceIdentity]]()) {
                $0[$1.from] = owners?[$1.from]
            }
            let status = await dispatch(
                [(index, part, marksFavorite)], shared: false, owners: batchOwners, run: run, into: &results)
            guard case .success(.merged(let keeper, let sent, let kept)) = results[index].result,
                keeper == whole.kept
            else {
                if moved.isEmpty { return status }
                // A hot device can hold a request after its journal entry.
                guard case .held = status else { break }
                await resolvePendingMerges()
                guard confirmsNoPendingMerges(overlapping: [whole.kept]) else { break }
                continue
            }
            moved += sent
            reasons = kept
            // The server may accept only part of a request, so retain every individual answer.
            remaining = remaining.dropFirst(batch.count)
            guard sent.count == batch.count else { break }
        }
        if moved.isEmpty && reasons.isEmpty { return .held }
        var keeper = whole.kept
        do {
            // Another device can restore a copy or remove the kept photo in the meantime. The moved copies are
            // reported either way, with a copy that is still in the library as the kept photo.
            let members = [whole.kept] + whole.trashable
            let visible = try await readAfterTrash(members.map(\.nodeID), validatingRoles: false)
            guard [.activeMain, .trashed].contains(visible[whole.kept.nodeID]?.rootCopyAnswer) else {
                throw UploadError.internalFailure(.linkVisibilityIncomplete)
            }
            keeper = members.first { visible[$0.nodeID]?.rootCopyAnswer == .activeMain } ?? keeper
            moved.removeAll { visible[$0.nodeID]?.rootCopyAnswer != .trashed }
        } catch let error where remaining.isEmpty {
            results[index].result = .failure(error)
            return .finished
        } catch {
            // The check of each request confirmed these copies before a later request failed.
        }
        let left = Set(moved)
        for member in whole.trashable where !left.contains(member) && reasons[member] == nil {
            reasons[member] = .keptWithItsGroup
        }
        reasons[keeper] = nil
        results[index].result = .success(.merged(kept: keeper, trashed: moved, keptDuplicates: reasons))
        return .finished
    }

    private func dispatch(
        _ trashing: [(index: Int, plan: PlannedMerge, marksFavorite: Bool)], shared: Bool,
        owners: [String: [UploadSourceIdentity]]?, run: ExactDuplicateMergeRun, into results: inout [MergeSlot]
    ) async -> WriteResult {
        var known: [String: [String]] = [:]
        for (_, plan, _) in trashing { known[plan.kept.nodeID] = await successors(of: plan.kept.nodeID) }
        let read: MergeRead
        let epoch: String
        do {
            let members = trashing.flatMap(\.plan.submitted)
            read = try await readMembers(members, strict: true)
            epoch = try await checker.hashKeyEpoch()
            if shared,
                members.contains(where: {
                    read.compounds[$0.nodeID]?.compound == nil || read.facts[$0] == nil
                })
            {
                return .isolate
            }
        } catch {
            if shared { return .sharedReadFailed(error) }
            for (index, plan, _) in trashing {
                if ConnectionLossWait.isConnectionFailure(error) {
                    results[index].result = .failure(error)
                } else {
                    var kept = plan.keptDuplicates
                    for member in plan.trashable { kept[member] = .unreadable }
                    results[index].result = .success(.merged(kept: plan.kept, trashed: [], keptDuplicates: kept))
                }
            }
            return .finished
        }
        // Take one owner snapshot for the batch. The rebind transaction checks it against the current rows.
        let links = Set(trashing.flatMap { $0.plan.moves.map(\.from) })
        let currentOwners = identities.sources(withRemoteLinkIDs: links)?.merging(owners ?? [:]) { current, previous in
            Array(Set(current).union(previous))
        }
        var ready: [(index: Int, plan: PlannedMerge, intent: ExactDuplicateMergeIntent)] = []
        for (index, original, marksFavorite) in trashing where !Task.isCancelled {
            var plan = original.excludingStoppedCopies(in: run)
            do {
                let proof = try dispatchProof(for: plan, marksFavorite: marksFavorite, read: read, epoch: epoch)
                plan.keepMembers(proof.refused)
                plan.dispatchRequirements = proof.requirements
                plan.waivedDetails = proof.waivedDetails
                if proof.refused.isEmpty {
                    plan.members = proof.members
                    plan.moves = proof.members.flatMap(\.moves)
                }
            } catch RankingChange.changed {
                rankingContext.invalidate()
                results[index].result = .success(.skipped(.preselectionChanged))
                continue
            } catch {
                plan.keepMembers(Dictionary(uniqueKeysWithValues: plan.trashable.map { ($0, .unreadable) }))
            }
            guard !Task.isCancelled else { break }
            plan = plan.excludingStoppedCopies(in: run)
            plan.keepMembers(localDispatchRefusals(for: plan, owners: currentOwners))
            guard !plan.trashable.isEmpty else {
                results[index].result = .success(
                    .merged(kept: plan.kept, trashed: [], keptDuplicates: plan.keptDuplicates))
                continue
            }
            let intent = plan.intent(
                trashedAt: Int64(Date().timeIntervalSince1970), successors: known[plan.kept.nodeID])
            ready.append((index, plan, intent))
        }
        guard !ready.isEmpty, !Task.isCancelled else { return .finished }
        guard admits(run) else { return .held }
        let protected = ready.map(\.intent)
        mergesInFlight.insert(protected)
        defer { mergesInFlight.remove(protected) }
        guard mergeJournal.record(protected) else {
            for group in ready {
                results[group.index].result = .failure(UploadError.internalFailure(.duplicateMergeJournalNotUpdated))
            }
            return .finished
        }
        // A pending edit may have appeared during the journal write. One transaction proves owners and
        // moves only whole groups. A storage error rolls back every move.
        let eligible = ready.filter { !journal.namesAnyLink($0.intent.links) }
        let bound = currentOwners.flatMap {
            identities.rebindVerifiedRemoteLinks(eligible.map(\.plan.moves), hashKeyEpoch: epoch, expectedOwners: $0)
        }
        let rebound = eligible.indices.filter { bound?.contains($0) == true }.map { eligible[$0] }
        let accepted = Set(rebound.map(\.index))
        for group in ready where !accepted.contains(group.index) {
            results[group.index].result = .failure(UploadError.internalFailure(.identityManifestNotUpdated))
            _ = mergeJournal.clear([group.intent])
        }
        // An edit that appeared during rebinding leaves its intent for reconciliation.
        let dispatched = rebound.filter { group in
            guard journal.namesAnyLink(group.intent.links) else { return true }
            results[group.index].result = .failure(UploadError.internalFailure(.identityManifestNotUpdated))
            return false
        }
        guard !dispatched.isEmpty, !Task.isCancelled else { return .finished }
        let targets = dispatched.flatMap(\.plan.trashable)
        // From here on a missing reply cannot distinguish a committed request from an unsent one.
        guard targets.count <= Self.maximumTrashRequestSize, admits(run) else {
            for (index, original, _) in dispatched {
                let plan = original.excludingStoppedCopies(in: run)
                if plan.trashable.isEmpty {
                    results[index].result = .success(
                        .merged(kept: plan.kept, trashed: [], keptDuplicates: plan.keptDuplicates))
                }
            }
            return Task.isCancelled ? .finished : .held
        }
        var requestError: (any Error)?
        do {
            try await remote.trashDuplicates(targets)
        } catch {
            requestError = error
        }
        await resolver.remoteMainsChangedHere()
        guard !Task.isCancelled else { return .finished }
        var restored = false
        let checks = await resolve(dispatched.map(\.intent), restored: &restored)
        for (index, plan, intent) in dispatched {
            let trashError: (any Error)?
            if let partial = requestError as? any DuplicateTrashFailure {
                trashError = partial.failure(for: Set(plan.trashable.map(\.nodeID)))
            } else {
                trashError = requestError
            }
            switch checks[intent.key] ?? .failure(CancellationError()) {
            case .success(.restored):
                results[index].result = .success(.skipped(.keptLeftLibraryDuringMerge))
            case .success(.kept(let keeper, let activeDuplicates, let movedDuplicates, let missingDuplicates)):
                if !missingDuplicates.isEmpty {
                    results[index].result = .failure(
                        trashError ?? UploadError.internalFailure(.mergedDuplicateServerCopyMissing))
                    continue
                }
                // A failed request can still leave every source in the trash when another device moved them first.
                if let trashError, keeper == nil, !activeDuplicates.isEmpty {
                    results[index].result = .failure(trashError)
                    continue
                }
                let kept = keeper.map { PhotoUID(volumeID: plan.volumeID, nodeID: $0) } ?? plan.kept
                let moved = plan.trashable.filter { movedDuplicates.contains($0.nodeID) }
                var reasons = plan.keptDuplicates
                for member in plan.trashable where member != kept && activeDuplicates.contains(member.nodeID) {
                    reasons[member] = reasons[member] ?? .unreadable
                }
                results[index].result = .success(.merged(kept: kept, trashed: moved, keptDuplicates: reasons))
            case .success(.laterDeletion):
                results[index].result = .success(.skipped(.keptLeftLibraryDuringMerge))
            case .failure(let error):
                results[index].result = .failure(trashError ?? error)
            }
        }
        if restored { await resolver.remoteMainsChangedHere() }
        return .finished
    }

    /// After recovery, only a readable journal with no merge in this volume permits emptying.
    public func confirmNoPendingMerges() async -> Bool {
        await resolvePendingMerges()
        return await pendingMergeCount() == 0
    }

    /// Checks the merges that a failed trash, a failed read, or the end of the process left in `mergeJournal`.
    /// A connection failure ends the check, so an offline scan waits for one
    /// read and its retries; the merges then stay for the next scan or merge. Any other failure of one merge leaves the
    /// checks of the next merges running. Without a pending merge, nothing is read from the server, so the apps call it
    /// at launch: a group whose copies both left the library comes back before the person opens Duplicates. A check
    /// that starts while another one runs waits for it and then reads the journal again.
    public func resolvePendingMerges() async {
        await pendingChecks.run { await resolvePendingMergesInTurn() }
    }

    private func resolvePendingMergesInTurn() async {
        guard let pending = mergeJournal.pendingMerges() else {
            log("[Duplicates] the merge journal cannot be read")
            return
        }
        let waiting = pending.filter { !mergesInFlight.contains($0) }
        guard !waiting.isEmpty else { return }
        var restored = false
        let checks = await resolve(waiting, restored: &restored, stopWhenOffline: true)
        if checks.values.contains(where: { (try? $0.get()) == nil }) {
            log("[Duplicates] a merge waits for the check of its kept photo")
        }
        if restored { await resolver.remoteMainsChangedHere() }
    }

    /// What the check of the kept photo after the trash found.
    private enum MergeResolution {
        /// A verified main holds the moved sources. `activeDuplicates` names sources still in the library.
        case kept(
            keeper: String?, activeDuplicates: Set<String>, movedDuplicates: Set<String>, missingDuplicates: Set<String>
        )
        /// The kept photo left the library during the merge. The duplicates are back, and their rows moved back.
        case restored
        /// The keeper's later deletion stands. A source returns only when the keeper cannot prove its contents.
        case laterDeletion
    }

    /// A trash of the kept photo this many server seconds after the trash of the merge is a later deletion, for
    /// example by the person, and no part of a merge on another device. The merge leaves it in the trash.
    static let concurrentTrashWindow: Int64 = 3600
    /// The same window when only the device clock dates the trash of the merge, because the server no longer knows
    /// the trashed duplicates. A device clock can be off by hours, and a too-short window would leave the last copy in
    /// the trash. The cost: when the person deletes the kept photo on purpose within this window after the merge, and
    /// the duplicates left the trash already, the kept photo comes back.
    static let deviceClockTrashWindow: Int64 = 24 * 3600

    private struct RecoveryRead {
        let visibility: [String: RemoteLinkVisibility]
        let copies: [String: RecoveryCopy]
        let named: [String: Set<String>]
        let roles: [String: RemoteLinkVisibility]
        let epoch: String?
    }

    /// Checkpoint every participant before the first read. Keep new evidence even for a group that
    /// leaves the shared window and needs its own restore, successor lookup or later-deletion check.
    private func readRecovery(
        _ pending: inout [String: ExactDuplicateMergeIntent], keepersOnly: Bool,
        checks: inout [String: Result<MergeResolution, any Error>]
    ) async throws -> RecoveryRead {
        guard let first = pending.values.first else { throw CancellationError() }
        let links = pending.values.flatMap { [$0.kept] + $0.members.map(\.link) }
        let visibility = try await readAfterTrash(links, validatingRoles: false)
        func save(_ copies: [String: RecoveryCopy], _ named: [String: Set<String>]) {
            for (key, var intent) in pending {
                do {
                    try recordRecoveryRequirements(&intent, copies: copies, named: named)
                    pending[key] = intent
                } catch {
                    pending[key] = nil
                    checks[key] = .failure(UploadError.internalFailure(.duplicateMergeJournalNotUpdated))
                }
            }
        }
        save([:], Self.relatedNames(in: visibility))
        let epoch = try? await checker.hashKeyEpoch()
        let photos = pending.values.flatMap { intent in
            [intent.kept] + (keepersOnly ? [] : intent.members.map(\.link))
        }
        let (copies, named) = try await recoveryCopies(
            of: photos, visibility: visibility.filter { Self.isExplicitMain($0.value) }, volumeID: first.volumeID)
        let current = try? await checker.hashKeyEpoch()
        let stable = epoch == first.hashKeyEpoch && current == epoch
        save(stable ? copies : [:], named)
        var roles: [String: RemoteLinkVisibility] = [:]
        if keepersOnly && !pending.isEmpty {
            // Include the recorded children even if the latest file read missed one.
            var files = Set(photos)
            for intent in pending.values {
                files.formUnion(intent.recoveryRequirements?[intent.kept]?.namedRelatedLinks ?? [])
            }
            // Growth since the first read sends these groups to individual recovery.
            if files.count <= UploadDedupePipeline.protonDuplicateBatchSize {
                roles = try await readAfterTrash(Array(files), validatingRoles: false)
                save([:], Self.relatedNames(in: roles))
            }
        }
        return RecoveryRead(
            visibility: visibility, copies: copies, named: named, roles: roles, epoch: stable ? epoch : nil)
    }

    private func checkpoint(_ intent: ExactDuplicateMergeIntent) throws -> ExactDuplicateMergeIntent {
        if intent.recoveryReadPending == true { return intent }
        var current = intent
        current.recoveryRequirements = intent.recoveryRequirements ?? [:]
        current.recoveryReadPending = true
        guard mergeJournal.recordIncompleteRecovery(from: intent, to: current) else {
            throw UploadError.internalFailure(.duplicateMergeJournalNotUpdated)
        }
        return current
    }

    /// One final request per window. Larger compounds use individual recovery with the main on every page.
    private static func proofWindows(
        _ intents: Dictionary<String, ExactDuplicateMergeIntent>.Values
    ) -> [[String: ExactDuplicateMergeIntent]] {
        let limit = UploadDedupePipeline.protonDuplicateBatchSize
        var windows: [[String: ExactDuplicateMergeIntent]] = []
        var remaining = 0
        for intent in intents {
            let count = 1 + (intent.recoveryRequirements?[intent.kept]?.namedRelatedLinks.count ?? 0)
            guard count <= limit else { continue }
            if count > remaining {
                windows.append([:])
                remaining = limit
            }
            windows[windows.count - 1][intent.key] = intent
            remaining -= count
        }
        return windows
    }

    /// Only fresh intents from the same request can share reads. Restarts and unusual states are
    /// checked individually. The same holder proof and binding check decide every completion.
    private func resolve(
        _ intents: [ExactDuplicateMergeIntent], restored: inout Bool, stopWhenOffline: Bool = false
    ) async -> [String: Result<MergeResolution, any Error>] {
        var checks: [String: Result<MergeResolution, any Error>] = [:]
        let shared = !stopWhenOffline && intents.count > 1
        var pending: [String: ExactDuplicateMergeIntent] = [:]
        // A handled read failure is not a process interruption. Keep all evidence, and never
        // clear a checkpoint inherited from an earlier process or left by an unsafe evidence write.
        func fail(_ intent: ExactDuplicateMergeIntent, current: ExactDuplicateMergeIntent?, error: any Error) {
            if let current, intent.recoveryReadPending != true {
                var finished = current
                finished.recoveryReadPending = nil
                if intent.recoveryRequirements == nil, finished.recoveryRequirements?.isEmpty == true {
                    finished.recoveryRequirements = nil
                }
                guard mergeJournal.recordIncompleteRecovery(from: current, to: finished) else {
                    checks[intent.key] = .failure(UploadError.internalFailure(.duplicateMergeJournalNotUpdated))
                    return
                }
            }
            checks[intent.key] = .failure(error)
        }
        if shared {
            do {
                let volume = try await remote.ownPhotosVolumeID()
                for intent in intents {
                    guard intent.volumeID == volume else {
                        throw UploadError.internalFailure(.mergedDuplicateLibraryCopyMissing)
                    }
                    do { pending[intent.key] = try checkpoint(intent) } catch { checks[intent.key] = .failure(error) }
                }
                let first = try await readRecovery(&pending, keepersOnly: false, checks: &checks)
                let ordinary = pending.filter { _, intent in
                    first.epoch == intent.hashKeyEpoch && first.visibility[intent.kept]?.isActiveMain == true
                        && first.copies[intent.kept]?.hasCompleteDetails == true
                        && intent.members.allSatisfy {
                            first.visibility[$0.link]?.isActive == false
                                && first.copies[$0.link]?.hasCompleteDetails == true
                        }
                }
                for var ordinary in Self.proofWindows(ordinary.values) {
                    defer { pending.merge(ordinary) { _, latest in latest } }
                    let last = try await readRecovery(&ordinary, keepersOnly: true, checks: &checks)
                    for (key, var intent) in ordinary where !Task.isCancelled {
                        let links = Set([intent.kept] + intent.members.map(\.link))
                        let mains = first.visibility.filter { links.contains($0.key) }
                        guard last.epoch == intent.hashKeyEpoch,
                            last.visibility.filter({ links.contains($0.key) }) == mains,
                            let result = try await verifiedRecovery(
                                &intent, mains: mains, copies: first.copies.filter { links.contains($0.key) },
                                readEpoch: first.epoch, allowsHolder: intent.recoveryRequiresOriginals != true,
                                protectKeeper: false, final: last)
                        else { continue }
                        checks[key] =
                            mergeJournal.clear([intent])
                            ? .success(result) : .failure(UploadError.internalFailure(.duplicateMergeJournalNotUpdated))
                    }
                }
                try Task.checkCancellation()
            } catch {
                if ConnectionLossWait.isConnectionFailure(error) || UploadError.isCancellation(error) {
                    for intent in intents where checks[intent.key] == nil {
                        fail(intent, current: pending[intent.key], error: error)
                    }
                    return checks
                }
            }
        }
        for intent in intents where checks[intent.key] == nil {
            var current: ExactDuplicateMergeIntent
            do {
                try Task.checkCancellation()
                guard try await remote.ownPhotosVolumeID() == intent.volumeID else {
                    throw UploadError.internalFailure(.mergedDuplicateLibraryCopyMissing)
                }
                current = try pending[intent.key] ?? checkpoint(intent)
            } catch {
                fail(intent, current: pending[intent.key], error: error)
                if stopWhenOffline, ConnectionLossWait.isConnectionFailure(error) { break }
                continue
            }
            let interruptedRead = intent.recoveryReadPending == true
            do {
                let visibility = try await readAfterTrash(
                    [intent.kept] + intent.members.map(\.link), validatingRoles: false)
                let resolution = try await resolve(
                    &current, visibility: visibility, interruptedRead: interruptedRead, restored: &restored)
                if mergeJournal.clear([current]) {
                    checks[intent.key] = .success(resolution)
                } else {
                    checks[intent.key] = .failure(UploadError.internalFailure(.duplicateMergeJournalNotUpdated))
                }
            } catch RecoveryEvidenceFailure.unsafeToRestore {
                // No evidence write succeeded. A later response cannot prove what this read found.
                checks[intent.key] = .failure(UploadError.internalFailure(.duplicateMergeJournalNotUpdated))
            } catch {
                fail(intent, current: current, error: error)
                if stopWhenOffline, ConnectionLossWait.isConnectionFailure(error) { break }
            }
        }
        return checks
    }

    private typealias RecoveryRequirements = ExactDuplicateMergeIntent.RecoveryRequirements

    private struct SingleValues: Encodable, Hashable {
        let date: Date?
        let orientations: [Data]
        let favorite: Bool?

        /// The values that this copy preserves: its own, and those of a copy without an orientation or a favorite.
        var preserved: Set<Self> {
            let favorites = favorite == true ? [favorite, false] : [favorite]
            return Set(
                favorites.flatMap { favorite in
                    [orientations, []].map { Self(date: date, orientations: $0, favorite: favorite) }
                })
        }
    }

    private static func singleValues(
        for compound: UploadRemoteCompound?, facts: ExactDuplicateNodeFacts
    ) -> SingleValues? {
        guard !facts.hasUnreadableDetails, !facts.fingerprint.matchesOnlyItsNode else { return nil }
        if let compound, !Self.agreesWithNodeTags(compound.tags, facts: facts) { return nil }
        let tag = compound?.isFavorite
        if let favorite = facts.isFavorite, let tag, favorite != tag { return nil }
        if let date = facts.fingerprint.captureTime, let named = compound?.captureDate, date != named { return nil }
        let orientations = facts.orientations
        guard orientations.count <= 1 else { return nil }
        return SingleValues(
            date: facts.fingerprint.captureTime ?? compound?.captureDate,
            orientations: orientations.map(\.value), favorite: facts.isFavorite ?? tag)
    }

    private static func agreesWithNodeTags(_ rawTags: Set<Int>, facts: ExactDuplicateNodeFacts) -> Bool {
        guard let nodeTags = facts.categoryTags else { return true }
        // The SDK exposes only categories that its enum represents. Keep other values from the raw response.
        return nodeTags == rawTags.filter { PhotoTag(rawValue: $0) != nil }
    }

    private enum RelatedDetail: Encodable, Hashable {
        case category(Int)
        case values(SingleValues)
        case stored(StoredDetail)
        case visible(CopyDetail)
        case album(SeriesAlbumReference)
    }

    /// Everything that an attached file carries besides its bytes.
    private struct RelatedDetails {
        let fields: Set<RelatedDetail>
        let signature: Set<Data>
        let order: String

        init(fields: Set<RelatedDetail>, signature: Set<Data>) {
            self.fields = fields
            self.signature = signature
            order = signature.map { $0.base64EncodedString() }.sorted().joined(separator: ",")
        }
    }

    private static func relatedDetails(
        for files: [UploadRemoteCompound.File], facts: [PhotoUID: ExactDuplicateNodeFacts], volumeID: String
    ) throws -> [String: RelatedDetails] {
        var details: [String: RelatedDetails] = [:]
        for file in files {
            let link = file.linkID
            guard let node = facts[PhotoUID(volumeID: volumeID, nodeID: link)], let tags = file.tags,
                Self.agreesWithNodeTags(tags, facts: node),
                let values = singleValues(for: nil, facts: node), values.favorite != nil,
                file.captureDate.map({ $0 == values.date }) ?? true
            else { continue }
            var fields = Set(tags.map(RelatedDetail.category))
            let copied = node.storedDetails.filter {
                !SeriesMemberSource.leavesBehind(String(decoding: $0.section, as: UTF8.self))
            }
            fields.formUnion(copied.map(RelatedDetail.stored))
            fields.formUnion(node.fingerprint.copyDetails.map(RelatedDetail.visible))
            fields.formUnion(node.albums.map(RelatedDetail.album))
            // Hash the sorted field digests as one value. A later change must not let two files pool fields.
            let digests = try RecoveryRequirements.detailDigests(fields.union([.values(values)]))
                .sorted { $0.lexicographicallyPrecedes($1) }
            details[link] = RelatedDetails(
                fields: fields, signature: try RecoveryRequirements.detailDigests([digests]))
        }
        return details
    }

    private struct RecoveryCopy {
        let compound: UploadRemoteCompound
        let requirements: RecoveryRequirements
        let coveredSingleValues: Set<Data>
        let fileCountMatches: Bool
        let hasCompleteDetails: Bool

        func carries(_ required: RecoveryRequirements, from source: String, keeperGone: Bool = false) -> Bool {
            guard hasCompleteDetails, required.namedRelatedLinks.isSubset(of: Set(required.files.map(\.link))),
                required.files.allSatisfy({
                    keeperGone || $0.link == source || required.relatedDetails[$0.link]?.isEmpty == false
                })
            else { return false }
            let files = requirements.files
            // A related file cannot use the holder's main as its twin. An edit successor may keep the
            // original main as a related file, so account for all occurrences when the main hash differs.
            let main = RecoveryRequirements.File(link: source, hash: compound.main.contentHash)
            let sameMain = required.files.contains(main)
            let available = files.filter { !sameMain || $0.link != compound.main.linkID }
            let needed = required.files.filter { !sameMain || $0 != main }
            let availableByHash = Dictionary(grouping: available, by: \.hash)
            let preservesFiles = Dictionary(grouping: needed, by: \.hash).allSatisfy { hash, requiredFiles in
                let candidates = availableByHash[hash] ?? []
                guard candidates.count >= requiredFiles.count else { return false }
                let details = requiredFiles.compactMap { required.relatedDetails[$0.link] }
                let counts = candidates.reduce(into: [Set<Data>: Int]()) { counts, file in
                    if let signature = requirements.relatedDetails[file.link] { counts[signature, default: 0] += 1 }
                }
                return Dictionary(grouping: details, by: { $0 }).allSatisfy {
                    $0.value.count <= counts[$0.key, default: 0]
                }
            }
            return preservesFiles && required.tags.isSubset(of: requirements.tags)
                && required.albums.isSubset(of: requirements.albums)
                && required.storedDetails.isSubset(of: requirements.storedDetails)
                && required.visibleDetails.isSubset(of: requirements.visibleDetails)
                && required.singleValues.isSubset(of: coveredSingleValues)
                && !required.isShared
        }

        func provesOriginal(_ required: RecoveryRequirements, sameEpoch: Bool) -> Bool {
            let links = Set(requirements.files.map(\.link))
            guard fileCountMatches, required.namedRelatedLinks.isSubset(of: links) else { return false }
            if sameEpoch { return required.files.isSubset(of: requirements.files) }
            return required.files.allSatisfy { links.contains($0.link) }
        }
    }

    /// One proof decides if an intent can clear. Recovery writes on doubt and leaves the next check to prove the result.
    private func resolve(
        _ intent: inout ExactDuplicateMergeIntent, visibility: [String: RemoteLinkVisibility], interruptedRead: Bool,
        restored: inout Bool
    ) async throws -> MergeResolution {
        let sources = intent.members.map(\.link)
        let links = [intent.kept] + sources
        var alternatives = Set<String>()
        let mains: [String: RemoteLinkVisibility] = Dictionary(
            uniqueKeysWithValues: links.compactMap { link in
                guard let state = visibility[link], Self.isExplicitMain(state) else { return nil }
                return (link, state)
            })
        do {
            if let result = try await checkRecovery(
                &intent, mains: mains, visibility: visibility, interruptedRead: interruptedRead,
                alternatives: &alternatives)
            {
                return result
            }
        } catch RecoveryEvidenceFailure.unsafeToRestore {
            throw RecoveryEvidenceFailure.unsafeToRestore
        } catch {
            try Task.checkCancellation()
            try await restoreRecoverableFiles(
                &intent, initial: visibility, alternatives: alternatives, restored: &restored)
            throw error
        }
        let deletion = try await restoreRecoverableFiles(
            &intent, initial: visibility, alternatives: alternatives, restored: &restored)
        if mains[intent.kept]?.isActive == false {
            let current = try await readAfterTrash(links)
            if let deletion, current[intent.kept] != deletion {
                throw UploadError.internalFailure(.mergedDuplicateLibraryCopyMissing)
            }
            // A plain keeper returned for its own details needs a fresh pass with both originals present.
            if current[intent.kept]?.isActive == true,
                intent.recoveryRequirements?[intent.kept]?.namedRelatedLinks.isEmpty != false,
                sources.contains(where: { current[$0]?.isActive == true })
            {
                throw UploadError.internalFailure(.mergedDuplicateLibraryCopyMissing)
            }
            if let result = try await checkRecovery(
                &intent, mains: current, visibility: current, interruptedRead: interruptedRead,
                alternatives: &alternatives, restoredAfterDeletion: deletion != nil)
            {
                return result
            }
        }
        throw UploadError.internalFailure(.mergedDuplicateLibraryCopyMissing)
    }

    /// Early journals have no keeper proof. They can abandon a move only on the original main files.
    /// No replacement, waiver, partial read or attachment can stand in for one of them.
    private static func plainOriginals(
        _ intent: ExactDuplicateMergeIntent, copies: [String: RecoveryCopy], named: [String: Set<String>]
    ) -> Bool {
        let sources = Set(intent.members.map(\.link))
        guard !sources.isEmpty, intent.recoveryRequiresOriginals != true, intent.waivedDetails == nil,
            intent.recoveryRequirements?.keys.allSatisfy(sources.contains) == true
        else { return false }
        return intent.members.allSatisfy { member in
            let link = member.link
            guard let copy = copies[link], copy.hasCompleteDetails, named[link]?.isEmpty == true,
                copy.compound.allRelatedLinkIDs.isEmpty, copy.compound.main.contentHash == intent.contentHash,
                let saved = intent.recoveryRequirements?[link], saved.relatedDetails.isEmpty,
                saved.namedRelatedLinks.isEmpty, saved.files == [.init(link: link, hash: intent.contentHash)]
            else { return false }
            return member.moves == [.init(from: link, to: intent.kept, contentHash: intent.contentHash)]
        }
    }

    private func checkRecovery(
        _ intent: inout ExactDuplicateMergeIntent, mains: [String: RemoteLinkVisibility],
        visibility: [String: RemoteLinkVisibility], interruptedRead: Bool, alternatives: inout Set<String>,
        restoredAfterDeletion: Bool = false
    ) async throws -> MergeResolution? {
        let links = [intent.kept] + intent.members.map(\.link)
        try recordRecoveryRequirements(&intent, copies: [:], named: Self.relatedNames(in: visibility))
        let firstEpoch = try? await checker.hashKeyEpoch()
        let (copies, observedNames) = try await recoveryCopies(of: links, visibility: mains, volumeID: intent.volumeID)
        var named = observedNames
        // A listed original can have new attachments even when its file read fails.
        // Only a confirmed absence lets the surviving copy stand in on recorded evidence alone.
        func completeOriginal(_ link: String, in snapshot: ExactDuplicateMergeIntent) -> Bool {
            if visibility[link] != nil { return copies[link]?.hasCompleteDetails == true }
            guard let evidence = snapshot.recoveryRequirements?[link], !evidence.singleValues.isEmpty,
                evidence.files.contains(.init(link: link, hash: snapshot.contentHash))
            else { return false }
            return evidence.namedRelatedLinks.allSatisfy { evidence.relatedDetails[$0]?.isEmpty == false }
        }
        // Version 1.2.3 recorded the keeper's files without its single values.
        let keeper = intent.recoveryRequirements?[intent.kept]
        let legacyKeeperGone =
            visibility[intent.kept] == nil && keeper?.singleValues.isEmpty == true
            && keeper?.files.contains(.init(link: intent.kept, hash: intent.contentHash)) == true
        let unrecordedKeeperGone = visibility[intent.kept] == nil && keeper == nil
        var refreshedCheckpoint = interruptedRead
        if interruptedRead {
            // Corroborate the complete compound. A restored main can omit a child that is still in the trash.
            for link in links {
                guard let copy = copies[link] else {
                    if visibility[link] == nil, intent.recoveryRequiresOriginals != true,
                        firstEpoch == intent.hashKeyEpoch,
                        (link == intent.kept && (legacyKeeperGone || unrecordedKeeperGone))
                            || completeOriginal(link, in: intent)
                    {
                        continue
                    }
                    refreshedCheckpoint = false
                    continue
                }
                var corroborated = visibility[link]?.relatedPhotoLinkIDs
                if corroborated == nil {
                    corroborated = try? await checker.relatedPhotoLinkIDs(ofMainLinkID: link)
                }
                if let corroborated { named[link, default: []].formUnion(corroborated) }
                if corroborated != copy.requirements.namedRelatedLinks { refreshedCheckpoint = false }
            }
        }
        let currentEpoch = try? await checker.hashKeyEpoch()
        let sameEpoch = firstEpoch == intent.hashKeyEpoch && currentEpoch == firstEpoch
        try recordRecoveryRequirements(
            &intent, copies: sameEpoch ? copies : [:], named: named, refreshingCheckpoint: refreshedCheckpoint)
        try Task.checkCancellation()
        guard !interruptedRead || refreshedCheckpoint else { return nil }
        guard visibility[intent.kept] == nil || mains[intent.kept] != nil else { return nil }
        if unrecordedKeeperGone {
            guard sameEpoch, Self.plainOriginals(intent, copies: copies, named: named) else { return nil }
        }
        let sourcesComplete = intent.members.allSatisfy { completeOriginal($0.link, in: intent) }
        // Unreadable details cannot strand a deliberate deletion. Only the original sources can settle it.
        let originalsOnly =
            legacyKeeperGone || unrecordedKeeperGone
            || (restoredAfterDeletion && intent.members.allSatisfy { mains[$0.link]?.isActiveMain == true }
                && copies[intent.kept]?.fileCountMatches == true
                && copies[intent.kept]?.compound.main.contentHash == intent.contentHash)
        let protectKeeper = !originalsOnly && mains[intent.kept]?.isActive != true
        guard !protectKeeper || completeOriginal(intent.kept, in: intent) else { return nil }
        let allowsHolder = !originalsOnly && sameEpoch && sourcesComplete && intent.recoveryRequiresOriginals != true
        if allowsHolder, protectKeeper, let required = intent.recoveryRequirements?[intent.kept] {
            alternatives = Set(
                intent.members.map(\.link).filter { copies[$0]?.carries(required, from: intent.kept) == true })
        }
        return try await verifiedRecovery(
            &intent, mains: mains, copies: copies, readEpoch: currentEpoch == firstEpoch ? firstEpoch : nil,
            allowsHolder: allowsHolder, protectKeeper: protectKeeper)
    }

    private static func isExplicitMain(_ visibility: RemoteLinkVisibility) -> Bool {
        visibility.hasExplicitPhotoState && visibility.mainPhotoLinkID == nil
    }

    private func recoveryCopies(
        of links: [String], visibility: [String: RemoteLinkVisibility], volumeID: String
    ) async throws -> (copies: [String: RecoveryCopy], named: [String: Set<String>]) {
        var compounds: [String: UploadRemoteCompound] = [:]
        var named: [String: Set<String>] = [:]
        let visible = links.filter { visibility[$0] != nil }
        let trashed = Set(visible.filter { visibility[$0]?.isActive == false })
        let snapshots = try? await checker.compounds(of: visible, trashed: trashed, strict: true)
        for link in visible {
            let state = visibility[link]
            let snapshot = snapshots?[link]
            if let compound = snapshot?.compound, compound.main.linkID == link,
                Self.agreesWithRelatedNames(state, compound: compound)
            {
                compounds[link] = compound
            }
            named[link] = snapshot?.named
        }
        let photos = compounds.keys.sorted().map { PhotoUID(volumeID: volumeID, nodeID: $0) }
        let childLinks = Set(compounds.values.flatMap { $0.related.map(\.linkID) })
        let children = childLinks.sorted().map { PhotoUID(volumeID: volumeID, nodeID: $0) }
        let facts = (try? await remote.nodeFacts(of: photos + children)) ?? [:]
        let details = try Self.relatedDetails(
            for: compounds.values.flatMap(\.related), facts: facts, volumeID: volumeID)
        var copies: [String: RecoveryCopy] = [:]
        for photo in photos {
            guard let compound = compounds[photo.nodeID] else { continue }
            let files = [compound.main] + compound.related
            guard Set(files.map(\.linkID)).count == files.count else { continue }
            let node = facts[photo]
            let sharedChild = compound.related.contains { file in
                facts[PhotoUID(volumeID: volumeID, nodeID: file.linkID)]?.isShared == true
            }
            let requirements = try Self.recoveryRequirements(
                for: compound, facts: node, related: details, sharedChild: sharedChild)
            let values = node.flatMap { Self.singleValues(for: compound, facts: $0) }
            // The newer node can already know about a changed attachment, even on a trashed source.
            // Keep the observed evidence, but do not use an incomplete file list as proof.
            let fileCountMatches = node?.relatedFileCount == compound.related.count
            let hasDetails =
                fileCountMatches && values != nil && compound.related.allSatisfy { details[$0.linkID] != nil }
            copies[photo.nodeID] = RecoveryCopy(
                compound: compound, requirements: requirements,
                coveredSingleValues: try RecoveryRequirements.detailDigests(values?.preserved ?? []),
                fileCountMatches: fileCountMatches, hasCompleteDetails: hasDetails)
        }
        return (copies, named)
    }

    private static func recoveryRequirements(
        for compound: UploadRemoteCompound, facts: ExactDuplicateNodeFacts?, related: [String: RelatedDetails],
        sharedChild: Bool
    ) throws -> RecoveryRequirements {
        let files = [compound.main] + compound.related
        var visible = facts?.fingerprint.copyDetails ?? []
        if let date = compound.captureDate { visible.insert(.date(date)) }
        let singles: Set<SingleValues> =
            facts.flatMap { Self.singleValues(for: compound, facts: $0) }.map { [$0] } ?? []
        return RecoveryRequirements(
            files: Set(files.map { .init(link: $0.linkID, hash: $0.contentHash) }),
            namedRelatedLinks: Set(compound.related.map(\.linkID)),
            singleValues: try RecoveryRequirements.detailDigests(singles),
            relatedDetails: Dictionary(
                uniqueKeysWithValues: compound.related.compactMap { file in
                    related[file.linkID].map { (file.linkID, $0.signature) }
                }), tags: compound.tags,
            albums: Set(facts?.albums ?? []),
            storedDetails: try RecoveryRequirements.detailDigests(facts?.storedDetails ?? []),
            visibleDetails: try RecoveryRequirements.detailDigests(visible),
            isShared: facts?.isShared == true || sharedChild)
    }

    private enum RecoveryEvidenceFailure: Error {
        case unsafeToRestore
    }

    private static func relatedNames(in visibility: [String: RemoteLinkVisibility]) -> [String: Set<String>] {
        visibility.compactMapValues(\.relatedPhotoLinkIDs)
    }

    private func recordRecoveryRequirements(
        _ intent: inout ExactDuplicateMergeIntent, copies: [String: RecoveryCopy], named: [String: Set<String>] = [:],
        refreshingCheckpoint: Bool = false
    ) throws {
        var current = intent
        var requirements = current.recoveryRequirements ?? [:]
        let links = [current.kept] + current.members.map(\.link)
        for link in links {
            if let copy = copies[link] { requirements[link, default: .init()].include(copy.requirements) }
            if let named = named[link], !named.isEmpty {
                requirements[link, default: .init()].namedRelatedLinks.formUnion(named)
            }
        }
        guard refreshingCheckpoint || requirements != (intent.recoveryRequirements ?? [:]) else { return }
        current.recoveryRequirements = requirements
        if mergeJournal.updateRecoveryEvidence(from: intent, to: current) {
            intent = current
            return
        }
        if refreshingCheckpoint { throw RecoveryEvidenceFailure.unsafeToRestore }
        // A restore can hide a still-trashed child from the main's next response. Persist its ID or leave the main alone.
        var incomplete = intent
        incomplete.recoveryRequiresOriginals = true
        var reduced = intent.recoveryRequirements ?? [:]
        for (link, required) in requirements where !required.namedRelatedLinks.isEmpty {
            reduced[link, default: .init()].namedRelatedLinks.formUnion(required.namedRelatedLinks)
            reduced[link, default: .init()].files.formUnion(required.files)
        }
        incomplete.recoveryRequirements = reduced
        guard mergeJournal.recordIncompleteRecovery(from: intent, to: incomplete) else {
            throw RecoveryEvidenceFailure.unsafeToRestore
        }
        intent = incomplete
        throw UploadError.internalFailure(.duplicateMergeJournalNotUpdated)
    }

    private func verifiedRecovery(
        _ intent: inout ExactDuplicateMergeIntent, mains: [String: RemoteLinkVisibility],
        copies: [String: RecoveryCopy], readEpoch: String?, allowsHolder: Bool, protectKeeper: Bool,
        final: RecoveryRead? = nil
    ) async throws -> MergeResolution? {
        let sameEpoch = readEpoch == intent.hashKeyEpoch
        let active = ([intent.kept] + intent.members.map(\.link)).filter { mains[$0]?.isActive == true }
        let sourceRequirements = { (intent: ExactDuplicateMergeIntent) in
            intent.members.map { member in
                var required = intent.recoveryRequirements?[member.link] ?? RecoveryRequirements()
                required.files.formUnion(member.moves.map { .init(link: $0.from, hash: $0.contentHash) })
                required.files.insert(.init(link: member.link, hash: intent.contentHash))
                return (source: member.link, required: required)
            }
        }
        let keeper = intent.kept
        // A permanently deleted keeper still needs its files, but no surviving copy needs its metadata.
        let keeperGone = mains[keeper] == nil
        let protectingDetails = protectKeeper && !keeperGone
        func keeperRequirements(_ snapshot: ExactDuplicateMergeIntent) -> RecoveryRequirements {
            let known = snapshot.recoveryRequirements?[keeper] ?? RecoveryRequirements()
            if protectingDetails { return known }
            return RecoveryRequirements(
                files: known.files, namedRelatedLinks: known.namedRelatedLinks,
                relatedDetails: keeperGone ? [:] : known.relatedDetails)
        }
        func preservesKeeper(
            _ snapshot: ExactDuplicateMergeIntent, in copies: [String: RecoveryCopy], sameEpoch: Bool
        ) -> Bool {
            let required = keeperRequirements(snapshot)
            if !protectingDetails && required.namedRelatedLinks.isEmpty
                && required.files.allSatisfy({ $0.link == keeper })
            {
                return true
            }
            if copies[keeper]?.provesOriginal(required, sameEpoch: sameEpoch) == true { return true }
            return sameEpoch && snapshot.recoveryRequiresOriginals != true
                && active.contains { copies[$0]?.carries(required, from: keeper, keeperGone: keeperGone) == true }
        }
        func coversSources(
            _ copy: RecoveryCopy, requirements: [(source: String, required: RecoveryRequirements)],
            intent snapshot: ExactDuplicateMergeIntent
        ) -> Bool {
            // These details are given up for the kept photo alone.
            let waived =
                copy.compound.main.linkID == keeper && mains[keeper]?.isActive == true
                ? snapshot.waivedDetails ?? [] : []
            var planned = keeperRequirements(snapshot)
            planned.files.insert(.init(link: keeper, hash: snapshot.contentHash))
            for member in snapshot.members {
                let required = snapshot.recoveryRequirements?[member.link]?.waiving(waived, on: member.link)
                for move in member.moves {
                    planned.files.insert(.init(link: move.to, hash: move.contentHash))
                    if let signature = required?.relatedDetails[move.from] {
                        planned.relatedDetails[move.to, default: []].formUnion(signature)
                    }
                }
            }
            return requirements.allSatisfy {
                copy.carries($0.required.waiving(waived, on: $0.source), from: $0.source)
            }
                && copy.carries(planned, from: keeper, keeperGone: keeperGone)
        }
        let requirements = sourceRequirements(intent)
        let allRestored =
            requirements.allSatisfy { source, required in
                mains[source]?.isActive == true
                    && copies[source]?.provesOriginal(required, sameEpoch: sameEpoch) == true
            } && preservesKeeper(intent, in: copies.filter { active.contains($0.key) }, sameEpoch: sameEpoch)
        let holder =
            allowsHolder && !allRestored
            ? active.first { link in
                guard let copy = copies[link], copy.compound.main.contentHash == intent.contentHash else {
                    return false
                }
                return coversSources(copy, requirements: requirements, intent: intent)
            } : nil
        var edit: RecoveryCopy?
        if allowsHolder, !allRestored, holder == nil, mains[intent.kept]?.isActive != true {
            let candidates = try await editSuccessors(of: intent)
            let (snapshots, _) = try await recoveryCopies(
                of: candidates.keys.sorted(), visibility: candidates, volumeID: intent.volumeID)
            try Task.checkCancellation()
            let proved = snapshots.filter { coversSources($0.value, requirements: requirements, intent: intent) }
            if proved.count == 1 { edit = proved.values.first }
        }
        let successor = edit?.compound.main.linkID
        let sources = intent.members.map(\.link)
        let links = [keeper] + sources
        // Only server times can establish a later deletion of the whole group. Read every trashed copy twice.
        let deleted =
            allowsHolder && active.isEmpty && mains.count == links.count
            && mains.values.allSatisfy { $0.trashTime != nil }
            && isLaterDeletion(of: keeper, in: mains, after: sources, trashedAt: nil)
        func preservesDeletedGroup(_ copies: [String: RecoveryCopy], _ snapshot: ExactDuplicateMergeIntent) -> Bool {
            guard let copy = copies[keeper], copy.compound.main.contentHash == snapshot.contentHash,
                sources.allSatisfy({ copies[$0]?.hasCompleteDetails == true })
            else { return false }
            return coversSources(copy, requirements: sourceRequirements(snapshot), intent: snapshot)
        }
        let checkDeletion = deleted && successor == nil && preservesDeletedGroup(copies, intent)
        guard allRestored || holder != nil || successor != nil || checkDeletion else { return nil }
        let edits = successor.map { [$0] } ?? []
        let expected = active + edits
        let recovered = successor ?? holder
        let fresh: [String: RemoteLinkVisibility]
        let current: [String: RecoveryCopy]
        let named: [String: Set<String>]
        let finalEpochMatches: Bool
        if let final {
            guard recovered == keeper, expected == [keeper] else { return nil }
            fresh = final.visibility
            current = final.copies
            named = final.named
            finalEpochMatches = final.epoch == intent.hashKeyEpoch
        } else {
            fresh = try await readAfterTrash(links + edits)
            try recordRecoveryRequirements(&intent, copies: [:], named: Self.relatedNames(in: fresh))
            if let successor, fresh[successor]?.isActiveMain != true { return nil }
            guard fresh.filter({ $0.key != successor }) == mains else { return nil }
            (current, named) = try await recoveryCopies(
                of: checkDeletion ? links : expected, visibility: fresh, volumeID: intent.volumeID)
            finalEpochMatches = (try? await checker.hashKeyEpoch()) == intent.hashKeyEpoch
            try recordRecoveryRequirements(
                &intent, copies: finalEpochMatches && sameEpoch ? current : [:], named: named)
        }
        try Task.checkCancellation()
        if checkDeletion {
            guard finalEpochMatches, preservesDeletedGroup(current, intent),
                try await readAfterTrash(links) == mains
            else { return nil }
            return .laterDeletion
        }
        if mains[keeper] == nil && intent.recoveryRequirements?[keeper] == nil {
            guard finalEpochMatches, Self.plainOriginals(intent, copies: current, named: named) else { return nil }
        }
        // A missing file read must not shrink the set that the final visibility answer has to prove.
        var compounds: [UploadRemoteCompound] = []
        for link in expected {
            guard let before = link == successor ? edit : copies[link], let copy = current[link],
                copy.provesOriginal(before.requirements, sameEpoch: sameEpoch && finalEpochMatches),
                copy.compound.allRelatedLinkIDs == copy.requirements.namedRelatedLinks,
                named[link] == copy.requirements.namedRelatedLinks
            else { return nil }
            compounds.append(copy.compound)
        }
        // Each page proves its own children alongside every main. Never reuse a previous page's main.
        let proofLinks = mains[keeper]?.isActive == true ? expected : expected + [keeper]
        let capacity = UploadDedupePipeline.protonDuplicateBatchSize - proofLinks.count
        var children = compounds.flatMap { compound in
            compound.related.map { (link: $0.linkID, main: compound.main.linkID) }
        }[...]
        // Too many mains for one answer: such a proof can release a local backup claim, but never move it.
        let spansReads = capacity <= 0
        let pageSize = spansReads ? children.count : capacity
        let paged = children.count > pageSize
        repeat {
            let page = children.prefix(pageSize)
            let last: [String: RemoteLinkVisibility]
            if let final {
                guard !paged else { return nil }
                last = final.roles
            } else {
                last = try await readAfterTrash(proofLinks + page.map(\.link), validatingRoles: false)
                try recordRecoveryRequirements(&intent, copies: [:], named: Self.relatedNames(in: last))
            }
            guard mains[keeper]?.isActive == true || last[keeper] == mains[keeper] else { return nil }
            for compound in compounds {
                let main = compound.main.linkID
                guard last[main]?.rootCopyAnswer == .activeMain, last[main] == fresh[main],
                    !paged || last[main]?.relatedPhotoLinkIDs != nil,
                    Self.agreesWithRelatedNames(last[main], compound: compound)
                else { return nil }
            }
            for child in page {
                let role = last[child.link]
                guard role?.rootCopyAnswer == .elsewhere, role?.mainPhotoLinkID == child.main else { return nil }
            }
            children = children.dropFirst(page.count)
        } while !children.isEmpty
        let finalRequirements = sourceRequirements(intent)
        if let recovered {
            guard finalEpochMatches, let holder = current[recovered],
                coversSources(holder, requirements: finalRequirements, intent: intent)
            else { return nil }
            compounds = [holder.compound]
        } else {
            guard
                finalRequirements.allSatisfy({ source, required in
                    current[source]?.provesOriginal(required, sameEpoch: finalEpochMatches) == true
                }), preservesKeeper(intent, in: current, sameEpoch: finalEpochMatches)
            else { return nil }
        }
        if successor != nil {
            // The edit can hold the old main as an attachment. It cannot inherit a local backup of that main.
            var leaving = Set(links.filter { mains[$0]?.isActive != true })
            for link in leaving {
                if let known = intent.recoveryRequirements?[link] { leaving.formUnion(known.namedRelatedLinks) }
            }
            leaving.formUnion(intent.relatedMovesByDestination.keys)
            let owners = identities.sources(withRemoteLinkIDs: leaving)
            guard localKeepReason(links: leaving, hashes: [:], epoch: intent.hashKeyEpoch, owners: owners) == nil
            else { return nil }
        }
        if spansReads {
            guard let readEpoch, (try? await checker.hashKeyEpoch()) == readEpoch else { return nil }
            try forgetBindings(of: intent)
            rankingContext.invalidate()
            await resolver.remoteMainsChangedHere()
        } else {
            let bindings =
                successor == nil
                ? recoveryBindings(for: intent, compounds: compounds, sameEpoch: finalEpochMatches) : []
            guard let bindings else { return nil }
            try rebindRecovery(bindings, for: intent)
        }
        if allRestored, mains[intent.kept]?.isActive != true { return .restored }
        return resolved(intent, visibility: mains, recoveredKeeper: recovered == intent.kept ? nil : recovered)
    }

    /// A photo that still waits for backup looks for its copy again, and a settled photo stays settled.
    /// A failed write or a newly bound row keeps the job.
    private func forgetBindings(of intent: ExactDuplicateMergeIntent) throws {
        let links = intent.links
        let failure = UploadError.internalFailure(.identityManifestNotUpdated)
        guard let owners = identities.sources(withRemoteLinkIDs: links, in: intent.volumeID) else { throw failure }
        for (link, sources) in owners {
            for source in sources {
                guard identities.forgetRemoteLinks([link], of: source, in: intent.volumeID) else { throw failure }
            }
        }
        guard identities.sources(withRemoteLinkIDs: links, in: intent.volumeID)?.values.allSatisfy(\.isEmpty) == true
        else { throw failure }
    }

    /// Decide which originals to return together, before restoring a source removes its server trash time.
    @discardableResult
    private func restoreRecoverableFiles(
        _ intent: inout ExactDuplicateMergeIntent, initial: [String: RemoteLinkVisibility], alternatives: Set<String>,
        restored: inout Bool
    ) async throws -> RemoteLinkVisibility? {
        let sources = intent.members.map(\.link)
        let links = sources + [intent.kept]
        let mains = try await readAfterTrash(links, validatingRoles: false)
        try recordRecoveryRequirements(&intent, copies: [:], named: Self.relatedNames(in: mains))
        let keeperChildren = intent.recoveryRequirements?[intent.kept]?.namedRelatedLinks ?? []
        let covered = keeperChildren.isEmpty && alternatives.contains { mains[$0].map(Self.isExplicitMain) == true }
        let later = isLaterDeletion(of: intent.kept, in: mains, after: sources, trashedAt: intent.trashedAt)
        let trashed = links.filter { link in
            guard let state = mains[link], Self.isExplicitMain(state), !state.isActive else { return false }
            return link != intent.kept || (mains == initial && !later && !covered)
        }
        restored = restored || !trashed.isEmpty
        // A full request takes all sources. Check the keeper again before a separate restore.
        try await restore(Array(trashed.prefix(Self.maximumTrashRequestSize)), volumeID: intent.volumeID)
        guard trashed.count <= Self.maximumTrashRequestSize else {
            throw UploadError.internalFailure(.mergedDuplicateLibraryCopyMissing)
        }

        var childrenByParent: [String: Set<String>] = [intent.kept: keeperChildren]
        for member in intent.members {
            for move in member.moves where move.from != member.link && move.to != intent.kept {
                childrenByParent[member.link, default: []].insert(move.from)
                childrenByParent[intent.kept, default: []].insert(move.to)
            }
            if let names = intent.recoveryRequirements?[member.link]?.namedRelatedLinks {
                childrenByParent[member.link, default: []].formUnion(names)
            }
            for file in intent.recoveryRequirements?[member.link]?.files ?? [] where file.link != member.link {
                childrenByParent[member.link, default: []].insert(file.link)
            }
        }
        var children = Set(childrenByParent.values.flatMap { $0 }).sorted()[...]
        let capacity = UploadDedupePipeline.protonDuplicateBatchSize - links.count
        let pageSize = capacity > 0 ? capacity : children.count
        while !children.isEmpty {
            let page = children.prefix(pageSize)
            let visible = try await readAfterTrash(links + Array(page), validatingRoles: false)
            try recordRecoveryRequirements(&intent, copies: [:], named: Self.relatedNames(in: visible))
            if later,
                visible[intent.kept] != mains[intent.kept]
                    || sources.contains(where: { visible[$0]?.isActiveMain != true })
            {
                throw UploadError.internalFailure(.mergedDuplicateLibraryCopyMissing)
            }
            let recoverable = page.filter { child in
                guard let state = visible[child], state.hasExplicitPhotoState, !state.isActive,
                    let parent = state.mainPhotoLinkID, childrenByParent[parent]?.contains(child) == true,
                    let owner = visible[parent], Self.isExplicitMain(owner), owner.isActive
                else { return false }
                return true
            }
            restored = restored || !recoverable.isEmpty
            try await restore(recoverable, volumeID: intent.volumeID)
            children = children.dropFirst(page.count)
        }
        return later ? mains[intent.kept] : nil
    }

    private func resolved(
        _ intent: ExactDuplicateMergeIntent, visibility: [String: RemoteLinkVisibility], recoveredKeeper: String? = nil
    ) -> MergeResolution {
        var active: Set<String> = []
        var moved: Set<String> = []
        for member in intent.members {
            guard let state = visibility[member.link] else { continue }
            if state.isActiveMain { active.insert(member.link) } else { moved.insert(member.link) }
        }
        let missing = Set(intent.members.map(\.link)).subtracting(active).subtracting(moved)
        return .kept(
            keeper: recoveredKeeper, activeDuplicates: active, movedDuplicates: moved, missingDuplicates: missing)
    }

    /// Each distinct destination in the intent represents a separate file. Several members can record the same twin.
    /// Recovery prefers those links and the original source links before it uses another verified copy of the bytes.
    private func recoveryBindings(
        for intent: ExactDuplicateMergeIntent, compounds: [UploadRemoteCompound], sameEpoch: Bool
    ) -> [UploadRemoteLinkMove]? {
        var matches: [String: UploadRemoteCompound.File] = [:]
        var mains: [UploadRemoteCompound.File] = []
        var related: [UploadRemoteCompound.File] = []
        let recordedHashes = Dictionary(
            grouping: intent.members.flatMap(\.moves).flatMap { move in
                [(link: move.from, hash: move.contentHash), (link: move.to, hash: move.contentHash)]
            }, by: \.link
        ).mapValues { Set($0.map(\.hash)) }
        for compound in compounds where !sameEpoch || compound.main.contentHash == intent.contentHash {
            mains.append(compound.main)
            matches[compound.main.linkID] = compound.main
            for file in compound.related {
                if sameEpoch {
                    related.append(file)
                    matches[file.linkID] = file
                } else if let hashes = recordedHashes[file.linkID], hashes.count == 1, let hash = hashes.first {
                    // Across epochs, bind only to proven active original IDs recorded by this intent.
                    matches[file.linkID] = .init(
                        linkID: file.linkID, contentHash: hash, nameHash: file.nameHash, mimeType: file.mimeType)
                }
            }
        }
        guard let main = mains.first else { return nil }
        let required = intent.relatedMovesByDestination
        let byHash = Dictionary(grouping: related, by: \.contentHash)
        let verifiedDestinations = required.keys.filter { destination in
            guard let file = matches[destination] else { return false }
            return required[destination]?.allSatisfy { $0.contentHash == file.contentHash } == true
        }
        var used = Set(mains.map(\.linkID) + verifiedDestinations)
        var bindings = [UploadRemoteLinkMove(from: intent.kept, to: main.linkID, contentHash: intent.contentHash)]
        for destination in Set(required.keys).subtracting(verifiedDestinations).sorted() {
            guard let edges = required[destination], let hash = edges.first?.contentHash,
                edges.allSatisfy({ $0.contentHash == hash })
            else { return nil }
            let preferred = edges.map(\.from)
            let candidates = preferred.compactMap { matches[$0] } + (byHash[hash] ?? [])
            guard let file = candidates.first(where: { $0.contentHash == hash && !used.contains($0.linkID) }) else {
                return nil
            }
            used.insert(file.linkID)
            bindings.append(.init(from: destination, to: file.linkID, contentHash: hash))
        }
        return bindings.filter { $0.from != $0.to }
    }

    private func rebindRecovery(_ bindings: [UploadRemoteLinkMove], for intent: ExactDuplicateMergeIntent) throws {
        guard bindings.isEmpty || identities.rebindRemoteLinks(bindings, hashKeyEpoch: intent.hashKeyEpoch) else {
            throw UploadError.internalFailure(.identityManifestNotUpdated)
        }
    }

    /// True when the server trashed `kept` more than `concurrentTrashWindow` after the latest trash time of the members
    /// in the trash, or more than `deviceClockTrashWindow` after `trashedAt` when no member is in the trash. A member in
    /// the library can carry the time of an earlier trash, so it dates nothing. Without both times, the merge cannot
    /// tell and restores a copy.
    private func isLaterDeletion(
        of kept: String, in visibility: [String: RemoteLinkVisibility], after trashed: [String], trashedAt: Int64?
    ) -> Bool {
        guard let keeper = visibility[kept], keeper.hasExplicitPhotoState, !keeper.isActive,
            let keptTrash = keeper.trashTime
        else { return false }
        let memberTrash = trashed.compactMap { visibility[$0].flatMap { $0.isActive ? nil : $0.trashTime } }.max()
        if let memberTrash { return keptTrash > memberTrash + Self.concurrentTrashWindow }
        guard let trashedAt else { return false }
        return keptTrash > trashedAt + Self.deviceClockTrashWindow
    }

    /// The active main photos whose lineage names `kept` as replaced. Nil when the read failed or the lineage index is
    /// incomplete: an edit that it misses now would count as a later edit at the check.
    private func successors(of kept: String) async -> [String]? {
        do {
            let read = try await checker.replacingMainLinkIDs(ofReplacedLink: kept)
            guard read.complete else { return nil }
            return read.links.sorted()
        } catch {
            log("[Duplicates] the lineage read before a merge failed; its check restores a copy")
            return nil
        }
    }

    /// An edit can replace the keeper. The same proof must verify the replacement's files and metadata.
    private func editSuccessors(of intent: ExactDuplicateMergeIntent) async throws -> [String: RemoteLinkVisibility] {
        guard let known = intent.successors else { return [:] }
        let excluded = Set([intent.kept] + intent.members.map(\.link) + known)
        let successors = try await checker.replacingMainLinkIDs(ofReplacedLink: intent.kept)
        guard successors.complete else { return [:] }
        guard let pending = mergeJournal.pendingMerges() else { return [:] }
        let occupied = pending.filter { $0.volumeID == intent.volumeID && $0.key != intent.key }.flatMap(\.links)
        let candidates = successors.links.subtracting(excluded).subtracting(occupied).sorted()
        guard !candidates.isEmpty else { return [:] }
        return try await readAfterTrash(candidates).filter { $0.value.isActiveMain }
    }

    /// Restores `links`. Its answer decides nothing: a restore can apply before its answer fails, and the server's
    /// answer for a link that is in the library already is unverified. The next read decides.
    private func restore(_ links: [String], volumeID: String) async throws {
        guard !links.isEmpty else { return }
        do {
            try await remote.restoreDuplicates(links.map { PhotoUID(volumeID: volumeID, nodeID: $0) })
        } catch let error where !(error is CancellationError) {
            log("[Duplicates] a restore failed; the next read decides")
        }
    }

    public func confirmsNoPendingMerges(overlapping members: Set<PhotoUID>) -> Bool {
        guard let pending = mergeJournal.pendingMerges() else { return false }
        return pending.allSatisfy { intent in
            intent.links.allSatisfy { !members.contains(PhotoUID(volumeID: intent.volumeID, nodeID: $0)) }
        }
    }

    public func currentKeepSuggestionItems() async -> [PhotoItem]? { await remote.libraryItems() }

    public func canRetryKeepSuggestion(_ request: ExactDuplicateMergeRequest) async -> Bool {
        if request.details.isChosen && request.group.spansTrashRequests { return false }
        do {
            guard
                case .planned(let plan) = try await plan(
                    request, rankingFavorites: nil),
                plan.keptDuplicates.isEmpty,
                confirmsNoPendingMerges(overlapping: Set(request.group.members))
            else { return false }
            let sources = plan.sources
            guard sources.count == request.group.members.count - 1 else { return false }
            let owners = identities.sources(withRemoteLinkIDs: Set(sources.flatMap(\.links)))
            return sources.allSatisfy {
                localKeepReason(links: $0.links, hashes: $0.hashes, epoch: plan.epoch, owners: owners) == nil
            }
        } catch { return false }
    }

    public func activeCopiesAfterFailedMerge(_ members: [PhotoUID]) async -> Set<PhotoUID>? {
        let links = Set(members.map(\.nodeID))
        guard let volumeID = try? await remote.ownPhotosVolumeID(),
            members.allSatisfy({ $0.volumeID == volumeID }),
            let visibility = try? await readAfterTrash(links.sorted()), Set(visibility.keys) == links
        else { return nil }
        return Set(members.filter { visibility[$0.nodeID]?.isActiveMain == true })
    }

    /// Reads `links` after the trash, up to `keptReadAttempts` times. Throws the last error when every read fails.
    private static func requireMainRoles(_ links: some Sequence<RemoteLinkVisibility>) throws {
        guard links.allSatisfy({ $0.hasExplicitPhotoState && $0.mainPhotoLinkID == nil }) else {
            throw UploadError.internalFailure(.linkVisibilityIncomplete)
        }
    }

    private func readAfterTrash(
        _ links: [String], validatingRoles: Bool = true
    ) async throws -> [String: RemoteLinkVisibility] {
        var attempt = 1
        while true {
            do {
                let visibility = try await checker.linkVisibility(batching: links, requiresCompleteResponse: true)
                if validatingRoles { try Self.requireMainRoles(visibility.values) }
                return visibility
            } catch let error where !(error is CancellationError) && attempt < Self.keptReadAttempts {
                attempt += 1
                try await Task.sleep(for: keptReadRetryDelay)
            }
        }
    }
}

/// The keys of the merges between their record and the check of their kept photo. A check of the pending merges
/// skips them, so it never removes the record of a trash that is still running.
final class ExactDuplicateMergesInFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: Set<String> = []

    func insert(_ intents: [ExactDuplicateMergeIntent]) {
        lock.withLock { keys.formUnion(intents.map(\.key)) }
    }

    func remove(_ intents: [ExactDuplicateMergeIntent]) {
        lock.withLock { keys.subtract(intents.map(\.key)) }
    }

    func contains(_ intent: ExactDuplicateMergeIntent) -> Bool {
        lock.withLock { keys.contains(intent.key) }
    }
}

/// Runs the work of one finder one at a time, in the order of its start. Two checks of the pending merges that ran
/// together could both find a kept photo in the trash and both restore its duplicates and move their rows back. An
/// emptying of Recently Deleted next to a merge could delete the copies that the merge trashed before their check.
final class ExactDuplicateTurns: @unchecked Sendable {
    private let lock = NSLock()
    private var isRunning = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    /// The callers that wait for their turn.
    var waiting: Int { lock.withLock { waiters.count } }
    #if DEBUG
        /// Test hook: runs as the turn passes to a waiter, before the waiter resumes, to cancel it in that moment.
        var onHandOverForTesting: (@Sendable () -> Void)? {
            get { lock.withLock { handOverForTesting } }
            set { lock.withLock { handOverForTesting = newValue } }
        }
        private var handOverForTesting: (@Sendable () -> Void)?
    #endif

    /// Runs `check` once no earlier caller runs. A task that is cancelled while it waits leaves the queue and runs no
    /// check. A cancellation that arrives as the turn passes to it can still start the check, which then stops before
    /// its first merge.
    func run(_ check: () async -> Void) async {
        guard await enter() else { return }
        await check()
        leave()
    }

    /// Runs `body` like `run(_:)`. Throws `CancellationError` without running it when the task is cancelled while it
    /// waits. A cancellation that arrives as the turn passes to it can still run `body`.
    func runOrThrow<T>(_ body: () async throws -> T) async throws -> T {
        guard await enter() else { throw CancellationError() }
        defer { leave() }
        return try await body()
    }

    private func enter() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let admitted = lock.withLock { () -> Bool? in
                    guard !Task.isCancelled else { return false }
                    guard isRunning else {
                        isRunning = true
                        return true
                    }
                    waiters.append((id, continuation))
                    return nil
                }
                if let admitted { continuation.resume(returning: admitted) }
            }
        } onCancel: {
            lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index).continuation
            }?.resume(returning: false)
        }
    }

    /// Hands the turn to the next waiting caller.
    private func leave() {
        let next = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard !waiters.isEmpty else {
                isRunning = false
                return nil
            }
            return waiters.removeFirst().continuation
        }
        #if DEBUG
            if next != nil { onHandOverForTesting?() }
        #endif
        next?.resume(returning: true)
    }
}

/// The own volume and the favorites for the ranking, read once and shared by the pages of a screen session. The read
/// covers every member of the last scan, so one favorites listing serves each page that the person scrolls to. A
/// merge drops it, and it expires after `lifetime`.
final class ExactDuplicateRankingContext: @unchecked Sendable {
    static let lifetime: TimeInterval = 300
    private let lock = NSLock()
    private var members: Set<PhotoUID> = []
    private var cached: (volumeID: String, favorites: Set<PhotoUID>, covered: Set<PhotoUID>, readAt: Date)?

    private var generation = UUID()
    private var epoch: String?

    func scope(_ scanned: [PhotoUID], epoch: String) {
        lock.withLock {
            generation = UUID()
            self.epoch = epoch
            members = Set(scanned)
            cached = nil
        }
    }

    func value(
        for requested: [PhotoUID], epoch: String, remote: any ExactDuplicateRemote
    ) async throws -> (volumeID: String, favorites: Set<PhotoUID>) {
        var scan = epoch
        while true {
            try Task.checkCancellation()
            let (saved, scope, revision) = lock.withLock {
                if self.epoch == nil { self.epoch = scan }
                return (cached, members, self.epoch == scan ? generation : nil)
            }
            if let cached = saved, revision != nil, Date().timeIntervalSince(cached.readAt) < Self.lifetime,
                cached.covered.isSuperset(of: requested)
            {
                return (cached.volumeID, cached.favorites)
            }
            let covered = scope.union(requested)
            let volumeID = try await remote.ownPhotosVolumeID()
            let favorites = try await remote.favoriteUIDs(among: Array(covered))
            try Task.checkCancellation()
            // A new scan supersedes the listing, not the ranking task waiting for it.
            let superseded = lock.withLock {
                guard let revision else { return false }
                guard revision == generation else {
                    scan = self.epoch ?? scan
                    return true
                }
                cached = (volumeID, favorites, covered, Date())
                return false
            }
            if !superseded { return (volumeID, favorites) }
        }
    }

    func invalidate() {
        lock.withLock {
            generation = UUID()
            cached = nil
        }
    }

    /// Adds favorites that a fresh read or a write of a merge shows, so the next page needs no new listing.
    func noteFavorites(_ uids: Set<PhotoUID>) {
        guard !uids.isEmpty else { return }
        lock.withLock { cached?.favorites.formUnion(uids) }
    }
}

/// The favorites and the album covers of one run of merges, such as Merge All, read once and shared by its batches.
/// The run updates both with the writes of its merges: the favorite tag that a carry-over gives a kept photo, and the
/// covers that move to a kept photo. Another device can change them during the run, so a merge also takes the favorite
/// tags of its fresh compound reads and never loses a favorite set elsewhere.
public final class ExactDuplicateMergeRun: @unchecked Sendable {
    private let lock = NSLock()
    private let members: Set<PhotoUID>
    private var favorites: (covered: Set<PhotoUID>, uids: Set<PhotoUID>)?
    private var covers: [String: String]?
    private var unchangedFailures: [String: LibraryNetworkState] = [:]

    /// The finished groups of the running batch, the part of the running group that is done, from 0 to 1, and the
    /// copied and the total bytes of its running file.
    typealias Progress = (groups: Int, part: Double, bytes: (copied: Int64, total: Int64)?)
    private var progress: Progress = (0, 0, nil)
    private var files = (expected: 0, finished: 0)
    private var onProgress: (@Sendable (Progress) -> Void)?

    /// `onProgress` receives each whole percent of a group once.
    func beginBatch(onProgress: (@Sendable (Progress) -> Void)? = nil) {
        lock.withLock {
            unchangedFailures.removeAll()
            progress = (0, 0, nil)
            self.onProgress = onProgress
        }
    }

    func finishGroup() {
        lock.withLock { files = (0, 0) }
        advance { ($0.groups + 1, 0, nil) }
    }

    /// The running group copies `count` files before its trash. The rest of its work counts like one more file.
    func expectFiles(_ count: Int) { lock.withLock { files = (count, 0) } }

    func finishFile() {
        let files = lock.withLock {
            files.finished += 1
            return files
        }
        advance { ($0.groups, Double(files.finished) / Double(files.expected + 1), nil) }
    }

    /// Reports a transfer that fills one half of the running file, from `offset`: its download, then its upload. A
    /// report that arrives after that file ended changes nothing.
    func transfer(from offset: Double) -> @Sendable (Int64, Int64) -> Void {
        let (group, file) = lock.withLock { (progress.groups, files.finished) }
        return { [weak self] transferred, total in
            guard let self, total > 0 else { return }
            let part = offset + Double(transferred) / Double(total) / 2
            let files = lock.withLock { files }
            advance {
                guard $0.groups == group, files.finished == file else { return $0 }
                let copied = Int64(Double(total) * part)
                return (group, max($0.part, (Double(file) + part) / Double(files.expected + 1)), (copied, total))
            }
        }
    }

    private func advance(_ change: (Progress) -> Progress) {
        let publish = lock.withLock { () -> (() -> Void)? in
            let next = change(progress)
            let isVisible = next.groups != progress.groups || Int(next.part * 100) != Int(progress.part * 100)
            guard isVisible else { return nil }
            progress = next
            return onProgress.map { report in { report(next) } }
        }
        publish?()
    }

    fileprivate func beginAttempt(_ requests: [ExactDuplicateMergeRequest]) {
        lock.withLock {
            for request in requests { unchangedFailures[request.group.id] = nil }
        }
    }

    /// Record only failures that precede all writes by the failing request.
    public func noteUnchangedFailures(_ groupIDs: [String], network: LibraryNetworkState) {
        lock.withLock {
            for id in groupIDs { unchangedFailures[id] = network }
        }
    }

    func networkBeforeWriteFailure(_ groupID: String) -> LibraryNetworkState? {
        lock.withLock { unchangedFailures[groupID] }
    }

    private var paused = false
    var admissionClosed: Bool { lock.withLock { paused || copyAdmissionRevoked } }

    func setPaused(_ value: Bool) {
        let idle = lock.withLock {
            paused = value
            return value ? deviceWait : nil
        }
        idle?.cancel()
    }

    private var deviceWait: Task<Void, Never>?
    var waitingForDevice: Bool { lock.withLock { deviceWait != nil } }

    /// Stop cancels a wait for cooling or memory without taking ownership of another file transfer.
    fileprivate func waitForDevice(_ wait: @escaping @Sendable () async -> Void) async {
        guard
            let task = lock.withLock({ () -> Task<Void, Never>? in
                guard !copyAdmissionRevoked && !paused else { return nil }
                let task = Task { await wait() }
                deviceWait = task
                return task
            })
        else { return }
        defer { lock.withLock { deviceWait = nil } }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private var copyAdmissionRevoked = false
    private var copyCancellations: [UUID: @Sendable () -> Void] = [:]

    var copiesStopped: Bool { lock.withLock { copyAdmissionRevoked } }
    /// A copy of this run is still registered, so its staging must stay.
    var hasRegisteredCopies: Bool { lock.withLock { !copyCancellations.isEmpty } }

    /// Revoke admission atomically with registration. Cancel outside the lock; the caller joins each copy.
    func stopCopies() {
        let (idle, cancellations) = lock.withLock {
            copyAdmissionRevoked = true
            return (deviceWait, Array(copyCancellations.values))
        }
        idle?.cancel()
        cancellations.forEach { $0() }
    }

    /// Only this run owns this task. Completion removes only its exact registration, never another run's work.
    func copying<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let id = UUID()
        let task: Task<Value, any Error> = try lock.withLock {
            guard !copyAdmissionRevoked else { throw CancellationError() }
            let task = Task {
                try Task.checkCancellation()
                return try await operation()
            }
            copyCancellations[id] = { task.cancel() }
            return task
        }
        defer { lock.withLock { _ = copyCancellations.removeValue(forKey: id) } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// `members` holds the members of every group that the run can merge. One favorites listing covers them all.
    public init(members: [PhotoUID]) {
        self.members = Set(members)
    }

    /// The favorites among `uids`. The first call reads them for every member of the run.
    func favorites(among uids: [PhotoUID], remote: any ExactDuplicateRemote) async throws -> Set<PhotoUID> {
        if let cached = lock.withLock({ favorites }), cached.covered.isSuperset(of: uids) {
            return cached.uids.intersection(uids)
        }
        let covered = members.union(uids)
        let read = try await remote.favoriteUIDs(among: Array(covered))
        lock.withLock { favorites = (covered, read) }
        return read.intersection(uids)
    }

    /// The cover link of each own album that has one, by album ID. The first call reads them.
    func covers(albums: any SeriesAlbumCarryOver) async throws -> [String: String] {
        if let covers = lock.withLock({ covers }) { return covers }
        let read = try await albums.ownAlbumCovers()
        lock.withLock { covers = read }
        return read
    }

    func noteFavorites(_ uids: Set<PhotoUID>) {
        guard !uids.isEmpty else { return }
        lock.withLock { favorites?.uids.formUnion(uids) }
    }

    /// The next call of `favorites(among:remote:)` reads them again.
    func forgetFavorites() {
        lock.withLock { favorites = nil }
    }

    func noteCover(_ link: String, ofOwnAlbum albumID: String) {
        lock.withLock { covers?[albumID] = link }
    }
}

extension [ExactDuplicateMergeAnswer] {
    /// The connection was lost for longer than a request waits for it.
    var endsWithLostConnection: Bool {
        contains { answer in
            guard case .failure(let error) = answer.result else { return false }
            return ConnectionLossWait.isConnectionFailure(error)
        }
    }
}
