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
    private actor StubLoader: ThumbnailBatchLoader {
        let data: Data?
        let releaseDownload: AsyncStream<Void>?
        private var startsOffline: Bool

        init(data: Data? = nil, releaseDownload: AsyncStream<Void>? = nil, startsOffline: Bool = false) {
            self.data = data
            self.releaseDownload = releaseDownload
            self.startsOffline = startsOffline
        }

        func loadThumbnails(
            for uids: [PhotoUID],
            onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
        ) async -> ThumbnailBatchLoadResult {
            if let releaseDownload {
                var ready = releaseDownload.makeAsyncIterator()
                _ = await ready.next()
            }
            if startsOffline {
                startsOffline = false
                return ThumbnailBatchLoadResult(batchError: "Offline")
            }
            guard let data else { return ThumbnailBatchLoadResult() }
            for uid in uids { onLoaded(uid, data) }
            return .delivered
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

    @Test(.timeLimit(.minutes(1)), arguments: ["cached", "missing", "damaged", "failed", "invalid", "arriving"])
    @MainActor
    func settledZoomSharpensAResidentThumbnail(diskState: String) async throws {
        let uid = PhotoUID(volumeID: "test", nodeID: "zoom")
        let cache = ThumbnailCache(
            namespace: "zoom-upgrade-\(UUID().uuidString)",
            rootDirectory: timelineFeatureTestCacheRoot("zoom-upgrade"))
        let imageData = Self.pngData(side: 320)
        cache.storeToDisk(imageData, for: uid)
        let (downloadGate, releaseDownload) = AsyncStream<Void>.makeStream()
        defer { releaseDownload.finish() }
        let loader = StubLoader(
            data: imageData, releaseDownload: diskState == "damaged" ? downloadGate : nil,
            startsOffline: diskState == "failed")
        let diagnostics = PhotoDiagnostics()
        let clock = ClockBox(Date(timeIntervalSince1970: 1_000))
        let feed = ThumbnailFeed(
            cache: cache, loader: loader, concurrency: 1, batch: 1, diagnostics: diagnostics, clock: clock.now)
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

        if diskState == "arriving" {
            let soft = try #require(feed.memoryCGImage(for: uid))
            let large = ThumbnailRequest(uid: uid, pixelSize: 256)
            _ = await feed.feedCore.warmDecoded(
                [large], priority: .visibleNow, limit: 1, useRequestedPixels: true)
            let sharp = try #require(feed.memoryCGImage(for: uid))
            var ram = soft
            func drawArrival() -> Bool {
                MetalGridFrameComposer.stream(
                    cache: grid.cache, visibleIDs: [uid], overscanIDs: [], effectiveUploadPixels: 256,
                    allowUpgrade: true, hasImage: { _ in true }, canRetry: { _ in true },
                    needsSharperSource: { _ in ram.width < sharp.width },
                    provideImage: { _ in
                        let image = ram
                        ram = sharp  // Publish the sharper decode after this frame has sampled RAM.
                        return image
                    }
                ).pendingVisibleQualityUpgrade
            }
            try #require(drawArrival(), "A decode arriving during upload selection must get another frame")
            #expect(!drawArrival())
            #expect(!grid.cache.residentTextureNeedsMeaningfulUpgrade(uid))
            return
        }

        if diskState == "missing" || diskState == "failed" {
            try FileManager.default.removeItem(at: cache.diskURL(for: uid))
        } else if diskState == "damaged" {
            try Data([0]).write(to: cache.diskURL(for: uid), options: .atomic)
            try #require(cache.hasUsableDiskData(uid), "The old validation is still memoized")
        } else if diskState == "invalid" {
            cache.storeToDisk(Data([0]), for: uid)
        }
        let readsBeforeUpgrade = diagnostics.counter("thumb.ramDecodeMiss")

        func draw(pixels: Int = 256, showing: Bool = true, allowUpgrade: Bool = true) -> Bool {
            grid.streamTextures(
                visibleUIDs: showing ? [uid] : [], overscanUIDs: [], allowUpgrade: allowUpgrade, uploadPixels: pixels)
        }

        func drawUntilReady() async throws {
            while draw() {
                try Task.checkCancellation()
                await Task.yield()
            }
        }

        #expect(draw(), "The larger tile keeps drawing while the sharper preview is pending")
        if diskState != "cached" && diskState != "invalid" {
            try #require(await source.flushSettledDemand(at: .infinity) == 1, "The undersized RAM image needs a source")
        }
        if diskState == "damaged" {
            for _ in 0..<4 {
                #expect(draw())
                #expect(await source.flushSettledDemand(at: .infinity) == nil)
            }
            #expect(feed.memoryCGImage(for: uid)?.width == 96)
            clock.advance(30)
            #expect(!feed.feedCore.hasRecentVisibleDemand(within: 25))
        }
        releaseDownload.finish()

        // Run only the frames that report pending quality work.
        try await drawUntilReady()
        #expect(diagnostics.counter("thumb.ramDecodeMiss") - readsBeforeUpgrade <= 2)
        if diskState == "failed" || diskState == "invalid" {
            #expect(grid.cache.isResident(uid))
            #expect(grid.cache.residentTextureNeedsMeaningfulUpgrade(uid), "A failed source leaves the soft preview")
            #expect(source.canRetryThumbnail(for: uid), "A failed quality upgrade is not a thumbnail refusal")
            if diskState == "failed" {
                #expect(!draw(showing: false, allowUpgrade: false))
                #expect(!draw(allowUpgrade: false))
                try #require(draw(), "Returning after scrolling may try the same size again")
                try #require(await source.flushSettledDemand(at: .infinity) == 1)
                try await drawUntilReady()
                #expect(!grid.cache.residentTextureNeedsMeaningfulUpgrade(uid))
            } else {
                #expect(draw(pixels: 320), "A different visible size may try the source again")
            }
        } else {
            #expect(!grid.cache.residentTextureNeedsMeaningfulUpgrade(uid))
        }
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
