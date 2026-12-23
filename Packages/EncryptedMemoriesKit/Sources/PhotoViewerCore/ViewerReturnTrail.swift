import PhotosCore

/// The way back through the photos that the person left for a similar one.
///
/// A similar photo opens with all similar photos as the pages of the viewer. The trail keeps the pages that they
/// replace, so Back shows the photo that the person left in its own collection.
public struct ViewerReturnTrail {
    public struct Stop {
        public fileprivate(set) var pages: ViewerReplacementFollow.Followed
        /// The series of the open page with the frame that it showed.
        public fileprivate(set) var series: BurstSelectionModel
    }

    /// The most steps back. A longer way loses its oldest step after the first one, so it still ends where it began.
    static let maxStops = 50

    private var stops: [Stop] = []

    public init() {}

    public var isEmpty: Bool { stops.isEmpty }

    /// The pages of `matches` at `match`. The trail keeps the pages `items` that the person leaves at `current`, with
    /// the shown frame of `series`.
    public mutating func open(
        _ match: PhotoItem, in matches: [PhotoItem], leaving items: [PhotoItem], pages: ViewerPageIndex, current: Int,
        series: BurstSelectionModel = BurstSelectionModel()
    ) -> ViewerReplacementFollow.Followed? {
        let matchPages = ViewerPageIndex(orderedUIDs: matches.map(\.uid))
        guard let page = matchPages.index(of: match.uid) else { return nil }
        stops.append(Stop(pages: .init(items: items, pages: pages, current: current, arrived: []), series: series))
        if stops.count > Self.maxStops { stops.remove(at: 1) }
        return .init(items: matches, pages: matchPages, current: page, arrived: [])
    }

    /// The pages that the person left last.
    public mutating func goBack() -> Stop? { stops.popLast() }

    /// Photos that the backup replaces change in the collections of the trail, too.
    public mutating func follow(_ replacements: [PhotoUID: PhotoUID], in timeline: TimelineSnapshot) {
        for index in stops.indices {
            let left = stops[index].pages
            guard
                let followed = ViewerReplacementFollow.follow(
                    left.items, pages: left.pages, current: left.current, replacements: replacements,
                    timeline: timeline)
            else { continue }
            stops[index].pages = followed
            // The series belongs to the photo that was replaced.
            if followed.items[followed.current].uid != left.items[left.current].uid {
                stops[index].series = BurstSelectionModel()
            }
        }
    }
}
