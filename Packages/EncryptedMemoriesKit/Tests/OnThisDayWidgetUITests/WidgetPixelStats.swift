import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// The pixels of one rendered widget view, composited over opaque black: the darkest fill that the system can draw
/// behind a widget. The package render tests and the iOS app's Lock Screen render test share this file.
struct WidgetPixelStats: CustomStringConvertible {
    let width: Int
    let height: Int
    /// The share of pixels that the view itself covers (own alpha above one half).
    let coverage: Double
    /// The share of pixels that the view draws at all (own alpha above zero).
    let drawnShare: Double
    /// The share of pixels with a luminance of at least 48 of 255 after compositing over black.
    let brightShare: Double
    /// The share of the most frequent colour, with each channel quantised to 4 bits: text on a plain fill keeps it
    /// high, a photo or a gradient keeps it low.
    let dominantShare: Double
    /// The composited image, for export.
    let composited: CGImage

    /// The widget draws an image, not text on nothing: it covers its frame, it is not dark, and it is not one plain
    /// colour. Calibrated on the views before the artwork: a message on a plain fill has a dominant share of 0.92 to
    /// 0.96 and on no fill a coverage of 0; the artwork has 0.22, a photo 0.13 to 0.20.
    var isDesignedImage: Bool { coverage >= 0.95 && brightShare >= 0.25 && dominantShare <= 0.5 }

    var description: String {
        String(
            format: "%dx%d coverage=%.3f drawn=%.3f bright=%.3f dominant=%.3f", width, height, coverage, drawnShare,
            brightShare, dominantShare)
    }

    enum RenderError: Error {
        case noImage
        case noContext
    }

    /// Renders `view` at scale 1 into `size` and measures it, or only `region` of it (in points from the top left).
    @MainActor
    static func render<V: View>(_ view: V, size: CGSize, region: CGRect? = nil) throws -> WidgetPixelStats {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(size)
        guard let image = renderer.cgImage else { throw RenderError.noImage }
        guard let region else { return try measure(image) }
        guard let cropped = image.cropping(to: region) else { throw RenderError.noImage }
        return try measure(cropped)
    }

    static func measure(_ image: CGImage) throws -> WidgetPixelStats {
        let width = image.width
        let height = image.height
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        guard let own = bitmap(width: width, height: height), let overBlack = bitmap(width: width, height: height)
        else { throw RenderError.noContext }
        own.draw(image, in: frame)
        overBlack.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        overBlack.fill(frame)
        overBlack.draw(image, in: frame)
        guard let ownPixels = own.data?.assumingMemoryBound(to: UInt8.self),
            let blackPixels = overBlack.data?.assumingMemoryBound(to: UInt8.self),
            let composited = overBlack.makeImage()
        else { throw RenderError.noContext }
        var covered = 0
        var drawn = 0
        var bright = 0
        var colors: [Int: Int] = [:]
        for pixel in 0..<(width * height) {
            let index = pixel * 4
            if ownPixels[index + 3] > 127 { covered += 1 }
            if ownPixels[index + 3] > 0 { drawn += 1 }
            let red = Double(blackPixels[index])
            let green = Double(blackPixels[index + 1])
            let blue = Double(blackPixels[index + 2])
            if 0.2126 * red + 0.7152 * green + 0.0722 * blue >= 48 { bright += 1 }
            let key =
                Int(blackPixels[index] >> 4) << 8 | Int(blackPixels[index + 1] >> 4) << 4
                | Int(blackPixels[index + 2] >> 4)
            colors[key, default: 0] += 1
        }
        let count = Double(width * height)
        return WidgetPixelStats(
            width: width, height: height, coverage: Double(covered) / count, drawnShare: Double(drawn) / count,
            brightShare: Double(bright) / count, dominantShare: Double(colors.values.max() ?? 0) / count,
            composited: composited)
    }

