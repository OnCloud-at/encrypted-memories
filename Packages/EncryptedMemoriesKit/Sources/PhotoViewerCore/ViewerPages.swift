import Observation
import PhotosCore

/// Only the active viewer has pages. Back resolves each photo in the current grid, filter or similar row.
@MainActor @Observable
public final class ViewerPages {
    private struct Origin: Sendable {
        let uid: PhotoUID
        let frame: PhotoUID?
        let listed: Bool
        let ids: [PhotoUID]?
    }

    private static let maximumDepth = 50
    private var origins: [Origin] = []
    private let library: @MainActor () -> ViewerLibraryChange?
    private let collection: ViewerCollection?
    private let follows: Bool
    public private(set) var pages: TimelineSnapshot { didSet { revision &+= 1 } }
    public private(set) var revision = 0
    public private(set) var index: Int
    public var showsSimilar: Bool { !origins.isEmpty }

    public init(
        items: [PhotoItem], index: Int, library: @escaping @MainActor () -> ViewerLibraryChange?,
        follows: Bool, collection: ViewerCollection?
    ) {
        let initial = TimelineSnapshot(trustingOrderOf: items)
        pages = initial
        self.index = items.indices.contains(index) ? initial.index(of: items[index].uid) ?? 0 : 0
        self.library = library
        self.follows = follows
        self.collection = collection
    }

    public func open(_ match: PhotoItem, in matches: [PhotoItem], frame: PhotoUID? = nil) -> Bool {
        guard let live = library() else { return false }
        let row = TimelineSnapshot(trustingOrderOf: matches.compactMap { live.timeline.item(for: $0.uid) })
        guard let selected = row.index(of: match.uid) else { return false }
        let uid = pages.items[index].uid
        let ids = showsSimilar || (!follows && collection == nil) ? pages.items.map(\.uid) : nil
        origins.append(
            Origin(
                uid: uid, frame: frame == uid ? nil : frame,
                listed: frame.map { pages.index(of: $0) != nil || live.timeline.index(of: $0) != nil } == true, ids: ids
            ))
        if origins.count > Self.maximumDepth { origins.remove(at: 1) }
        pages = row
        index = selected
        return true
    }

    /// A swipe can finish before the view receives the library change.
    public func select(_ requested: Int, forget: ([PhotoUID]) -> Void = { _ in }) {
        guard pages.items.indices.contains(requested) else { return }
        let previous = index
        index = requested
        if showsSimilar && !follow(forget: forget) { index = previous }
    }

    public func follow(forget: ([PhotoUID]) -> Void = { _ in }) -> Bool {
        guard let live = library(), showsSimilar || follows else { return true }
        if let next = ViewerReplacementFollow.follow(
            pages, current: index, replacements: live.replacements, timeline: live.timeline)
        {
            forget(next.arrived)
            pages = next.pages
            index = next.current
        }
        guard showsSimilar, live.authoritative else { return true }
        let kept = pages.items.compactMap { live.timeline.item(for: $0.uid) }
        guard !kept.isEmpty else { return false }
        if kept != pages.items {
            let before = pages.items[..<index].count { live.timeline.index(of: $0.uid) != nil }
            pages = TimelineSnapshot(trustingOrderOf: kept)
            index = min(before, kept.count - 1)
        }
        return true
    }

    /// The whole library already has an index. Only filtered and fixed lists need rebuilding.
    public func back(provider: BurstGroupProvider? = nil, restore: (BurstSelectionModel) -> Void) async -> Bool {
        while let origin = origins.last, let live = library() {
            let depth = origins.count
            let route = depth == 1 ? collection?() : nil
            let result = await Self.resolve(origin, live, route?.items, follows: depth > 1 || follows)
            var series = BurstSelectionModel()
            if let frame = origin.frame, let base = result?.photo {
                series.seedKnownGroup(for: base, knownItems: base.burstMemberUIDs.compactMap(live.timeline.item(for:)))
                if !series.items.contains(where: { $0.uid == frame }),
                    !origin.listed || !live.authoritative || live.timeline.index(of: frame) != nil,
                    let group = try? await provider?.burstGroup(containing: base.uid)
                {
                    series.applyLoadedGroup(group, containing: base)
                }
                if let i = series.items.firstIndex(where: { $0.uid == frame }) { _ = series.selectIndex(i) }
            }
            guard origins.count == depth, !Task.isCancelled else { return true }
            guard live.revision == library()?.revision, depth > 1 || route?.revision == collection?().revision else {
                continue
            }
            if result == nil && !live.authoritative { return true }
            origins.removeLast()
            guard let result, origin.frame == nil || series.current(fallback: result.photo).uid == origin.frame else {
                continue
            }
            pages = result.pages
            index = result.index
            restore(series)
            return true
        }
        return false
    }

    @concurrent
    nonisolated private static func resolve(
        _ origin: Origin, _ live: ViewerLibraryChange, _ route: [PhotoItem]?, follows: Bool
    )
        async -> (pages: TimelineSnapshot, index: Int, photo: PhotoItem)?
    {
        func photo(_ id: PhotoUID) -> PhotoItem? {
            if let item = live.timeline.item(for: id) { return item }
            guard follows else { return nil }
            return ViewerReplacementFollow.newestReplacement(
                of: id, replacements: live.replacements, timeline: live.timeline)
        }
        let pages: TimelineSnapshot
        if let ids = origin.ids {
            pages = TimelineSnapshot(trustingOrderOf: ids.compactMap(photo))
        } else if let route {
            pages = TimelineSnapshot(trustingOrderOf: live.authoritative ? route.compactMap { photo($0.uid) } : route)
        } else {
            pages = live.timeline
        }
        guard let index = pages.index(of: photo(origin.uid)?.uid ?? origin.uid) else { return nil }
        return (pages, index, pages.items[index])
    }
}
