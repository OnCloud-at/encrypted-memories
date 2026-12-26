import Foundation
import PhotosCore

/// The data sources for cards outside the exact subsets.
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
        case .differing: L10n.string("duplicates.tab_identical")
        case .possible: L10n.string("duplicates.possible_title")
        case .moments: L10n.string("duplicates.moments_title")
        }
    }

    /// The explanation above the groups.
    public var message: String {
        switch self {
        case .differing: L10n.string("duplicates.info_message")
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

/// One group of a review list: its copies and the details that are not equal for all of them.
public struct ExactDuplicateReviewGroup: Sendable, Equatable, Identifiable {
    /// The content hash of a differing group, or the ID of a possibly identical group.
    public let id: String
    public let members: [PhotoUID]
    /// The details that differ, in `ExactDuplicateDetail` order.
    public let differences: [ExactDuplicateDetail]

    public init(id: String, members: [PhotoUID], differences: [ExactDuplicateDetail]) {
        self.id = id
        self.members = members
        self.differences = differences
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

    /// Recheck only affected groups. Without the reference picture the survivors need a new comparison.
    func without(_ trashed: Set<PhotoUID>, needsPicture: Bool) -> CheckedReviewList? {
        guard !trashed.isEmpty, groups.contains(where: { $0.members.contains(where: trashed.contains) }) else {
            return nil
        }
        let left = scan.groups.flatMap { group -> [PossibleDuplicateGroup] in
            guard group.members.contains(where: trashed.contains) else { return [group] }
            if needsPicture, policy.rule != .sameMoment, let first = group.members.first, trashed.contains(first) {
                return []
            }
            return policy.groups(of: [group.members.filter { !trashed.contains($0) }], fingerprints: scan.fingerprints)
        }
        let members = Set(left.flatMap(\.members))
        return CheckedReviewList(
            scan: PossibleDuplicateScan(
                groups: left, byteSizes: scan.byteSizes.filter { members.contains($0.key) },
                fingerprints: scan.fingerprints.filter { members.contains($0.key) }),
            policy: policy)
    }
}
