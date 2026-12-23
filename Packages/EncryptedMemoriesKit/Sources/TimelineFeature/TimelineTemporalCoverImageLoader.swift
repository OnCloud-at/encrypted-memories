import Foundation
import ImageIO
import MediaByteCache
import MediaCache
import MediaDecodingCore
import PhotosCore
import TimelineCore

/// One progressively loaded temporal-cover image and whether it can fill the
/// rendered card without interpolation above its native pixel dimensions.
public struct TimelineTemporalCoverImageCandidate: Sendable {
    public let decoded: DecodedThumbnail
    public let fillsTargetWithoutUpscaling: Bool

    public init(decoded: DecodedThumbnail, fillsTargetWithoutUpscaling: Bool) {
        self.decoded = decoded
        self.fillsTargetWithoutUpscaling = fillsTargetWithoutUpscaling
    }
}

/// Loads the higher-quality stages for macOS Years and Months cards.
///
/// The grid thumbnail remains the instant first frame. This loader then reads the
/// encrypted preview cache or Proton preview. It fetches an original only when the
/// preview's real pixel dimensions cannot fill the rendered card on the current
/// display. Original bytes stay in RAM unless an existing encrypted offline-cache
/// entry is already available.
public actor TimelineTemporalCoverImageLoader {
    private let previewProvider: EncryptedOriginalProvider
    private let originalProvider: EncryptedOriginalProvider

    public init(
        media: any FullMediaProvider,
        previewCache: ThumbnailCache? = nil,
        originalsCache: ThumbnailCache? = nil
    ) {
        self.previewProvider = EncryptedOriginalProvider(media: media, cache: previewCache, policy: .persisting)
        self.originalProvider = EncryptedOriginalProvider(
            media: media,
            cache: originalsCache,
            policy: .readOnly
        )
    }

    public func previewCandidate(
        for item: PhotoItem,
        targetPixelSize: TimelineTemporalPixelSize
    ) async -> TimelineTemporalCoverImageCandidate? {
        guard !item.isVideo, !Task.isCancelled,
            let candidate = try? await previewProvider.preview(
                for: item.uid, decode: { Self.candidate(from: $0, targetPixelSize: targetPixelSize) }),
            !Task.isCancelled
        else { return nil }

        return candidate
    }

    public func originalCandidate(
        for item: PhotoItem,
        targetPixelSize: TimelineTemporalPixelSize
    ) async -> TimelineTemporalCoverImageCandidate? {
        guard !item.isVideo, !Task.isCancelled,
            let data = try? await originalProvider.originalData(for: item.uid),
            !Task.isCancelled
        else { return nil }

        return Self.candidate(from: data, targetPixelSize: targetPixelSize)
    }

    private nonisolated static func candidate(
        from data: Data,
        targetPixelSize: TimelineTemporalPixelSize
    ) -> TimelineTemporalCoverImageCandidate? {
        guard let sourceSize = sourcePixelSize(data) else { return nil }
        let fills = TimelineTemporalCoverResolutionPolicy.sourceFillsTargetWithoutUpscaling(
            source: sourceSize,
            target: targetPixelSize
        )
        let decodeEdge = TimelineTemporalCoverResolutionPolicy.requiredDecodeLongestEdge(
            source: sourceSize,
            target: targetPixelSize
        )
        guard
            let decoded = ThumbnailImageDecoder.downsample(
                data,
                maxPixelSize: CGFloat(decodeEdge)
            )
        else { return nil }
        return TimelineTemporalCoverImageCandidate(
            decoded: decoded,
            fillsTargetWithoutUpscaling: fills
        )
    }

    private nonisolated static func sourcePixelSize(_ data: Data) -> TimelineTemporalPixelSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }

        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let swapsAxes = (5...8).contains(orientation)
        return TimelineTemporalPixelSize(
            width: swapsAxes ? height : width,
            height: swapsAxes ? width : height
        )
    }
}
