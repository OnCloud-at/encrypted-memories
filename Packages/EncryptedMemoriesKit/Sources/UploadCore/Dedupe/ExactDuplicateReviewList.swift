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

    /// The title above the groups.
    public var title: String {
        switch self {
        case .differing: L10n.string("duplicates.differing_title")
        case .possible: L10n.string("duplicates.possible_title")
        case .moments: L10n.string("duplicates.moments_title")
        }
    }

    /// The short title in the switch between the lists.
    public var shortTitle: String {
        switch self {
        case .differing: L10n.string("duplicates.tab_differing")
        case .possible: L10n.string("duplicates.tab_possible")
        case .moments: L10n.string("duplicates.tab_moments")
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

    /// The accessibility identifier of the list; its parts append to it.
    public var identifier: String { "duplicates.\(rawValue)" }
}

/// One detail of a copy that differs among the copies of its group.
public struct ExactDuplicateCopyDetail: Equatable, Sendable {
    public let detail: ExactDuplicateDetail
    /// Nil when the copy lacks the detail.
    public let value: String?

    /// The value as a screen shows it.
    public var text: String { value ?? L10n.string("duplicates.detail_missing") }

    /// The name and the value. A Live Photo is its own value.
    var spokenText: String { value == detail.title ? detail.title : "\(detail.title) \(text)" }
}

/// What differs among the copies of a group, found once for all of them.
public struct ExactDuplicateComparison {
    let differences: [ExactDuplicateDetail]
    /// The copies share their capture day, which the title of the group names.
    public let sharesDay: Bool
}

extension ExactDuplicateDetail {
    /// The name of the detail.
    var title: String {
        switch self {
        case .date: L10n.string("duplicates.detail_date")
        case .place: L10n.string("duplicates.detail_place")
        case .camera: L10n.string("duplicates.detail_camera")
        case .dimensions: L10n.string("duplicates.detail_dimensions")
        case .duration: L10n.string("duplicates.detail_duration")
        case .fileType: L10n.string("duplicates.detail_file_type")
        case .livePhoto: L10n.string("duplicates.detail_live_photo")
        }
    }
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

    init(scan: PossibleDuplicateScan, policy: PossibleDuplicatePolicy) {
        self.scan = scan
        self.policy = policy
        groups = scan.groups.map {
            ExactDuplicateReviewGroup(id: $0.id, members: $0.members, differences: $0.differences)
        }
    }

    /// The list without the copies in `trashed`, without a new check, or nil when it holds none of them. The other
    /// copies of a group form their groups again by the same rule, so a group whose first copy left follows its next
    /// copy.
    func without(_ trashed: Set<PhotoUID>) -> CheckedReviewList? {
        guard groups.contains(where: { $0.members.contains(where: trashed.contains) }) else { return nil }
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
