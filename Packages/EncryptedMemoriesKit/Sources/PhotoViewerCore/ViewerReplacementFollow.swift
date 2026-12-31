import PhotosCore

/// Keeps an open viewer on a photo that the backup replaced while the viewer showed it.
///
/// An edit in Apple Photos replaces the earlier Proton photo: first with the pending tile of the edit, then with the
/// Proton photo that the upload made. The timeline publishes each step as `earlier -> replacing`. The viewer keeps
/// its own collection, so it swaps only the photos that left the timeline for their newest replacement, in the
/// same place. When the replacement already has its own page, the earlier page leaves instead, so no photo shows
/// twice. The open page stays on its photo or moves to that photo's replacement. A photo that left the timeline
/// without a replacement stays in the collection, as before.
public enum ViewerReplacementFollow {
    /// The longest replacement chain that one photo follows; a cycle also stops the walk.
    static let maxChainLength = 8

    public struct Followed: Sendable {
        public let pages: TimelineSnapshot
        /// The page of the photo that the open page showed, or of its replacement.
        public let current: Int
        /// Photos that took a page in this step. A UID can return with new content, such as the tile of a second
        /// edit, so a viewer drops images that it kept for these photos from an earlier showing.
        public let arrived: [PhotoUID]
    }

    /// Only a confirmed removal may drop a page without a replacement. Keep the open photo if possible,
    /// otherwise show its neighbour. No remaining page means the viewer closes.
    public static func removing(_ uid: PhotoUID, from pages: TimelineSnapshot, current: Int) -> Followed? {
        guard pages.items.indices.contains(current) else { return nil }
        let remaining = pages.removingItems(withUIDs: [uid])
        guard !remaining.isEmpty else { return nil }
        let selected = remaining.index(of: pages.items[current].uid) ?? min(current, remaining.count - 1)
        return Followed(pages: remaining, current: selected, arrived: [])
    }

    /// The collection with each replaced photo swapped for its newest replacement in `timeline`, or nil when no
    /// photo changed. The open page `current` swaps first, so it wins when two photos share one replacement.
    public static func follow(
        _ pages: TimelineSnapshot,
        current: Int,
        replacements: [PhotoUID: PhotoUID],
        timeline: TimelineSnapshot,
        canShowReplacement: (PhotoItem) -> Bool = { _ in true }
    ) -> Followed? {
        let items = pages.items
        guard !replacements.isEmpty, items.indices.contains(current) else { return nil }
        let positions = replacements.keys.compactMap { earlier -> Int? in
            guard let position = pages.index(of: earlier), timeline.index(of: earlier) == nil
            else { return nil }
            return position
        }.sorted { ($0 == current ? -1 : $0) < ($1 == current ? -1 : $1) }
        // Most library changes replace none of these photos, and the list can hold the whole library.
        guard !positions.isEmpty else { return nil }
        var followed: [PhotoItem?] = items
        var currentUID = items[current].uid
        var placed = Set<PhotoUID>()
        var arrived: [PhotoUID] = []
        var changed = false
        for position in positions {
            let earlier = items[position].uid
            guard let replacing = newestReplacement(of: earlier, replacements: replacements, timeline: timeline),
                canShowReplacement(replacing)
            else { continue }
            if pages.index(of: replacing.uid) == nil, placed.insert(replacing.uid).inserted {
                followed[position] = replacing
                arrived.append(replacing.uid)
            } else {
                // The replacement already has a page; the earlier page leaves so that no photo shows twice.
                followed[position] = nil
            }
            changed = true
            if earlier == currentUID { currentUID = replacing.uid }
        }
        guard changed else { return nil }
        let result = TimelineSnapshot(trustingOrderOf: followed.compactMap { $0 })
        guard let selected = result.index(of: currentUID) else { return nil }
        return Followed(pages: result, current: selected, arrived: arrived)
    }

    /// The last photo of the replacement chain that the timeline shows.
    private static func newestReplacement(
        of earlier: PhotoUID, replacements: [PhotoUID: PhotoUID], timeline: TimelineSnapshot
    ) -> PhotoItem? {
        var uid = earlier
        var visited: Set<PhotoUID> = [earlier]
        var newest: PhotoItem?
        for _ in 0..<maxChainLength {
            guard let next = replacements[uid], visited.insert(next).inserted else { break }
            uid = next
            if let item = timeline.item(for: next) { newest = item }
        }
        return newest
    }
}
