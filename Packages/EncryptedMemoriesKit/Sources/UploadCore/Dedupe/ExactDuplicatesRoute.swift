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
    public struct Card: Identifiable, Equatable {
        public let index: Int
        public let exact: Group?
        public let review: ExactDuplicateReviewGroup?
        public let list: ExactDuplicateReviewList?
        public let suggestion: KeepSuggestion?
        public let rotated: Set<PhotoUID>
        public let reason: String?
        public let canMerge: Bool
        public var id: String { exact?.id ?? review?.id ?? "" }
        public var members: [PhotoUID] { exact?.members ?? review?.members ?? [] }
        public var marked: PhotoUID? { exact?.kept ?? suggestion?.keep }
        public var identifier: String { list?.identifier ?? "duplicates" }
        public var offersComparison: Bool { !rotated.isEmpty || (!canMerge && suggestion == nil) }
        public var needsReview: Bool {
            offersComparison || suggestion?.givesUpDetails == true
        }
    }

    public func cards(
        in list: ExactDuplicateReviewList?, libraryRevision: UInt64, item: (PhotoUID) -> PhotoItem?
    ) -> [Card] {
        let rotatedText = L10n.string("duplicates.orientation")
        if let list {
            return reviewGroups(list).enumerated().map { index, group in
                Card(
                    index: index, exact: nil, review: group, list: list, suggestion: nil,
                    rotated: [], reason: nil, canMerge: false)
            }
        }
        let differing = isListed(.differing) ? differingGroups : []
        let suggestions = presentedKeepSuggestions(in: .differing, libraryRevision: libraryRevision, item: item)
        let hashes = Set(differing.map(\.id))
        let exact = visibleGroups.filter { !hashes.contains($0.scanGroup.contentHash) }
        return exact.enumerated().map { index, group in
            Card(
                index: index, exact: group, review: nil, list: nil, suggestion: Self.keepToConfirm(of: group),
                rotated: group.rotated, reason: group.rotated.isEmpty ? group.keptReasonMessage : rotatedText,
                canMerge: group.rotated.isEmpty && group.keptReason != .albumRefusesFile)
        }
            + differing.enumerated().map { index, group in
                let rotated = rotatedCopies(in: group.members)
                let suggestion = suggestions[group.id]
                let reason =
                    rotated.isEmpty
                    ? (suggestion == nil ? keepAbsenceLine(of: group, in: .differing, item: item) : nil) : rotatedText
                return Card(
                    index: index, exact: nil, review: group, list: .differing, suggestion: suggestion,
                    rotated: rotated, reason: reason, canMerge: false)
            }
    }
}
