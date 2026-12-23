import Foundation
import PhotosCore

/// A list of copies that the person compares in the viewer and moves to the trash there. No merge takes them, and they
/// add nothing to the counts or to the space that merging frees.
public enum ExactDuplicateReviewList: String, CaseIterable, Sendable, Hashable, Identifiable {
    /// Copies with the same bytes whose details differ.
    case differing
    /// Different files that are possibly the same photo.
    case possible
    /// Different files that were taken moments apart.
    case moments

    public var id: String { rawValue }

    /// The title of the row that opens the list, and of the list.
    public var title: String {
        switch self {
        case .differing: L10n.string("duplicates.differing_title")
        case .possible: L10n.string("duplicates.possible_title")
        case .moments: L10n.string("duplicates.moments_title")
        }
    }

    /// The explanation above the groups.
    public var message: String {
        switch self {
        case .differing: L10n.string("duplicates.differing_message")
        case .possible: L10n.string("duplicates.possible_message")
        case .moments: L10n.string("duplicates.moments_message")
        }
    }

    /// The rule of the check that fills the list. Nil for the copies with the same bytes, which the scan finds.
    var policy: PossibleDuplicatePolicy? {
        switch self {
        case .differing: nil
        case .possible: .standard
        case .moments: .moments
        }
    }

    /// The accessibility identifier of the row; the parts of the list append to it.
    public var identifier: String { "duplicates.\(rawValue)" }
}

/// One group of a review list: its copies and the details that are not equal for all of them.
public struct ExactDuplicateReviewGroup: Sendable, Equatable, Identifiable {
    /// The content hash of a differing group, or the ID of a possibly identical group.
    public let id: String
    public let members: [PhotoUID]
    /// The details that differ, in `ExactDuplicateDetail` order, without `livePhoto`; see `differences(with:)`.
    public let differences: [ExactDuplicateDetail]

    public init(id: String, members: [PhotoUID], differences: [ExactDuplicateDetail]) {
        self.id = id
        self.members = members
        self.differences = differences
    }

    /// `differences`, and `livePhoto` when `item` finds a Live Photo and a photo that is not one among the members. Live
    /// Photo is no detail of the fingerprint, so it never decides alone that copies differ.
    public func differences(with item: (PhotoUID) -> PhotoItem?) -> [ExactDuplicateDetail] {
        Set(members.compactMap { item($0)?.isLivePhoto }).count > 1 ? differences + [.livePhoto] : differences
    }
}

/// The groups of a review list of different files, from one check.
struct CheckedReviewList {
    let scan: PossibleDuplicateScan
    let policy: PossibleDuplicatePolicy
    let groups: [ExactDuplicateReviewGroup]

    /// Different files mostly differ in size, and the size is no detail of the fingerprint, so a size that differs joins
    /// the details that differ.
    init(scan: PossibleDuplicateScan, policy: PossibleDuplicatePolicy) {
        self.scan = scan
        self.policy = policy
        groups = scan.groups.map { group in
            let sizes = Set(group.members.compactMap { scan.byteSizes[$0] })
            let differences = group.differences + (sizes.count > 1 ? [.fileSize] : [])
            return ExactDuplicateReviewGroup(
                id: group.id, members: group.members,
                differences: ExactDuplicateDetail.allCases.filter(differences.contains))
        }
    }

    /// The list without the copies in `trashed`, without a new check. The other copies of a group form their groups
    /// again by the same rule, so a group whose first copy left follows its next copy.
    func without(_ trashed: Set<PhotoUID>) -> CheckedReviewList {
        guard groups.contains(where: { $0.members.contains(where: trashed.contains) }) else { return self }
        let left = policy.groups(
            of: groups.map { $0.members.filter { !trashed.contains($0) } }, fingerprints: scan.fingerprints)
        let members = Set(left.flatMap(\.members))
        return CheckedReviewList(
            scan: PossibleDuplicateScan(
                groups: left, byteSizes: scan.byteSizes.filter { members.contains($0.key) },
                fingerprints: scan.fingerprints.filter { members.contains($0.key) }),
            policy: policy)
    }
}
