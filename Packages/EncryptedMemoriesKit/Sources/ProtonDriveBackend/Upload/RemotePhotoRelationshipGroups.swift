import Foundation

/// The link IDs of each listed photo followed by the link IDs of its related files, in listing order. The rebuild of
/// the remote content index keeps them from its first listing pass. When the library did not change since that pass,
/// the proof pass reads these groups instead of listing the library again.
struct RemotePhotoRelationshipGroups: Sendable {
    private var linkIDs: [String] = []
    private var sizes: [Int] = []

    mutating func append(photos: [PhotosListEntry]) {
        for photo in photos {
            linkIDs.append(photo.linkID)
            linkIDs.append(contentsOf: photo.relatedPhotos.map(\.linkID))
            sizes.append(1 + photo.relatedPhotos.count)
        }
    }

    func forEachGroup(_ body: ([String]) throws -> Void) rethrows {
        var start = 0
        for size in sizes {
            try body(Array(linkIDs[start..<(start + size)]))
            start += size
        }
    }

    /// Whether the stored groups stand for a new listing. Every other answer lists again.
    /// - A build that continues an interrupted one has windows from an earlier run: it lists again.
    /// - The event page must be empty, complete and still at `eventID`, the event of the first pass. An event after it
    ///   can be a changed relationship. A page that asks for a refresh or has more events is not complete.
    static func replaysFirstPass(resumedBuild: Bool, since eventID: String, page: VolumeEventPage) -> Bool {
        !resumedBuild && page.isComplete && page.events.isEmpty && !page.hasMore && !page.requiresRefresh
            && page.eventID == eventID
    }
}
