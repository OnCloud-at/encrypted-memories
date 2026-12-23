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
