import PhotosCore

/// The way back through the photos that the person left for a similar one.
///
/// A similar photo opens with all similar photos as the pages of the viewer. The trail keeps the pages that they
/// replace, so Back shows the photo that the person left in its own collection.
public struct ViewerReturnTrail: Sendable {
    public struct Stop: Sendable {
        public fileprivate(set) var pages: ViewerReplacementFollow.Followed
        /// The series of the open page with the frame that it showed.
        public fileprivate(set) var series = BurstSelectionModel()
        /// The pages are similar photos, not the collection that the viewer opened with.
        fileprivate let isSimilar: Bool
        fileprivate var isChanged = false
    }

    /// The most steps back. A longer way loses its oldest step after the first one, so it still ends where it began.
    static let maxStops = 50

    private var stops: [Stop] = []
    /// True while the open pages are similar photos. The way back can be empty then, because its photo left the library.
    public private(set) var showsSimilar = false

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
        let left = ViewerReplacementFollow.Followed(items: items, pages: pages, current: current, arrived: [])
        stops.append(Stop(pages: left, series: series, isSimilar: showsSimilar))
        if stops.count > Self.maxStops { stops.remove(at: 1) }
        showsSimilar = true
        return .init(items: matches, pages: matchPages, current: page, arrived: [])
    }

    /// The pages that the person left last.
    public mutating func goBack() -> Stop? {
        guard let stop = stops.popLast() else { return nil }
        showsSimilar = stop.isSimilar
        return stop
    }

    /// The open pages with the way back. `revision` changes with every other list of pages.
    public typealias Viewer = (
        items: [PhotoItem], pages: ViewerPageIndex, current: Int, trail: ViewerReturnTrail, revision: Int
    )

    /// Follows a library change. Replaced photos change in place. A similar photo that left the library loses its page,
    /// and Back never returns to a photo that left it. `open` holds the new open pages, without items when no photo is
    /// left to show, and is nil when they stay. The work runs off the main actor, because a page list can hold the whole
    /// library; it starts again when the person moved on meanwhile.
    @MainActor
    public static func follow(
        _ change: ViewerLibraryChange, viewer: () -> Viewer
    ) async -> (trail: ViewerReturnTrail, open: Stop?)? {
        while !Task.isCancelled {
            let seen = viewer()
            let followed = await seen.trail.following(change, seen)
            let now = viewer()
            if !Task.isCancelled, (now.revision, now.current) == (seen.revision, seen.current) { return followed }
        }
        return nil
    }

    @concurrent
    private func following(_ change: ViewerLibraryChange, _ viewer: Viewer) async -> (ViewerReturnTrail, Stop?) {
        var trail = self
        let pages = ViewerReplacementFollow.Followed(
            items: viewer.items, pages: viewer.pages, current: viewer.current, arrived: [])
        var open = Stop(pages: pages, isSimilar: showsSimilar)
        open.follow(change)
        for index in trail.stops.indices { trail.stops[index].follow(change) }
        if showsSimilar, let library = change.library {
            open.keep(in: library)
            trail.stops.removeAll { library.index(of: $0.shown) == nil }
            for index in trail.stops.indices { trail.stops[index].keep(in: library) }
        }
        if open.pages.items.isEmpty, let left = trail.goBack() { return (trail, left) }
        return (trail, open.isChanged ? open : nil)
    }
}

extension ViewerReturnTrail.Stop {
    fileprivate var shown: PhotoUID { pages.items[pages.current].uid }

    fileprivate mutating func follow(_ change: ViewerLibraryChange) {
        guard
            let followed = ViewerReplacementFollow.follow(
                pages.items, pages: pages.pages, current: pages.current, replacements: change.replacements,
                timeline: change.timeline)
        else { return }
        // The series belongs to the photo that was replaced.
        if followed.items[followed.current].uid != shown { series = BurstSelectionModel() }
        // The viewer drops its images of every photo that arrived since the person left, not only of the last ones.
        pages = .init(
            items: followed.items, pages: followed.pages, current: followed.current,
            arrived: pages.arrived + followed.arrived)
        isChanged = true
    }

    /// Drops the similar photos that `library` misses. When the open one left, the next one opens.
    fileprivate mutating func keep(in library: TimelineSnapshot) {
        guard isSimilar else { return }
        let kept = pages.items.filter { library.index(of: $0.uid) != nil }
        guard kept.count < pages.items.count else { return }
        let before = pages.items[..<pages.current].count { library.index(of: $0.uid) != nil }
        pages = .init(
            items: kept, pages: ViewerPageIndex(orderedUIDs: kept.map(\.uid)),
            current: max(0, min(before, kept.count - 1)), arrived: pages.arrived)
        isChanged = true
    }
}
