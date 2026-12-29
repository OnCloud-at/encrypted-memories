import AppKit
import CryptoKit
import Foundation
import MediaByteCache
import MediaFeedCore
import PhotosCore
import Testing

@testable import MediaCache

private let thumbnailCrawlTestKey = SymmetricKey(size: .bits256)

private enum ThumbnailCrawlWaitError: Error {
    case timedOut
}

/// Records fetch order and optionally serves payloads (or fails all requests to model a rate limit).
actor RecordingLoader: ThumbnailBatchLoader {
    private(set) var order: [PhotoUID] = []
    private let payloads: [PhotoUID: Data]
    private let failAll: Bool

    init(payloads: [PhotoUID: Data] = [:], failAll: Bool = false) {
        self.payloads = payloads
        self.failAll = failAll
    }

    func loadThumbnails(
        for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult {
        order.append(contentsOf: uids)
        guard !failAll else { return ThumbnailBatchLoadResult(batchError: "simulated 429") }
        for uid in uids { if let data = payloads[uid] { onLoaded(uid, data) } }
        return .delivered
    }

    func fetchOrder() -> [PhotoUID] { order }
    func fetched(_ uid: PhotoUID) -> Bool { order.contains(uid) }
}

/// Controllable monotonic clock for the feed's crawl-yield logic.
final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    func now() -> Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

@Suite("Thumbnail crawl yield / offline decoupling", .serialized)
struct ThumbnailCrawlYieldTests {
    @Test func diskHitWarmsRamWithoutNetwork() async throws {
        let cache = ThumbnailCache(
            namespace: "diskhit-\(UUID())", rootDirectory: timelineFeatureTestCacheRoot("yield-diskhit"))
        cache.configure(accountUID: "acct-A", key: thumbnailCrawlTestKey)
        let uid = PhotoUID(volumeID: "v", nodeID: "disk-only")
        cache.storeToDisk(Self.bytes(), for: uid)  // encrypted on disk, no RAM, no network

        let loader = RecordingLoader()  // would record any network call
        let feed = await Self.makeFeed(cache: cache, loader: loader)

        let result = await feed.warmDecoded([ThumbnailRequest(uid: uid)], priority: .visibleNow, limit: 1)
        #expect(result.decodedFromDisk == 1)
        #expect(result.queuedNetwork == 0)
        // Leave room for one tile but not two, even on a Mac with a smaller memory budget.
        let next = PhotoUID(volumeID: "v", nodeID: "next")
        cache.storeToDisk(Self.bytes(), for: next)
        let cost = try #require(feed.feedCore.memoryDecoded(for: uid)?.decodedCostBytes)
        let budget = ThumbnailFeedCoreConfiguration.desktopDecodedMemoryBudgetBytes
        feed.applyMemoryPressure(scale: 1.5 * Double(cost) / Double(budget), purge: false)
        #expect(feed.memoryCGImage(for: uid) != nil)
        _ = await feed.warmDecoded([next], limit: 1)
        #expect(feed.memoryCGImage(for: next) != nil)
        #expect(feed.memoryCGImage(for: uid) == nil)
        #expect(await feed.warmDecoded([uid], limit: 1).decodedFromDisk == 1)
        #expect(await loader.fetchOrder().isEmpty)  // decrypted disk to RAM with zero network
    }

    @Test func corruptDiskBlobDoesNotStarveVisibleFetch() async throws {
        let cache = ThumbnailCache(
            namespace: "corrupt-\(UUID())", rootDirectory: timelineFeatureTestCacheRoot("yield-corrupt"))
        cache.configure(accountUID: "acct-A", key: thumbnailCrawlTestKey)
        let uid = PhotoUID(volumeID: "v", nodeID: "corrupt")
        // A blob may exist on disk but fail to decrypt because another key wrote it. Written
        // directly to the on-disk path - not via storeToDisk - so it is not pre-marked decryptable.
        try Data(repeating: 0x09, count: 64).write(to: cache.diskURL(for: uid))
        #expect(cache.has(uid) == true)  // the file exists even though its contents are unusable

        let loader = RecordingLoader(payloads: [uid: Self.bytes()])
        let feed = await Self.makeFeed(cache: cache, loader: loader, concurrency: 1, batch: 1)

        await feed.requestPriority(uid, priority: .visibleNow)
        try await Self.waitUntil { await loader.fetched(uid) }
        #expect(await loader.fetched(uid))  // fetched from the loader despite the corrupt blob
        // The loader counts a request when it starts; the feed stores the delivered bytes afterwards.
        try await Self.waitUntil { cache.hasUsableDiskData(uid) }
        #expect(cache.hasUsableDiskData(uid) == true)  // and replaced it with a decryptable blob
    }

    private static func makeFeed(
        cache: ThumbnailCache? = nil,
        loader: RecordingLoader,
        clock: ClockBox = ClockBox(Date(timeIntervalSince1970: 1000)),
        concurrency: Int = 1,
        batch: Int = 1
    ) async -> ThumbnailFeed {
        let root = timelineFeatureTestCacheRoot("yield")
        let cache = cache ?? ThumbnailCache(namespace: "yield-\(UUID())", rootDirectory: root)
        return ThumbnailFeed(cache: cache, loader: loader, concurrency: concurrency, batch: batch, clock: clock.now)
    }

    /// Polls a condition while the async crawl runs. A timeout fails at the wait boundary.
    private static func waitUntil(_ condition: @Sendable () async -> Bool) async throws {
        for _ in 0..<60 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ThumbnailCrawlWaitError.timedOut
    }

    /// A real, decodable PNG so `warmDecoded` can downsample it.
    private static func bytes() -> Data {
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            pixels[offset] = 160
            pixels[offset + 1] = 90
            pixels[offset + 2] = 50
            pixels[offset + 3] = 255
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let cg = CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
    }
}
