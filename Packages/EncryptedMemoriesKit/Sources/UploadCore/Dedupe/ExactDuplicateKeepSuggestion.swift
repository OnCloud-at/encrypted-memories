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
}

/// The rule that suggests the copy to keep in one group of a review list: the copy that carries every detail that
/// any other copy carries.
public enum ExactDuplicateKeepSuggestion {
    /// The unique member of `members` whose details are a superset of every other member's details. Nil when no
    /// member is a superset (each member lacks a detail that another has), when two or more members tie with the
    /// full set of details, when fewer than two members are known, or when `detailsOf` returns nil for a member
    /// whose details cannot be read. A member with a set equal to the union of all sets is a superset of every
    /// other member, so the winners are exactly the members whose set equals that union.
    public static func mostDetailed(
        in members: [PhotoUID], detailsOf: (PhotoUID) -> Set<CopyDetail>?
    ) -> PhotoUID? {
        var unique: [PhotoUID] = []
        var seen = Set<PhotoUID>()
        var sets: [PhotoUID: Set<CopyDetail>] = [:]
        var union: Set<CopyDetail> = []
        for member in members where seen.insert(member).inserted {
            guard let details = detailsOf(member) else { return nil }
            unique.append(member)
            sets[member] = details
            union.formUnion(details)
        }
        guard unique.count > 1 else { return nil }
        let winners = unique.filter { sets[$0] == union }
        return winners.count == 1 ? winners[0] : nil
    }
}

extension ExactDuplicateReviewGroup {
    /// The copy to keep in this group, as `ExactDuplicateKeepSuggestion.mostDetailed(in:detailsOf:)` chooses it:
    /// the unique member whose details are a superset of every other member's. The details are the fingerprint
    /// fields plus Live Photo, the fields that `differences(with:)` compares. Nil when no member is a superset,
    /// when two tie, or when a member's fingerprint is unknown or matches only its own node.
    public func keepSuggestion(
        by fingerprints: [PhotoUID: ExactDuplicateFingerprint], livePhoto: (PhotoUID) -> Bool = { _ in false }
    ) -> PhotoUID? {
        ExactDuplicateKeepSuggestion.mostDetailed(in: members) { member in
            guard let fingerprint = fingerprints[member], !fingerprint.matchesOnlyItsNode else { return nil }
            var details = fingerprint.copyDetails
            if livePhoto(member) { details.insert(.livePhoto) }
            return details
        }
    }
}

/// One group's keep suggestion as the screens show and confirm it: the group, its copies, and the copy to keep.
public struct KeepSuggestion: Equatable, Sendable, Identifiable {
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

/// What the confirmation of one keep suggestion did.
public enum ReviewKeepOutcome: Equatable, Sendable {
    /// The other copies moved to the Trash through the host's Move to Trash path; `kept` stayed in the library.
    case trashed(kept: PhotoUID, moved: [PhotoUID])
    /// Nothing moved: the group changed since the confirmation showed it, the rule no longer suggests the shown
    /// copy, or a merge or another confirmation runs.
    case skipped
    /// The trash write failed; no copy moved.
    case failed
}

/// What confirming every keep suggestion of a list at once did.
public struct ReviewKeepAllOutcome: Equatable, Sendable {
    /// The groups whose other copies moved to the Trash.
    public let trashed: [KeepSuggestion]
    /// The groups whose copies all stay: they changed since the summary showed them, a merge or another
    /// confirmation ran, or the trash write failed.
    public let skipped: [String]
    /// True when the trash write failed; then no group moved.
    public let failed: Bool

    public init(trashed: [KeepSuggestion] = [], skipped: [String] = [], failed: Bool = false) {
        self.trashed = trashed
        self.skipped = skipped
        self.failed = failed
    }
}

/// Why a review-list confirmation could not move copies to the Trash.
public enum ExactDuplicateReviewError: Error, Sendable {
    /// No host trash path is installed, so the review list cannot move copies.
    case trashPathUnavailable
    /// Another trash write runs, so this one does not start.
    case trashBusy
}
