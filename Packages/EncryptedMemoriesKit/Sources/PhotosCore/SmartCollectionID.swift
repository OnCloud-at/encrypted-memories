/// One collection that the on-device analysis fills, in display order. The raw value is permanent.
public enum SmartCollectionID: String, Sendable, CaseIterable, Hashable {
    case pets
    case documents

    public var title: String {
        switch self {
        case .pets: L10n.string("smartcollections.cats_dogs")
        case .documents: L10n.string("smartcollections.documents_receipts")
        }
    }

    public var systemImage: String {
        switch self {
        case .pets: "pawprint"
        case .documents: "doc.text"
        }
    }

    /// Apply library tags when presenting indexed members, including tags received after indexing.
    public func allowsMember(_ item: PhotoItem) -> Bool {
        self != .documents || !item.tags.contains(.screenshots)
    }
}

/// What is known about the photos of a smart collection. Unknown and failed are never shown as empty, and a running
/// analysis is never shown as "no photos".
public enum SmartCollectionContent: Equatable, Sendable {
    /// Not read yet.
    case loading
    /// The read failed before it found a photo.
    case failed
    /// The photos found so far; `isComplete` is false while the analysis still has photos to check.
    case photos(Set<PhotoUID>, isComplete: Bool)
}

/// The smart collection on screen: which one, and what is known about its photos.
public struct ShownSmartCollection: Equatable, Sendable {
    public let route: PhotoFilter
    public let content: SmartCollectionContent
    /// The analysis waits, for example for power or a cooler device.
    public let isPaused: Bool

    public init(id: SmartCollectionID, content: SmartCollectionContent, isPaused: Bool = false) {
        self.init(route: .smartCollection(id), content: content, isPaused: isPaused)
    }

    public init(route: PhotoFilter, content: SmartCollectionContent, isPaused: Bool = false) {
        self.route = route
        self.content = content
        self.isPaused = isPaused
    }

    /// The photos to show; nil while none are known.
    public var photos: Set<PhotoUID>? {
        if case .photos(let uids, _) = content { return uids }
        return nil
    }

    /// The line below the title while the analysis adds photos.
    public var hint: String? {
        guard case .photos(let uids, isComplete: false) = content, !uids.isEmpty else { return nil }
        return pendingTitle
    }

    private var pendingTitle: String {
        isPaused ? L10n.string("mlsearch.status_waiting") : L10n.string("mlsearch.status_indexing")
    }

    /// The text without a photo to show. An unfinished analysis says that more can come.
    public var emptyStateCopy: PhotoFilterEmptyStateCopy {
        guard case .photos(_, isComplete: false) = content else {
            return route.emptyStateCopy
        }
        return PhotoFilterEmptyStateCopy(
            title: pendingTitle,
            description: L10n.string("smartcollections.indexing_description"), systemImage: route.systemImage)
    }
}
