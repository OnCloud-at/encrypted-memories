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
    public let id: SmartCollectionID
    public let content: SmartCollectionContent

    public init(id: SmartCollectionID, content: SmartCollectionContent) {
        self.id = id
        self.content = content
    }

    /// The photos to show; nil while none are known.
    public var photos: Set<PhotoUID>? {
        if case .photos(let uids, _) = content { return uids }
        return nil
    }

    /// The line below the title while the analysis can still add photos.
    public var hint: String? {
        guard case .photos(let uids, isComplete: false) = content, !uids.isEmpty else { return nil }
        return L10n.string("mlsearch.status_indexing")
    }

    /// The text without a photo to show. A running analysis says that it still looks.
    public var emptyStateCopy: PhotoFilterEmptyStateCopy {
        guard case .photos(_, isComplete: false) = content else {
            return PhotoFilter.smartCollection(id).emptyStateCopy
        }
        return PhotoFilterEmptyStateCopy(
            title: L10n.string("mlsearch.status_indexing"),
            description: L10n.string("smartcollections.indexing_description"), systemImage: id.systemImage)
    }
}
