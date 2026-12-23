import Foundation

/// The list that the Duplicates screen shows, on every platform: the identical copies, or a review list. Once the last
/// group of a review list left, the identical copies show until the person selects a list again.
@MainActor
public struct ExactDuplicatesRoute {
    /// The review list that the person selected. Nil for the identical copies.
    public var selected: ExactDuplicateReviewList?

    public init() {}

    /// The review list that shows. Nil for the identical copies.
    public func shown(of model: ExactDuplicatesModel) -> ExactDuplicateReviewList? {
        selected.flatMap { model.reviewGroupCount($0) > 0 ? $0 : nil }
    }

    /// The lists that the person can switch between: the identical copies first, and each review list with groups.
    public func choices(of model: ExactDuplicatesModel) -> [ExactDuplicateReviewList?] {
        [nil] + ExactDuplicateReviewList.allCases.filter { model.isListed($0) || $0 == shown(of: model) }
    }

    /// Merge All belongs to the identical copies and to the list with suggested copies.
    public func offersMergeAll(of model: ExactDuplicatesModel) -> Bool {
        let list = shown(of: model)
        return list == nil || list == ExactDuplicatesModel.keepSuggestionList
    }

    /// Call when the listed groups change.
    public mutating func follow(_ model: ExactDuplicatesModel) { selected = shown(of: model) }
}
