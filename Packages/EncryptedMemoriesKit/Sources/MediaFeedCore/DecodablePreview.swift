import Foundation
import MediaByteCache
import MediaDecodingCore
import PhotosCore

extension EncryptedOriginalProvider {
    /// The preview of a photo, from disk when the cached one decodes, else from Proton.
    public func previewData(for uid: PhotoUID) async throws -> Data {
        try await previewData(for: uid) { ThumbnailImageDecoder.downsample($0, maxPixelSize: 16) != nil }
    }
}
