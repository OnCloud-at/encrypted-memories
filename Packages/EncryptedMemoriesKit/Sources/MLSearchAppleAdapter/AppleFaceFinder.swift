import CoreGraphics
import CoreVideo
import Foundation
import MLSearchCore
import Vision

/// Finds the faces of one image and cuts each one out in the pose that face models are trained on.
enum AppleFaceFinder {
    struct Face {
        /// Origin at the lower left of the image.
        let box: MLNormalizedRect
        let quality: Float
        /// `cropSide` x `cropSide` pixels, eyes level.
        let crop: CVReadOnlyPixelBuffer
    }

    /// Smaller or worse faces give wrong matches.
    static let minimumFacePixels: CGFloat = 32
    static let minimumQuality: Float = 0.15
    static let cropSide = 112

    /// Eyes, nose tip and mouth corners in the crop, left to right as the viewer sees them, origin at the lower left.
    /// The usual alignment points of face models for 112 pixels.
    private static let targets = [
        CGPoint(x: 38.29, y: 60.30), CGPoint(x: 73.53, y: 60.50), CGPoint(x: 56.03, y: 40.26),
        CGPoint(x: 41.55, y: 19.63), CGPoint(x: 70.73, y: 19.80),
    ]

    /// The pinned Vision revisions, the same on OS 26 and 27. Landmark revision 4 finds no landmarks in most small faces.
    static let revision = "vision-3-3-3"

    static func faces(in image: CGImage, check: @Sendable () async throws -> Void = {}) async throws -> [Face] {
        let handler = ImageRequestHandler(image)
        let size = CGSize(width: image.width, height: image.height)
        try await check()
        let found = try await handler.perform(AppleVisionComputePolicy.prepare(DetectFaceRectanglesRequest(.revision3)))
            .filter {
                let box = $0.boundingBox.toImageCoordinates(size)
                return min(box.width, box.height) >= minimumFacePixels
            }
        guard !found.isEmpty else { return [] }
        var landmarksRequest = try AppleVisionComputePolicy.prepare(DetectFaceLandmarksRequest(.revision3))
        landmarksRequest.inputFaceObservations = found
        try await check()
        let marked = try await handler.perform(landmarksRequest)
        // The quality result keeps the IDs of its input, but its landmark points are all zero.
        var qualityRequest = try AppleVisionComputePolicy.prepare(DetectFaceCaptureQualityRequest(.revision3))
        qualityRequest.inputFaceObservations = marked
        try await check()
        let rated = try await handler.perform(qualityRequest)
        var results: [Face] = []
        for observation in marked {
            try await check()
            guard let quality = rated.first(where: { $0.uuid == observation.uuid })?.captureQuality?.score,
                quality >= minimumQuality, let landmarks = observation.landmarks,
                let points = alignmentPoints(landmarks, size: size),
                let transform = similarity(from: points, to: targets),
                let box = clipped(observation.boundingBox)
            else { continue }
            results.append(Face(box: box, quality: quality, crop: try crop(image, transform)))
        }
        return results
    }

    /// The part of the box inside the image. A face at the border can have a box that ends outside.
    private static func clipped(_ box: NormalizedRect) -> MLNormalizedRect? {
        let inside = box.cgRect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !inside.isEmpty else { return nil }
        return try? MLNormalizedRect(
            x: inside.minX, y: inside.minY, width: min(inside.width, 1 - inside.minX),
            height: min(inside.height, 1 - inside.minY))
    }

    private static func alignmentPoints(
        _ landmarks: FaceObservation.Landmarks2D, size: CGSize
    ) -> [CGPoint]? {
        // Without landmarks, Vision puts every point far outside the face box. The box is 0 to 1 here.
        let plausible: ClosedRange<CGFloat> = -0.5...1.5
        func points(_ region: FaceObservation.Landmarks2D.Region) -> [CGPoint] {
            guard region.points.allSatisfy({ plausible.contains($0.x) && plausible.contains($0.y) }) else { return [] }
            return region.pointsInImageCoordinates(size, origin: .lowerLeft)
        }
        let lips = points(landmarks.outerLips)
        guard let nose = points(landmarks.noseCrest).last, let mouth = center(lips),
            let eye = center(points(landmarks.leftEye)), let otherEye = center(points(landmarks.rightEye)),
            let middle = center([eye, otherEye])
        else { return nil }
        // The way from the eyes to the mouth tells which side is left, also in a rotated photo.
        func isLeft(_ a: CGPoint, _ b: CGPoint) -> Bool {
            (b.x - a.x) * (middle.y - mouth.y) - (b.y - a.y) * (middle.x - mouth.x) > 0
        }
        guard let leftCorner = lips.min(by: isLeft), let rightCorner = lips.max(by: isLeft) else { return nil }
        return [eye, otherEye].sorted(by: isLeft) + [nose, leftCorner, rightCorner]
    }

    private static func center(_ points: [CGPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let count = CGFloat(points.count)
        return CGPoint(x: points.reduce(0) { $0 + $1.x } / count, y: points.reduce(0) { $0 + $1.y } / count)
    }

    /// One scale, one rotation and one shift that bring `points` as close as possible to `targets`. Nil for points
    /// without extent, which Vision returns for a face that is too small.
    static func similarity(from points: [CGPoint], to targets: [CGPoint]) -> CGAffineTransform? {
        guard points.count == targets.count, let from = center(points), let to = center(targets) else { return nil }
        var (cosine, sine, extent): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        for (point, target) in zip(points, targets) {
            let (x, y) = (point.x - from.x, point.y - from.y)
            cosine += x * (target.x - to.x) + y * (target.y - to.y)
            sine += x * (target.y - to.y) - y * (target.x - to.x)
            extent += x * x + y * y
        }
        guard extent > 0 else { return nil }
        cosine /= extent
        sine /= extent
        return CGAffineTransform(
            a: cosine, b: sine, c: -sine, d: cosine,
            tx: to.x - cosine * from.x + sine * from.y, ty: to.y - sine * from.x - cosine * from.y)
    }

    /// Draw straight into the model input. Converting a new CGImage per face retains Metal programs in Core Image.
    private static func crop(_ image: CGImage, _ transform: CGAffineTransform) throws -> CVReadOnlyPixelBuffer {
        var buffer = try CVMutablePixelBuffer(
            .init(
                pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                size: .init(width: cropSide, height: cropSide), compatibility: .cgBitmapContext))
        try buffer.accessUnsafeMutableRawPlaneBytes { planes in
            guard let plane = planes.first, let data = plane.bytes.baseAddress,
                let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: data, width: cropSide, height: cropSide, bitsPerComponent: 8,
                    bytesPerRow: plane.properties.bytesPerRow, space: space,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { throw FaceStoreError.unavailable }
            // Transparent pixels and areas beyond the photo must be opaque black in the model input.
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: cropSide, height: cropSide))
            context.interpolationQuality = .high
            context.concatenate(transform)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return CVReadOnlyPixelBuffer(buffer)
    }
}
