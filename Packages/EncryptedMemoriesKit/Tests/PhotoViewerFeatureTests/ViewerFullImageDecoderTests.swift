import CoreGraphics
import Foundation
import ImageIO
import PhotosCore
import UniformTypeIdentifiers
import XCTest

@testable import PhotoViewerCore

final class ViewerFullImageDecoderTests: XCTestCase {
    func testDecodesGeneratedPNGAsCGImageWithoutPlatformImageWrapper() throws {
        let data = try pngData(width: 3, height: 2)

        let image = try XCTUnwrap(ViewerFullImageDecoder.decodeCGImage(data))

        XCTAssertEqual(image.width, 3)
        XCTAssertEqual(image.height, 2)
    }

    func testInvalidDataReturnsNil() {
        XCTAssertNil(ViewerFullImageDecoder.decodeCGImage(Data("not image data".utf8)))
    }

    func testBoundedDecodeCapsLongestSideAndNeverUpscales() throws {
        let data = try pngData(width: 200, height: 100)  // 200×100 original

        // A cap below the original downsamples proportionally (longest side == cap).
        let bounded = try XCTUnwrap(ViewerFullImageDecoder.decodeCGImage(data, maxPixelSize: 50))
        XCTAssertEqual(max(bounded.width, bounded.height), 50)
        XCTAssertLessThanOrEqual(bounded.width, 50)
        XCTAssertLessThanOrEqual(bounded.height, 50)

        // A cap above the original never upscales - full resolution is preserved, not enlarged.
        let notUpscaled = try XCTUnwrap(ViewerFullImageDecoder.decodeCGImage(data, maxPixelSize: 4096))
        XCTAssertEqual(notUpscaled.width, 200)
        XCTAssertEqual(notUpscaled.height, 100)

        // nil cap == full resolution (the zoom/export path is unchanged).
        let full = try XCTUnwrap(ViewerFullImageDecoder.decodeCGImage(data))
        XCTAssertEqual(full.width, 200)
        XCTAssertEqual(full.height, 100)
    }

    func testStreamedDecodeAcceptsBoundedChunksWithoutCallerAggregation() async throws {
        let data = try imageData(
            width: 4096, height: 64, type: .jpeg,
            properties: [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue])
        let cap = 3584
        func stream(_ bytes: Data) async throws -> CGImage? {
            try await ViewerFullImageDecoder.decodeStreamedCGImage(
                from: ChunkedOriginalProvider(data: bytes, chunkSize: 7),
                uid: PhotoUID(volumeID: "v", nodeID: "n"),
                maxPixelSize: cap,
                onProgress: { _ in }
            )
        }

        let decoded = try await stream(data)
        let image = try XCTUnwrap(decoded)
        XCTAssertEqual(image.width, 56)
        XCTAssertEqual(image.height, cap)

        var halves: [UInt8] = [0, 0]
        try halves.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(
                CGContext(
                    data: bytes.baseAddress, width: 1, height: 2, bitsPerComponent: 8, bytesPerRow: 1,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 2))
        }
        XCTAssertGreaterThan(halves[0], halves[1], "Rotating right must put the brighter left half at the top")

