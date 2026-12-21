import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import MediaDecodingCore

@Suite("MediaDecodingCore")
struct MediaDecodingCoreTests {
    @Test func downsampleProducesBoundedCGImageAndMetadata() throws {
        let decoded = try #require(
            ThumbnailImageDecoder.downsample(Self.pngData(width: 32, height: 16), maxPixelSize: 8))

        #expect(max(decoded.pixelWidth, decoded.pixelHeight) <= 8)
        #expect(decoded.pixelWidth > 0)
        #expect(decoded.pixelHeight > 0)
        #expect(abs(CGFloat(decoded.pixelWidth) / CGFloat(decoded.pixelHeight) - 2.0) < 0.2)
        #expect(decoded.decodedCostBytes == decoded.pixelWidth * decoded.pixelHeight * 4)
    }

    @Test func invalidBytesReturnNil() {
        #expect(ThumbnailImageDecoder.downsample(Data([0x01, 0x02, 0x03]), maxPixelSize: 8) == nil)
    }

    private static func pngData(width: Int, height: Int) -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            pixels[offset] = 160
            pixels[offset + 1] = 90
            pixels[offset + 2] = 50
            pixels[offset + 3] = 255
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
