import AppKit
import Foundation
import GridCore
import ImageIO
import MetalKit
import PhotosCore
import Testing
import TimelineCore
import UniformTypeIdentifiers

@testable import TimelineFeature

@Suite @MainActor struct MetalGridDragOutCleanupTests {
    /// The grid goes away during the delivery grace of a drag, for example when the person switches the library view.
    /// The staged decrypted copies must stay for late deliveries during the grace, and go when the grace ends.
    @Test func theGraceCleanupRunsAfterTheGridReleasedTheController() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let coordinator = try #require(
            MetalGridCoordinator(
                device: device, dataSource: StubMetalGridDataSource(count: 1, volumeID: "drag-cleanup"),
                gridProfile: TimelineGridProfileConfiguration.production.defaultProfile))
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetalGridDragOutCleanupTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let item = PhotoItem(
            uid: PhotoUID(volumeID: "drag-cleanup", nodeID: "node-1"),
            captureTime: Date(timeIntervalSince1970: 1_700_000_000), mediaType: "image/jpeg")
        var controller: MetalGridDragOutController? = MetalGridDragOutController(
            spacer: NSView(), coordinator: coordinator, fileProvider: BytesFileProvider(),
            itemForUID: { _ in nil }, liftItems: { [$0] }, onFailed: { _ in },
            teardownGraceNanoseconds: 3_000_000_000, makeStagingDirectory: { staging })
        let stager = try #require(controller?.beginSession(for: [item]).stager)
        let staged = try await stager.awaitStaged(uid: item.uid).get()

        controller?.endSession()
        weak var released = controller
        controller = nil
        // The prefetch task of the session lets the controller go once it resumed on the main actor.
        for _ in 0..<200 where released != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(released == nil, "the grid released the controller during the grace")
        // Well inside the grace of 3 s: a late delivery still needs the copy.
        try await Task.sleep(for: .milliseconds(300))
        #expect(FileManager.default.fileExists(atPath: staged.path), "a late delivery still needs the copy")

        for _ in 0..<2000 where FileManager.default.fileExists(atPath: staged.path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!FileManager.default.fileExists(atPath: staged.path), "the decrypted copy must not stay")
    }
}

/// Writes a one-pixel JPEG, so the location-free copy that the default sharing setting asks for can decode it.
private struct BytesFileProvider: OriginalFileProvider {
    func writeOriginal(
        for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let context = try #require(
            CGContext(
                data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let jpeg = try #require(
            CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(jpeg, image, nil)
        try #require(CGImageDestinationFinalize(jpeg))
    }
}