    /// The share of pixels whose colour differs from `other` after compositing over black; 1 when the sizes differ.
    func differingShare(from other: WidgetPixelStats) -> Double {
        guard width == other.width, height == other.height,
            let mine = composited.dataProvider?.data, let theirs = other.composited.dataProvider?.data,
            let mineBytes = CFDataGetBytePtr(mine), let theirBytes = CFDataGetBytePtr(theirs),
            composited.bytesPerRow == other.composited.bytesPerRow
        else { return 1 }
        var differing = 0
        for row in 0..<height {
            for column in 0..<width {
                let index = row * composited.bytesPerRow + column * 4
                if (0..<3).contains(where: { mineBytes[index + $0] != theirBytes[index + $0] }) { differing += 1 }
            }
        }
        return Double(differing) / Double(width * height)
    }

    /// Writes the composited image as a PNG into `directory`, when a directory is given.
    func export(named name: String, to directory: URL?) throws {
        guard let directory else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(name).png")
        guard
            let destination = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, composited, nil)
        CGImageDestinationFinalize(destination)
    }

    /// The directory for exported renders: `ON_THIS_DAY_WIDGET_RENDER_DIR`, or none.
    static var exportDirectory: URL? {
        ProcessInfo.processInfo.environment["ON_THIS_DAY_WIDGET_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
    }

    private static func bitmap(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }
}

/// A stored widget photo as the exporter writes it: a 600 x 400 JPEG of a colour gradient.
func widgetSampleJPEG() -> Data {
    let width = 600
    let height = 400
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let gradient = CGGradient(
        colorsSpace: space,
        colors: [
            CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1), CGColor(red: 0.95, green: 0.8, blue: 0.3, alpha: 1),
        ]
            as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// The raw pixels of one rendered view, for contrast measurements.
struct WidgetRawPixels {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    @MainActor
    static func render<V: View>(_ view: V, size: CGSize) throws -> WidgetRawPixels {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(size)
        guard let image = renderer.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw WidgetPixelStats.RenderError.noImage
        }
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { throw WidgetPixelStats.RenderError.noContext }
        return WidgetRawPixels(width: image.width, height: image.height, bytes: bytes)
    }

    /// The WCAG contrast ratio of white text against the lightest pixel inside `rect` (points from the top left, at
    /// scale 1), or nil when the rectangle holds no pixel.
    func worstContrastOfWhite(in rect: CGRect) -> Double? {
        let bounds = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !bounds.isNull, bounds.width >= 1, bounds.height >= 1 else { return nil }
        var lightest = 0.0
        for row in Int(bounds.minY.rounded(.down))..<Int(bounds.maxY.rounded(.up)) {
            for column in Int(bounds.minX.rounded(.down))..<Int(bounds.maxX.rounded(.up)) {
                let index = (row * width + column) * 4
                let luminance =
                    0.2126 * Self.linear(bytes[index]) + 0.7152 * Self.linear(bytes[index + 1]) + 0.0722
                    * Self.linear(bytes[index + 2])
                lightest = max(lightest, luminance)
            }
        }
        return 1.05 / (lightest + 0.05)
    }

    private static func linear(_ value: UInt8) -> Double {
        let channel = Double(value) / 255
        return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }
}

/// Reads the frames that the views of a render report for a preference key of anchors, in the coordinates of the
/// rendered view: the frames come from the layout, not from the pixels.
@MainActor
final class AnchorFrameRecorder<Part: Hashable> {
    private(set) var frames: [Part: CGRect] = [:]

    func recording<Key: PreferenceKey>(_ view: some View, key: Key.Type) -> some View
    where Key.Value == [Part: Anchor<CGRect>] {
        view.overlayPreferenceValue(key) { anchors in
            GeometryReader { proxy in
                let _ = self.store(anchors, in: proxy)
                Color.clear
            }
        }
    }

    private func store(_ anchors: [Part: Anchor<CGRect>], in proxy: GeometryProxy) -> Bool {
        frames = anchors.mapValues { proxy[$0] }
        return true
    }
}
