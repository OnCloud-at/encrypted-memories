import PhotosCore

/// Which routes the viewer tries for the original after the read of its preview failed.
public enum ViewerOriginalFallback {
    /// Whether the viewer streams the original after `error`. A photo that the library no longer holds cannot be
    /// streamed: the stream reads the same node. Every other failure can still end well on the stream. The viewer
    /// reads the original afterwards in every case, because the encrypted originals cache can still hold the photo.
    public static func streamsAfterFailedPreview(_ error: any Error) -> Bool {
        !(error is PhotoNodeNotFoundError)
    }
}
