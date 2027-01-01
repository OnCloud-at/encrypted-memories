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

    public func faces(in uid: PhotoUID, check: @Sendable () async throws -> Void) async throws -> [DetectedFace]? {
        try await check()
        switch await feed.backgroundThumbnailDecodeResult(
            for: uid, pixels: Self.imagePixels, identifyRejectedPreview: true, mayDecode: mayDecode)
        {
        case .missing: return nil
        case .undecodable(let version):
            try await check()
            guard let version else { return nil }
            throw FacePreviewFailure.undecodable(version: version)
        case .decoded(let thumbnail):
            var faces: [DetectedFace] = []
            for face in try await AppleFaceFinder.faces(in: thumbnail.image, check: check) {
                try await check()
                faces.append(
                    DetectedFace(
                        box: face.box, quality: face.quality, vector: try await embedder.embed(face.crop, check: check))
                )
            }
            return faces
        }
    }

    public func previewHasChanged(for uid: PhotoUID, since version: String) -> Bool {
        feed.analysisThumbnailPreviewVersion(for: uid).map { $0 != version } ?? false
    }

    public func releaseMemory() async { await embedder.releaseModel() }
}
