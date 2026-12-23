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
    private let embed: @Sendable (CGImage) async throws -> ContiguousArray<Float32>

    /// `embed` turns one aligned face into the vector of `model`.
    public init(
        feed: ThumbnailFeedCore, model: MLModelDescriptor,
        embed: @escaping @Sendable (CGImage) async throws -> ContiguousArray<Float32>
    ) {
        self.feed = feed
        self.embed = embed
        version = FaceAnalysisVersion(detectorRevision: AppleFaceFinder.revision, model: model)
    }

    public func faces(in uid: PhotoUID) async throws -> [DetectedFace]? {
        switch await feed.backgroundThumbnailDecodeResult(for: uid, pixels: Self.imagePixels) {
        case .missing: return nil
        case .undecodable: return []
        case .decoded(let thumbnail):
            var faces: [DetectedFace] = []
            for face in try await AppleFaceFinder.faces(in: thumbnail.image) {
                faces.append(
                    DetectedFace(box: face.box, quality: face.quality, vector: try await embed(face.crop)))
            }
            return faces
        }
    }
}
