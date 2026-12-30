import Foundation
import PhotosCore

@MainActor
public struct ExactDuplicatesRoute {
    public var similar = false
    public init() {}

    public func hasSimilar(in model: ExactDuplicatesModel) -> Bool {
        model.isListed(.possible) || model.isListed(.moments)
    }

    public mutating func update(in model: ExactDuplicatesModel) {
        if !hasSimilar(in: model) { similar = false }
    }

    public func offersMergeAll(of model: ExactDuplicatesModel) -> Bool {
        !similar || !hasSimilar(in: model)
    }
}

extension ExactDuplicatesModel {
    /// Each content hash appears once, even when some copies also form an equal subset.
    public struct Card: Identifiable, Equatable, Sendable {
        public internal(set) var index: Int
        public let exact: Group?
        public let review: ExactDuplicateReviewGroup?
        public let list: ExactDuplicateReviewList?
        public let suggestion: KeepSuggestion?
        public let rotated: Set<PhotoUID>
        public let reason: String?
        public let canMerge: Bool
        public var id: String { exact?.id ?? review?.id ?? "" }
        var contentHash: String { exact?.scanGroup.contentHash ?? id }
        public var members: [PhotoUID] { exact?.members ?? review?.members ?? [] }
        public var marked: PhotoUID? { canMerge ? exact?.kept : suggestion?.keep }
        public var identifier: String { list?.identifier ?? "duplicates" }
        public var offersComparison: Bool { !rotated.isEmpty || (!canMerge && suggestion == nil) }
        public var needsReview: Bool {
            offersComparison || suggestion?.givesUpDetails == true
        }
    }

    public func cards(in list: ExactDuplicateReviewList) -> LazyMapCollection<Range<Int>, Card> {
        let groups = reviewGroups(list)
        return groups.indices.lazy.map { index in
            Card(
                index: index, exact: nil, review: groups[index], list: list, suggestion: nil,
                rotated: [], reason: nil, canMerge: false)
        }
    }
}
