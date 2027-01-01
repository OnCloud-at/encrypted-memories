import CoreGraphics
import MLSearchCore
import MediaFeedCore
import PhotosCore

/// Finds faces in the stored thumbnail of a photo. It never starts a download.
public struct AppleFaceAnalyzer: FaceAnalyzer {
    /// The largest side of a stored thumbnail. The grid size of 320 pixels loses the faces of group photos.
    static let imagePixels: CGFloat = 512

    public let version: FaceAnalysisVersion
    private let feed: ThumbnailFeedCore
    private let embedder: CoreMLFaceEmbedder
    private let mayDecode: @Sendable () -> Bool

    public init(
        feed: ThumbnailFeedCore, embedder: CoreMLFaceEmbedder, mayDecode: @escaping @Sendable () -> Bool = { true }
    ) {
        self.feed = feed
        self.embedder = embedder
        self.mayDecode = mayDecode
        version = FaceAnalysisVersion(detectorRevision: AppleFaceFinder.revision, model: embedder.descriptor)
    }

    public func faces(
        in input: FaceAnalysisInput, check: @Sendable () async throws -> Void
    ) async throws -> [DetectedFace]? {
        try await check()
        guard let image = try await Self.preview(for: input, in: feed, mayDecode: mayDecode) else { return nil }
        var faces: [DetectedFace] = []
        for face in try await AppleFaceFinder.faces(in: image, check: check) {
            try await check()
            faces.append(
                DetectedFace(
                    box: face.box, quality: face.quality, vector: try await embedder.embed(face.crop, check: check))
            )
        }
        return faces
    }

    /// The preview of one input, from the cache alone. Nil without one. An interrupted read counts as cancelled.
    static func preview(
        for input: FaceAnalysisInput, in feed: ThumbnailFeedCore, mayDecode: @escaping @Sendable () -> Bool
    ) async throws -> CGImage? {
        switch await feed.backgroundThumbnailDecodeResult(
            for: input.uid, pixels: imagePixels, rejecting: input.rejected, onRejection: input.reject,
            mayDecode: mayDecode)
        {
        case .missing: return nil
        case .interrupted: throw CancellationError()
        case .undecodable: throw FacePreviewFailure.undecodable
        case .decoded(let thumbnail): return thumbnail.image
        }
    }

    public func releaseMemory() async { await embedder.releaseModel() }
}