        // A JPEG can end at its first scan header. Preserve the display decoder's recovery or refusal.
        let scan = try XCTUnwrap(data.range(of: Data([0xFF, 0xDA]))).upperBound
        let length = Int(data[scan]) << 8 | Int(data[scan + 1])
        let header = data.prefix(scan + length)
        let display = ViewerFullImageDecoder.decodeCGImage(
            header, maxPixelSize: ViewerImageLoadPolicy.maxDisplayPixelSize)
        let streamed = try await stream(header)
        let buffered = ViewerFullImageDecoder.decodeCGImage(header, maxPixelSize: cap)
        for recovered in [streamed, buffered] {
            XCTAssertEqual(recovered?.width, display == nil ? nil : image.width)
            XCTAssertEqual(recovered?.height, display == nil ? nil : image.height)
        }
    }

    func testStreamedDecodeSuspendsAcrossBufferBoundaryAndRepeatedTeardown() async throws {
        let data = try pngData(width: 1_500, height: 1_200, usesNoise: true)
        XCTAssertGreaterThan(data.count, 4 * 1_024 * 1_024)

        for _ in 0..<3 {
            let decoded = try await ViewerFullImageDecoder.decodeStreamedCGImage(
                from: ChunkedOriginalProvider(data: data, chunkSize: data.count),
                uid: PhotoUID(volumeID: "v", nodeID: "large"),
                maxPixelSize: 240,
                onProgress: { _ in }
            )
            let image = try XCTUnwrap(decoded)
            XCTAssertEqual(max(image.width, image.height), 240)
        }
    }

    func testStreamedDecodeCancellationUnblocksImageIOConsumer() async throws {
        let data = try pngData(width: 200, height: 100)
        let unopened = StreamExitProbe()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ViewerFullImageDecoder.decodeStreamedCGImage(
                from: DelayedOriginalProvider(data: data, exitProbe: unopened),
                uid: PhotoUID(volumeID: "v", nodeID: "hidden"), onProgress: { _ in })
        }
        do {
            _ = try await cancelled.value
            XCTFail("a cancelled decode must throw")
        } catch is CancellationError {}
        XCTAssertFalse(unopened.didExit, "a hidden photo must not start a stream")

        for iteration in 0..<5 {
            let probe = StreamExitProbe()
            let decode = Task {
                try await ViewerFullImageDecoder.decodeStreamedCGImage(
                    from: DelayedOriginalProvider(data: data, exitProbe: probe),
                    uid: PhotoUID(volumeID: "v", nodeID: "cancel-\(iteration)"),
                    maxPixelSize: 50,
                    onProgress: { _ in }
                )
            }

            try await Task.sleep(for: .milliseconds(20))
            decode.cancel()

            do {
                _ = try await decode.value
                XCTFail("cancelled streamed decode must throw")
            } catch is CancellationError {
                // Expected: cancellation must settle both the producer and the blocking ImageIO consumer.
            }
            XCTAssertTrue(probe.didExit, "Core must join the provider before returning from cancellation")
        }
    }

    func testStreamedDecodePropagatesProviderFailureAfterJoiningDecoder() async {
        do {
            _ = try await ViewerFullImageDecoder.decodeStreamedCGImage(
                from: FailingOriginalProvider(),
                uid: PhotoUID(volumeID: "v", nodeID: "failure"),
                maxPixelSize: 50,
                onProgress: { _ in }
            )
            XCTFail("provider failure must propagate")
        } catch StreamTestError.expected {
            // Expected.
        } catch {
            XCTFail("unexpected provider error: \(error)")
        }
    }

    func testReadReleasesEachFullyConsumedChunkWhileTheQueueStaysNonEmpty() async throws {
        let queue = ViewerFullImageDecoder.SequentialByteQueue()
        let tracker = ChunkDeallocTracker()
        let size = 64 * 1024

        // One unread chunk stays queued at all times, so no read below can take the empty-queue path.
        try await queue.append(tracker.chunk(index: 0, size: size))
        for index in 1...8 {
            try await queue.append(tracker.chunk(index: index, size: size))

            var firstHalf = [UInt8](repeating: 0, count: size / 2)
            XCTAssertEqual(
                firstHalf.withUnsafeMutableBytes { queue.read(into: $0.baseAddress!, count: size / 2) },
                size / 2
            )
            XCTAssertTrue(firstHalf.allSatisfy { $0 == UInt8(index - 1) })
            // A partially read chunk must stay alive.
            XCTAssertTrue(tracker.isLive(index - 1))

            var secondHalf = [UInt8](repeating: 0, count: size / 2)
            XCTAssertEqual(
                secondHalf.withUnsafeMutableBytes { queue.read(into: $0.baseAddress!, count: size / 2) },
                size / 2
            )
            XCTAssertTrue(secondHalf.allSatisfy { $0 == UInt8(index - 1) })
            // The fully consumed chunk is released while chunk `index` stays unread.
            XCTAssertFalse(tracker.isLive(index - 1))
            XCTAssertTrue(tracker.isLive(index))
        }

        // EOF: after the producer finishes, the last chunk drains and a further read returns zero.
        queue.producerDidFinish()
        var last = [UInt8](repeating: 0, count: size)
        XCTAssertEqual(last.withUnsafeMutableBytes { queue.read(into: $0.baseAddress!, count: size) }, size)
        XCTAssertTrue(last.allSatisfy { $0 == 8 })
        XCTAssertFalse(tracker.isLive(8))
        var byte: UInt8 = 0
        XCTAssertEqual(queue.read(into: &byte, count: 1), 0)
        XCTAssertEqual(tracker.liveCount, 0)
        queue.consumerDidFinish()
    }

    func testQueueErrorCancelAndConsumerFinishReleaseBufferedChunks() async throws {
        // A producer error still delivers the buffered bytes, then ends the stream.
        do {
            let queue = ViewerFullImageDecoder.SequentialByteQueue()
            let tracker = ChunkDeallocTracker()
            try await queue.append(tracker.chunk(index: 0, size: 512))
            queue.producerDidFail(StreamTestError.expected)
            var buffer = [UInt8](repeating: 0, count: 512)
            XCTAssertEqual(buffer.withUnsafeMutableBytes { queue.read(into: $0.baseAddress!, count: 512) }, 512)
            XCTAssertTrue(buffer.allSatisfy { $0 == 0 })
            var byte: UInt8 = 0
            XCTAssertEqual(queue.read(into: &byte, count: 1), 0)
            XCTAssertEqual(tracker.liveCount, 0)
            var threw = false
            do { try await queue.append(tracker.chunk(index: 1, size: 1)) } catch { threw = true }
            XCTAssertTrue(threw)
        }
        // Cancellation releases the buffered bytes and unblocks the producer with an error.
        do {
            let queue = ViewerFullImageDecoder.SequentialByteQueue()
            let tracker = ChunkDeallocTracker()
            try await queue.append(tracker.chunk(index: 0, size: 512))
            queue.cancel()
            var byte: UInt8 = 0
            XCTAssertEqual(queue.read(into: &byte, count: 1), 0)
            XCTAssertEqual(tracker.liveCount, 0)
            var threw = false
            do { try await queue.append(tracker.chunk(index: 1, size: 1)) } catch { threw = true }
            XCTAssertTrue(threw)
        }
        // The decoder finishing releases the buffered bytes and unblocks the producer with an error.
        do {
            let queue = ViewerFullImageDecoder.SequentialByteQueue()
            let tracker = ChunkDeallocTracker()
            try await queue.append(tracker.chunk(index: 0, size: 512))
            queue.consumerDidFinish()
            XCTAssertEqual(tracker.liveCount, 0)
            var threw = false
            do { try await queue.append(tracker.chunk(index: 1, size: 1)) } catch { threw = true }
            XCTAssertTrue(threw)
        }
    }

    private func pngData(width: Int, height: Int, usesNoise: Bool = false) throws -> Data {
        try imageData(width: width, height: height, type: .png, usesNoise: usesNoise)
    }

    private func imageData(
        width: Int, height: Int, type: UTType, properties: [CFString: Any]? = nil, usesNoise: Bool = false
    ) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for index in stride(from: 0, to: pixels.count, by: 4) {
            if usesNoise {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                pixels[index] = UInt8(truncatingIfNeeded: state >> 24)
                pixels[index + 1] = UInt8(truncatingIfNeeded: state >> 32)
                pixels[index + 2] = UInt8(truncatingIfNeeded: state >> 40)
            } else if (index / 4) % width < width / 2 {
                pixels[index] = 255
            }
            pixels[index + 3] = 255
        }
        let context = try XCTUnwrap(
            CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(
                data,
                type.identifier as CFString,
                1,
                nil
            ))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary?)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

