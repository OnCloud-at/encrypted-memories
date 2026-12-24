import Foundation
import PhotosCore

/// One detail that a copy of a review-list group carries: a field of the review-list comparison with its value. A
/// copy has a detail only when the field has a value; a missing value is no detail. Two copies with different
/// values of one field each carry a detail that the other lacks.
public enum CopyDetail: Hashable, Sendable, Encodable {
    /// The capture time.
    case date(Date)
    /// The place. A copy with only one coordinate carries that half, so another copy with the full place does not
    /// carry it and wins over it only when both coordinates agree.
    case place(latitude: Double?, longitude: Double?)
    /// The camera or device that took the photo.
    case camera(String)
    /// The pixel width and height, or the one of them that is known.
    case dimensions(width: Int?, height: Int?)
    /// The length of a video in seconds.
    case duration(Double)
    /// The MIME type.
    case fileType(String)

    var kind: ExactDuplicateDetail {
        switch self {
        case .date: .date
        case .place: .place
        case .camera: .camera
        case .dimensions: .dimensions
        case .duration: .duration
        case .fileType: .fileType
        }
    }
}

extension ExactDuplicateFingerprint {
    /// The details that this copy carries: every field of the review-list comparison whose value is known. The
    /// file size is no value of the fingerprint, and copies with the same bytes share it.
    public var copyDetails: Set<CopyDetail> {
        var details: Set<CopyDetail> = []
        if let captureTime { details.insert(.date(captureTime)) }
        if latitude != nil || longitude != nil { details.insert(.place(latitude: latitude, longitude: longitude)) }
        if let device, !device.isEmpty { details.insert(.camera(device)) }
        if pixelWidth != nil || pixelHeight != nil {
            details.insert(.dimensions(width: pixelWidth, height: pixelHeight))
        }
        if let durationSeconds { details.insert(.duration(durationSeconds)) }
        if let mimeType, !mimeType.isEmpty { details.insert(.fileType(mimeType)) }
        return details
    }
}

