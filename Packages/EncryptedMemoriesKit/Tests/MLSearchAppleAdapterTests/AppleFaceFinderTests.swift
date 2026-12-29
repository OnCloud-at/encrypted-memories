import CoreGraphics
import Testing

@testable import MLSearchAppleAdapter

@Suite struct AppleFaceFinderTests {
    @Test func aTurnedScaledAndMovedFaceReturnsToItsTargets() async throws {
        let image = try #require(
            CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        await #expect(throws: CancellationError.self) {
            try await AppleFaceFinder.faces(in: image) { throw CancellationError() }
        }
        let targets = [CGPoint(x: 38, y: 60), CGPoint(x: 74, y: 60), CGPoint(x: 56, y: 40)]
        let photo = CGAffineTransform(translationX: 200, y: -30).rotated(by: 2.5).scaledBy(x: 0.4, y: 0.4)
        let transform = try #require(
            AppleFaceFinder.similarity(from: targets.map { $0.applying(photo) }, to: targets))
        for target in targets {
            let result = target.applying(photo).applying(transform)
            #expect(abs(result.x - target.x) < 0.001 && abs(result.y - target.y) < 0.001)
        }
        // Vision marks missing landmarks with one point for all.
        #expect(AppleFaceFinder.similarity(from: Array(repeating: .zero, count: 3), to: targets) == nil)
    }
}
