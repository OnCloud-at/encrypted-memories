import AppKit
import MediaByteCache
import MediaCache
import Metal
import MetalGridComposeCore
import PhotosCore
import Testing
import TimelineCore

@testable import TimelineFeature

/// Memory pressure scales and purges both RAM tiers. Restored budgets refill from the encrypted disk cache.
@Suite struct ThumbnailFeedMemoryPressureTests {
    private struct StubLoader: ThumbnailBatchLoader {
        func loadThumbnails(
            for uids: [PhotoUID],
            onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
        ) async -> ThumbnailBatchLoadResult {
            ThumbnailBatchLoadResult()
        }
    }

    private static func pngData(side: Int = 12) -> Data {
        let ctx = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        return rep.representation(using: .png, properties: [:])!
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func settledZoomSharpensAResidentThumbnail() async throws {
        let uid = PhotoUID(volumeID: "test", nodeID: "zoom")
        let cache = ThumbnailCache(
            namespace: "zoom-upgrade-\(UUID().uuidString)",
            rootDirectory: timelineFeatureTestCacheRoot("zoom-upgrade"))
        cache.storeToDisk(Self.pngData(side: 320), for: uid)
        let feed = ThumbnailFeed(cache: cache, loader: StubLoader(), concurrency: 1, batch: 1)
        let small = ThumbnailRequest(uid: uid, pixelSize: 96)
        let prepared = await feed.feedCore.warmDecoded(
            [small], priority: .visibleNow, limit: 1, useRequestedPixels: true)
        try #require(prepared.decodedFromDisk == 1)
        try #require(feed.memoryCGImage(for: uid)?.width == 96)
        let item = PhotoItem(uid: uid, captureTime: .distantPast, mediaType: "image/png")
        let source = RealMetalGridDataSource(
            sections: [.init(id: "zoom", date: .distantPast, title: "", items: [item])], feed: feed)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let grid = try #require(
            MetalGridCoordinator(
                device: device, dataSource: source,
                gridProfile: TimelineGridProfileConfiguration.production.defaultProfile))
        grid.streamTextures(visibleUIDs: [uid], overscanUIDs: [], uploadPixels: 96)
        try #require(grid.cache.isResident(uid))

        let (wakes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { continuation.finish() }
        source.onImagesAvailable = { continuation.yield() }
        let pending = grid.streamTextures(visibleUIDs: [uid], overscanUIDs: [], allowUpgrade: true, uploadPixels: 256)
        try #require(pending, "The larger settled tile requests a sharper decode")
        var updates = wakes.makeAsyncIterator()
        while (feed.memoryCGImage(for: uid)?.width ?? 0) < 256 {
            try #require(await updates.next() != nil, "The larger decode reaches the visible grid")
        }
        grid.streamTextures(visibleUIDs: [uid], overscanUIDs: [], allowUpgrade: true, uploadPixels: 256)
        #expect(!grid.cache.residentTextureNeedsMeaningfulUpgrade(uid))
    }

    /// Two visible thumbnails whose stored images are smaller than their tiles cannot get sharper. At critical pressure
    /// the decoded tier holds one image, so frames that ask for the evicted one again would never end.
    @Test @MainActor func criticalPressurePurgesBothTiersAndFramesReadAgainOnlyAfterIt() async throws {
        let uids = ["a", "b"].map { PhotoUID(volumeID: "vol", nodeID: "\($0)-\(UUID().uuidString)") }
        let cache = ThumbnailCache(
            namespace: "feed-pressure-\(UUID().uuidString)",
            rootDirectory: timelineFeatureTestCacheRoot("feed-pressure")
        )
        for uid in uids { cache.storeToDisk(Self.pngData(), for: uid) }
        let feed = ThumbnailFeed(cache: cache, loader: StubLoader(), concurrency: 1, batch: 1)
        let governor = MemoryPressureGovernor()
        governor.register { feed.applyMemoryPressure(scale: $0.budgetScale, purge: $0.requiresImmediatePurge) }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let grid = try #require(
            MetalGridCoordinator(
                device: device, dataSource: StubMetalGridDataSource(uids: uids),
                gridProfile: TimelineGridProfileConfiguration.production.defaultProfile, memoryGovernor: governor))
        var redraws = 0
        grid.onRequestRedraw = { redraws += 1 }

        /// Streams settled frames, runs the warm work each one asks for, and returns the thumbnails read from disk.
        func readsOfSettledFrames(_ count: Int) async -> Int {
            var reads = 0
            for _ in 0..<count {
                let frame = MetalGridFrameComposer.stream(
                    cache: grid.cache, visibleIDs: uids, overscanIDs: [], effectiveUploadPixels: 64, allowUpgrade: true,
                    hasImage: { feed.memoryCGImage(for: $0) != nil }, canRetry: { _ in true },
                    provideImage: { feed.memoryCGImage(for: $0) })
                let requests = frame.warm.map { ThumbnailRequest(uid: $0, pixelSize: 64) }
                reads += await feed.warmDecoded(requests, priority: .visibleNow, limit: uids.count).decodedFromDisk
            }
            return reads
        }

        #expect(await readsOfSettledFrames(4) == 2)
        #expect(uids.allSatisfy { feed.memoryImage(for: $0) != nil && feed.memoryCGImage(for: $0) != nil })

        governor.update(MemoryConditions(pressure: .critical))
        #expect(uids.allSatisfy { feed.memoryImage(for: $0) == nil && feed.memoryCGImage(for: $0) == nil })
        #expect(await readsOfSettledFrames(20) == 0)

        redraws = 0
        governor.update(MemoryConditions())
        #expect(redraws == 1, "an idle grid draws again to finish its upgrades")
        #expect(await readsOfSettledFrames(4) == 2)
        #expect(uids.allSatisfy { feed.memoryImage(for: $0) != nil })
    }
}
