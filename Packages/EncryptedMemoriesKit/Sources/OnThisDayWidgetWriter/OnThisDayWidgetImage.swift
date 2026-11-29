import CoreGraphics
import Foundation
import MediaDecodingCore
import OnThisDayWidgetCore
import PhotosCore

/// Re-encodes a cached thumbnail for the widget folder: a new JPEG of at most `OnThisDayWidgetLimits.maxPixelSize` on
/// its longest side. The JPEG is made from the decoded pixels alone, so it never carries the EXIF or GPS data of the
/// cached bytes, also when the thumbnail is already small enough.
public enum OnThisDayWidgetImage {
    /// The JPEG quality of a stored photo.
    public static let quality = 0.8

    /// Nil when the cached bytes are no image.
    public static func jpeg(fromThumbnail data: Data) -> Data? {
        guard
            let decoded = ThumbnailImageDecoder.downsample(
                data, maxPixelSize: CGFloat(OnThisDayWidgetLimits.maxPixelSize))
        else { return nil }
        return JPEGEncoding.data(from: decoded.image, quality: quality)
    }
}