/// The rule that preselects the copy to keep in one group of a review list. The tags, the own albums, the favorite, and
/// the Live Photo state are no loss, because the merge carries them over with the attached files. The file name and the
/// file's modification time are no details.
public enum ExactDuplicateKeepSuggestion {
    /// The best copy of `members`, and whether anything leaves with the others:
    /// 1. A copy that Proton lets the merge keep: a shared one, because a trash ends the sharing, and one that has every
    ///    attached file or can still take it.
    /// 2. A copy with which nothing is lost.
    /// 3. The copy with which the fewest kinds of detail are lost, then the date, the place, and the camera.
    /// 4. The copy with the most details on the attached files, then one that has the files already.
    /// 5. The earliest capture date: a later one is usually the time of an export or import.
    /// 6. The copy with the most stored fields that the list does not show, such as the orientation.
    /// 7. `ExactDuplicateFinder.keepOrder`.
    ///
    /// Every device reads the same facts from the server, so every device preselects the same copy. Nil for fewer than
    /// two members.
    public static func decide(
        in members: [PhotoUID], fingerprintOf: (PhotoUID) -> ExactDuplicateFingerprint?,
        storedDetailsOf: (PhotoUID) -> Set<StoredDetail>?, factsOf: (PhotoUID) -> ExactDuplicateKeepFacts
    ) -> KeepSuggestionDecision? {
        guard members.count > 1 else { return nil }
        var details: [PhotoUID: Set<CopyDetail>] = [:]
        var stored: [PhotoUID: Set<StoredDetail>] = [:]
        var files: [PhotoUID: ExactDuplicateFileLoss] = [:]
        let facts = Dictionary(members.map { ($0, factsOf($0)) }, uniquingKeysWith: { first, _ in first })
        for member in members {
            guard let fingerprint = fingerprintOf(member), !fingerprint.matchesOnlyItsNode,
                let fields = storedDetailsOf(member), let loss = facts[member]?.fileLoss
            else { return .noSuggestion(.detailsUnknown) }
            details[member] = fingerprint.copyDetails
            stored[member] = fields
            files[member] = loss
        }
        let shared = members.filter { facts[$0]?.isShared == true || facts[$0]?.isInSharedAlbum == true }
        guard shared.count < 2 else { return .noSuggestion(.refused(.shared)) }
        let able = (shared.isEmpty ? members : shared).filter { member in
            files[member]?.missing == 0
                || facts[member].map {
                    ExactDuplicateNodeFacts.takesFiles(isShared: $0.isShared, isInOwnAlbum: $0.isInOwnAlbum)
                } == true
        }
        let allDetails = details.values.reduce(into: Set<CopyDetail>()) { $0.formUnion($1) }
        let allStored = stored.values.reduce(into: Set<StoredDetail>()) { $0.formUnion($1) }
        let losses = able.map { member -> (member: PhotoUID, order: [Int], fields: Int) in
            let kinds = Set(allDetails.subtracting(details[member] ?? []).map(\.kind))
            let fields = allStored.subtracting(stored[member] ?? []).count
            let lesser = files[member]?.lesser ?? 0
            let order = [
                kinds.isEmpty && fields == 0 && lesser == 0 ? 0 : 1, kinds.count, kinds.contains(.date) ? 1 : 0,
                kinds.contains(.place) ? 1 : 0, kinds.contains(.camera) ? 1 : 0, lesser,
                files[member]?.missing == 0 ? 0 : 1,
            ]
            return (member, order, fields)
        }
        guard let least = losses.map(\.order).min(by: { $0.lexicographicallyPrecedes($1) }) else {
            return .noSuggestion(.refused(shared.isEmpty ? .albumRefusesFile : .relatedFileWithoutTwin))
        }
        var tied = losses.filter { $0.order == least }
        let earliest = tied.compactMap { fingerprintOf($0.member)?.captureTime }.min()
        tied.removeAll { fingerprintOf($0.member)?.captureTime != earliest }
        let fewest = tied.map(\.fields).min()
        let best = tied.filter { $0.fields == fewest }.map(\.member)
        guard let keep = ExactDuplicateFinder.keepOrder(best, facts: facts).first else { return nil }
        return .keep(keep, losesNothing: least.first == 0)
    }
}

/// What leaves with the other copies of a group when one copy stays, besides what the list shows.
public struct ExactDuplicateFileLoss: Sendable, Equatable {
    /// The files that the kept copy does not have.
    public let missing: Int
    /// The files that the kept copy has with the same bytes, but without every detail.
    public let lesser: Int
    /// The details of these files, and the stored fields of the photos, that the kept copy does not carry. Each is a
    /// digest bound to its photo or file. A confirmation gives up exactly these.
    public let givenUp: Set<Data>

    public init(missing: Int = 0, lesser: Int = 0, givenUp: Set<Data> = []) {
        self.missing = missing
        self.lesser = lesser
        self.givenUp = givenUp
    }
}

/// What the rule decides for one group: the copy to keep, or why it suggests none.
public enum KeepSuggestionDecision: Equatable, Sendable {
    /// The copy to keep, and whether every detail of the other copies stays with it.
    case keep(PhotoUID, losesNothing: Bool)
    case noSuggestion(KeepSuggestionAbsence)
}

/// Why a group of the review list has no copy to keep. The core decides it; the screens only show its sentence.
public enum KeepSuggestionAbsence: Equatable, Sendable {
    /// The details of a copy are unknown: they cannot be read, or the library does not show the copy yet.
    case detailsUnknown
    /// A confirmation could not carry the suggestion out. The reason of the merge, when it named one.
    case refused(ExactDuplicateKeepReason?)
}