private struct ChunkedOriginalProvider: OriginalByteStreamProvider {
    let data: Data
    let chunkSize: Int

    func streamOriginalBytes(
        for uid: PhotoUID,
        onChunk: @escaping @Sendable (Data) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        for start in stride(from: 0, to: data.count, by: chunkSize) {
            try Task.checkCancellation()
            let end = min(start + chunkSize, data.count)
            try await onChunk(data.subdata(in: start..<end))
            onProgress(Double(end) / Double(data.count))
        }
    }
}

private struct DelayedOriginalProvider: OriginalByteStreamProvider {
    let data: Data
    let exitProbe: StreamExitProbe

    func streamOriginalBytes(
        for uid: PhotoUID,
        onChunk: @escaping @Sendable (Data) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        defer { exitProbe.markExited() }
        try await Task.sleep(for: .seconds(5))
        try await onChunk(data)
        onProgress(1)
    }
}

private struct FailingOriginalProvider: OriginalByteStreamProvider {
    func streamOriginalBytes(
        for uid: PhotoUID,
        onChunk: @escaping @Sendable (Data) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        throw StreamTestError.expected
    }
}

private enum StreamTestError: Error {
    case expected
}

/// Hands out one heap block per chunk and reports through the block's deallocator when the queue
/// released it, so a test can prove that consumed bytes leave memory.
private final class ChunkDeallocTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var live: Set<Int> = []

    var liveCount: Int { lock.withLock { live.count } }

    func isLive(_ index: Int) -> Bool { lock.withLock { live.contains(index) } }

    func chunk(index: Int, size: Int) -> Data {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        pointer.initializeMemory(as: UInt8.self, repeating: UInt8(index), count: size)
        lock.withLock { live.insert(index) }
        return Data(
            bytesNoCopy: pointer, count: size,
            deallocator: .custom { [self] raw, _ in
                raw.deallocate()
                lock.withLock { live.remove(index) }
            })
    }
}

private final class StreamExitProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var exited = false

    var didExit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return exited
    }

    func markExited() {
        lock.lock()
        exited = true
        lock.unlock()
    }
}
