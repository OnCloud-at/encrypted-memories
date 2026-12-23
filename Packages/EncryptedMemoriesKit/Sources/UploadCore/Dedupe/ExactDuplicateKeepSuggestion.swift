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
    /// The copy is a Live Photo. The fingerprint does not hold it; the review list reads it from the library item,
    /// as in `ExactDuplicateReviewGroup.differences(with:)`.
    case livePhoto
    /// A category tag of the copy, such as portraits, by the raw value of `PhotoTag`. The favorite tag is no detail:
    /// the merge carries it over to the kept copy.
    case tag(Int)
}

extension ExactDuplicateFingerprint {
    /// The details that this copy carries: every field of the review-list comparison whose value is known. The
    /// file size is no value of the fingerprint, and copies with the same bytes share it; Live Photo is read from
    /// the library item instead.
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

/// The rule that suggests the copy to keep in one group of a review list: the copy that carries every detail that
/// any other copy carries.
public enum ExactDuplicateKeepSuggestion {
    /// The details of one copy: its fingerprint fields, its Live Photo state, and its tags other than the favorite
    /// tag. Nil when one of them is unknown, or when the fingerprint matches only its node. The review list and the
    /// merge map each copy through this one function. The file name and the file's modification time are no details:
    /// the name names the file, not the photo, the kept copy keeps its own name, and a moved copy keeps its name in
    /// Recently Deleted until it is emptied.
    public static func details(
        of fingerprint: ExactDuplicateFingerprint?, isLivePhoto: Bool?, tags: Set<Int>?
    ) -> Set<CopyDetail>? {
        guard let fingerprint, !fingerprint.matchesOnlyItsNode, let isLivePhoto, let tags else { return nil }
        var details = fingerprint.copyDetails
        if isLivePhoto { details.insert(.livePhoto) }
        for tag in tags where tag != PhotoTag.favorites.rawValue { details.insert(.tag(tag)) }
        return details
    }

    /// The one definition of "carries every detail": every detail of `other`, with its value, is among `details`.
    /// The suggestion of the review list and the server check of the merge both decide by it.
    public static func carries(_ details: Set<CopyDetail>, everyDetailOf other: Set<CopyDetail>) -> Bool {
        other.isSubset(of: details)
    }

    /// The unique member of `members` whose details are a superset of every other member's details, or why there is
    /// none. `detailsOf` returns nil for a member whose details cannot be read. Fewer than two known members give
    /// `.detailsUnknown` for an unreadable member and nil otherwise, because one copy has nothing to suggest.
    ///
    /// The stored fields that the fingerprint does not compare, such as the orientation or the iCloud identifier, never
    /// decide a suggestion: the visible details decide, as the review list shows them. The stored fields only
    /// veto. When the unique copy lacks a stored field of another copy, the merge would keep that copy.
    /// A missing stored read leaves the details of a unique copy unknown. Without a unique copy, no read can add one.
    public static func decide(
        in members: [PhotoUID], detailsOf: (PhotoUID) -> Set<CopyDetail>?,
        storedDetailsOf: (PhotoUID) -> Set<StoredDetail>?
    ) -> KeepSuggestionDecision? {
        var unique: [PhotoUID] = []
        var details: [PhotoUID: Set<CopyDetail>] = [:]
        for member in members where details[member] == nil {
            guard let known = detailsOf(member) else { return .noSuggestion(.detailsUnknown) }
            unique.append(member)
            details[member] = known
        }
        guard unique.count > 1 else { return nil }
        let winners = unique.filter { member in
            details.values.allSatisfy { carries(details[member] ?? [], everyDetailOf: $0) }
        }
        switch winners.count {
        case 1:
            let stored = unique.compactMap(storedDetailsOf)
            guard stored.count == unique.count, let keptStored = storedDetailsOf(winners[0]) else {
                return .noSuggestion(.detailsUnknown)
            }
            let lacksAStoredField = stored.contains { !$0.isSubset(of: keptStored) }
            return lacksAStoredField ? .noSuggestion(.noCopyHasEveryDetail) : .keep(winners[0])
        case 0: return .noSuggestion(.noCopyHasEveryDetail)
        default: return .noSuggestion(.copiesHaveTheSameDetails)
        }
    }
}

/// What the rule decides for one group: the copy to keep, or why it suggests none.
public enum KeepSuggestionDecision: Equatable, Sendable {
    case keep(PhotoUID)
    case noSuggestion(KeepSuggestionAbsence)
}

/// Why a group of the review list has no copy to keep. The core decides it; the screens only show its sentence.
public enum KeepSuggestionAbsence: Equatable, Sendable {
    /// Each copy lacks a detail that another copy has.
    case noCopyHasEveryDetail
    /// Two or more copies have every detail, and so the same details.
    case copiesHaveTheSameDetails
    /// The details of a copy are unknown: they cannot be read, or the library does not show the copy yet.
    case detailsUnknown
    /// A confirmation could not carry the suggestion out. The reason of the merge, when it named one.
    case refused(ExactDuplicateKeepReason?)
}

extension ExactDuplicateReviewGroup {
    /// What `ExactDuplicateKeepSuggestion.decide(in:detailsOf:)` decides for this group. `item` finds a copy in the
    /// library; it gives the Live Photo state and the tags. A copy that `item` does not find, or whose fingerprint
    /// is unknown or matches only its own node, has unknown details. So every copy, the suggested one included, is
    /// in the library when a suggestion exists.
    public func keepDecision(
        by fingerprints: [PhotoUID: ExactDuplicateFingerprint], storedDetails: [PhotoUID: Set<StoredDetail>],
        item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestionDecision? {
        keepDecision(fingerprintOf: { fingerprints[$0] }, storedDetails: storedDetails, item: item)
    }

    func keepDecision(
        fingerprintOf: (PhotoUID) -> ExactDuplicateFingerprint?, storedDetails: [PhotoUID: Set<StoredDetail>],
        item: (PhotoUID) -> PhotoItem?
    ) -> KeepSuggestionDecision? {
        ExactDuplicateKeepSuggestion.decide(
            in: members,
            detailsOf: { member in
                let found = item(member)
                return ExactDuplicateKeepSuggestion.details(
                    of: fingerprintOf(member), isLivePhoto: found?.isLivePhoto,
                    tags: found.map { Set($0.tags.map(\.rawValue)) })
            },
            storedDetailsOf: { storedDetails[$0] })
    }
}

/// One group's keep suggestion as the screens show and confirm it: the group, its copies, and the copy to keep.
public struct KeepSuggestion: Hashable, Sendable, Identifiable {
    public let groupID: String
    /// The copies of the group that the confirmation showed.
    public let members: [PhotoUID]
    /// The copy that carries every detail of the other copies, or the copy that the person chose.
    public let keep: PhotoUID
    /// The details of every copy that the list showed when the person chose `keep`: the choice gives up exactly these.
    /// Nil for a suggestion.
    public let shown: [PhotoUID: ExactDuplicateFingerprint]?

    public var isChosen: Bool { shown != nil }

    public var id: String { groupID }

    public init(
        groupID: String, members: [PhotoUID], keep: PhotoUID, shown: [PhotoUID: ExactDuplicateFingerprint]? = nil
    ) {
        self.groupID = groupID
        self.members = members
        self.keep = keep
        self.shown = shown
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