extension ExactDuplicateReviewGroup {
    /// What `ExactDuplicateKeepSuggestion.decide` decides for this group. A copy that `item` does not find in the library
    /// has unknown details, so every copy is in the library when a suggestion exists.
    func keepDecision(
        fingerprintOf: (PhotoUID) -> ExactDuplicateFingerprint?, storedDetails: [PhotoUID: Set<StoredDetail>],
        factsOf: (PhotoUID) -> ExactDuplicateKeepFacts, item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestionDecision? {
        ExactDuplicateKeepSuggestion.decide(
            in: members, fingerprintOf: { item($0) == nil ? nil : fingerprintOf($0) },
            storedDetailsOf: { storedDetails[$0] }, factsOf: factsOf)
    }
}

/// One group's keep suggestion as the screens show and confirm it: the group, its copies, and the copy to keep.
public struct KeepSuggestion: Hashable, Sendable, Identifiable {
    public let groupID: String
    /// The copies of the group that the confirmation showed.
    public let members: [PhotoUID]
    /// The preselected copy, or the copy that the person chose.
    public let keep: PhotoUID
    /// The details of every copy that the list showed, when some of them leave with the other copies: the confirmation
    /// gives up exactly these. Nil when the kept copy carries every detail.
    public let shown: [PhotoUID: ExactDuplicateFingerprint]?
    /// The other details that leave, as the list read them, see `ExactDuplicateFileLoss`.
    public let givenUp: Set<Data>

    /// Details leave with the other copies, so only a confirmation of this one group merges it.
    public var givesUpDetails: Bool { shown != nil }

    public var id: String { groupID }

    public init(
        groupID: String, members: [PhotoUID], keep: PhotoUID, shown: [PhotoUID: ExactDuplicateFingerprint]? = nil,
        givenUp: Set<Data> = []
    ) {
        self.groupID = groupID
        self.members = members
        self.keep = keep
        self.shown = shown
        self.givenUp = givenUp
    }
}

/// The title and the message that the review list shows after a confirmation that did not move every copy.
public struct KeepResult: Equatable, Sendable {
    public let title: String
    public let message: String

    public init(title: String, message: String) {
        self.title = title
        self.message = message
    }
}

/// How Stop ended a confirmation of keep suggestions: the groups that moved copies, of every group confirmed.
public struct KeepStop: Equatable, Sendable {
    public let merged: Int
    public let total: Int

    public init(merged: Int, total: Int) {
        self.merged = merged
        self.total = total
    }
}

/// What a confirmation of keep suggestions did, counted for the whole run. The merge reads every copy on the server
/// again before it moves one, so `moved` holds only copies that the trash took.
public struct ReviewKeepOutcome: Equatable, Sendable {
    /// The copies that moved to the Trash. Their suggested copies stayed in the library.
    public let moved: [PhotoUID]
    /// Every copy that should have moved and is still in the library: kept for a reason, in a skipped group, after
    /// Stop, or after a failure as read again. Nil after a failure when the library could not be read again.
    public let stayed: [PhotoUID]?
    /// The groups whose copies all stayed before any write: before the merge or by its fresh read.
    public let skipped: [String]
    /// A read or a write failed. Some copies can have moved.
    public let failed: Bool
    /// The failure is a lost connection, which ended the run.
    public let connectionLost: Bool
    /// Set when Stop ended the run before its last group.
    public let stop: KeepStop?
    /// Why copies stayed, when any did for a reason or in a skipped group.
    public let reason: KeepSuggestionAbsence?

    public init(
        moved: [PhotoUID] = [], stayed: [PhotoUID]? = [], skipped: [String] = [], failed: Bool = false,
        connectionLost: Bool = false, stop: KeepStop? = nil, reason: KeepSuggestionAbsence? = nil
    ) {
        self.moved = moved
        self.stayed = stayed
        self.skipped = skipped
        self.failed = failed
        self.connectionLost = connectionLost
        self.stop = stop
        self.reason = reason
    }
}
