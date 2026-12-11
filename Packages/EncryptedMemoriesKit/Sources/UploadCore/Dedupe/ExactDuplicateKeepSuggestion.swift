import Foundation
import PhotosCore

/// One detail that a copy of a review-list group carries: a field of the review-list comparison with its value. A
/// copy has a detail only when the field has a value; a missing value is no detail. Two copies with different
/// values of one field each carry a detail that the other lacks.
public enum CopyDetail: Hashable, Sendable {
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

    /// This copy carries every detail that `other` carries, so a trash of `other` loses none of them. False when
    /// either fingerprint matches only its node: its details cannot be compared.
    public func carriesEveryDetail(of other: ExactDuplicateFingerprint) -> Bool {
        !matchesOnlyItsNode && !other.matchesOnlyItsNode
            && ExactDuplicateKeepSuggestion.carries(copyDetails, everyDetailOf: other.copyDetails)
    }
}

/// The rule that suggests the copy to keep in one group of a review list: the copy that carries every detail that
/// any other copy carries.
public enum ExactDuplicateKeepSuggestion {
    /// The one definition of "carries every detail": every detail of `other`, with its value, is among `details`.
    /// The suggestion of the review list and the server check of the merge both decide by it.
    public static func carries(_ details: Set<CopyDetail>, everyDetailOf other: Set<CopyDetail>) -> Bool {
        other.isSubset(of: details)
    }

    /// The unique member of `members` whose details are a superset of every other member's details. Nil when no
    /// member is a superset (each member lacks a detail that another has), when two or more members tie with the
    /// full set of details, when fewer than two members are known, or when `detailsOf` returns nil for a member
    /// whose details cannot be read.
    public static func mostDetailed(
        in members: [PhotoUID], detailsOf: (PhotoUID) -> Set<CopyDetail>?
    ) -> PhotoUID? {
        var unique: [PhotoUID] = []
        var sets: [PhotoUID: Set<CopyDetail>] = [:]
        for member in members where sets[member] == nil {
            guard let details = detailsOf(member) else { return nil }
            unique.append(member)
            sets[member] = details
        }
        guard unique.count > 1 else { return nil }
        let winners = unique.filter { member in
            unique.allSatisfy { carries(sets[member] ?? [], everyDetailOf: sets[$0] ?? []) }
        }
        return winners.count == 1 ? winners[0] : nil
    }
}

extension ExactDuplicateReviewGroup {
    /// The copy to keep in this group, as `ExactDuplicateKeepSuggestion.mostDetailed(in:detailsOf:)` chooses it:
    /// the unique member whose details are a superset of every other member's. The details are the fingerprint
    /// fields plus Live Photo, the fields that `differences(with:)` compares. `livePhoto` answers nil for a copy
    /// that the library does not show, so its Live Photo state is unknown. Nil when no member is a superset, when
    /// two tie, or when a member's fingerprint or Live Photo state is unknown, or its fingerprint matches only its
    /// own node. So every copy, the suggested one included, is in the library when a suggestion exists.
    public func keepSuggestion(
        by fingerprints: [PhotoUID: ExactDuplicateFingerprint], livePhoto: (PhotoUID) -> Bool?
    ) -> PhotoUID? {
        ExactDuplicateKeepSuggestion.mostDetailed(in: members) { member in
            guard let fingerprint = fingerprints[member], !fingerprint.matchesOnlyItsNode,
                let isLivePhoto = livePhoto(member)
            else { return nil }
            var details = fingerprint.copyDetails
            if isLivePhoto { details.insert(.livePhoto) }
            return details
        }
    }
}

/// One group's keep suggestion as the screens show and confirm it: the group, its copies, and the copy to keep.
public struct KeepSuggestion: Hashable, Sendable, Identifiable {
    public let groupID: String
    /// The copies of the group that the confirmation showed.
    public let members: [PhotoUID]
    /// The copy that carries every detail of the other copies.
    public let keep: PhotoUID

    public var id: String { groupID }

    public init(groupID: String, members: [PhotoUID], keep: PhotoUID) {
        self.groupID = groupID
        self.members = members
        self.keep = keep
    }
}

/// What a confirmation of keep suggestions did. The merge reads every copy on the server again before it moves
/// one, so `moved` holds only copies that the trash took.
public struct ReviewKeepOutcome: Equatable, Sendable {
    /// The copies that moved to the Trash. Their suggested copies stayed in the library.
    public let moved: [PhotoUID]
    /// The copies that should have moved and are still in the library. Nil after a failure when the library could
    /// not be read again, so the number is unknown.
    public let stayed: [PhotoUID]?
    /// The groups whose copies all stayed before any write: a group changed since it was shown, it left the list,
    /// or a merge ran.
    public let skipped: [String]
    /// A read or a write failed. Some copies can have moved.
    public let failed: Bool

    public init(moved: [PhotoUID] = [], stayed: [PhotoUID]? = [], skipped: [String] = [], failed: Bool = false) {
        self.moved = moved
        self.stayed = stayed
        self.skipped = skipped
        self.failed = failed
    }
}
