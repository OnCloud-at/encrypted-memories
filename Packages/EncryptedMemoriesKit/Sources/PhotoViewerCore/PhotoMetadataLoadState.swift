import PhotosCore

/// Truthful lifecycle for the viewer's lazily loaded metadata. A missing value is not enough to distinguish
/// loading from a failed request, so every platform renders this shared state instead of inferring it.
public enum PhotoMetadataLoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded(PhotoMetadata)
    /// The provider or optional details are absent. This is a normal state, without a retry warning.
    case unavailable
    case failed
    case blocked

    public var metadata: PhotoMetadata? {
        guard case .loaded(let metadata) = self else { return nil }
        return metadata
    }
}
