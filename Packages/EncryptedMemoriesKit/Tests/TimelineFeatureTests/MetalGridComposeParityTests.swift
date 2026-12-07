import CoreGraphics
import GridCore
import Metal
import MetalGridComposeCore
import MetalGridTextureAppKitAdapter
import MetalGridTextureCore
import MetalRenderingCore
import PhotosCore
import Testing

/// Contract for the universal `MetalGridFrameComposer` that macOS (`MetalGridCoordinator`) and iOS
/// (`UIKitTimelineGridHost`) both delegate to. Locks the settled-frame sequence they share
/// duplicated per host: visible/overscan classification, viewport draw filtering, the streaming window +
/// pin + upload + warm selection, and the resident/placeholder + decoration render-group assembly.
@Suite @MainActor struct MetalGridComposeParityTests {
    private func uid(_ s: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: s) }

    private func slot(_ index: Int, y: CGFloat, side: CGFloat = 100) -> GridRenderSlot {
        GridRenderSlot(index: index, column: 0, row: index, rect: CGRect(x: 0, y: y, width: side, height: side))
    }

    private func makeImage(side: Int = 64) -> CGImage? {
        makeImage(width: side, height: side)
    }

    private func makeImage(width: Int, height: Int) -> CGImage? {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        ctx?.setFillColor(CGColor(red: 0.5, green: 0.4, blue: 0.3, alpha: 1))
        ctx?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx?.makeImage()
    }

    private func makeCache(maxResidentBytes: Int = 256_000_000) -> MetalGridTextureCache<PhotoUID>? {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }  // no GPU (CI) to skip
        return MetalGridTextureCache(
            device: device,
            budget: GridTextureBudget(
                maxUploadsPerFrame: 64, maxUploadBytesPerFrame: 64_000_000,
                maxCachedTextures: 4096, maxResidentBytes: maxResidentBytes, overscanFraction: 1.0
            ),
            maxTexturePixels: 64,
            glyphRasterizer: AppKitMetalGridGlyphRasterizer()
        )
    }

    @Test func classifyVisibilityIgnoresOutOfRangeSlotIndices() {
        let flat = [uid("0")]
        let slots = [slot(0, y: 10), slot(5, y: 10)]  // index 5 has no UID
        let out = MetalGridFrameComposer.classifyVisibility(
            slots: slots, flatUIDs: flat, viewportSize: CGSize(width: 320, height: 480))
        #expect(out.visible == [uid("0")])
        #expect(out.overscan.isEmpty)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func streamUploadsRamReadyVisibleTilesAndWarmsMissingRetryable() throws {
        let cache = try #require(makeCache())
        let image = try #require(makeImage())
        let a = uid("a")
        let b = uid("b")
        let c = uid("c")
        // a,b are RAM-ready; c is missing but retryable, so it must be warmed, not uploaded.
        let ram: [PhotoUID: CGImage] = [a: image, b: image]
        let result = MetalGridFrameComposer.stream(
            cache: cache, visibleIDs: [a, b, c], overscanIDs: [],
            effectiveUploadPixels: 64, allowUpgrade: false,
            hasImage: { ram[$0] != nil }, canRetry: { _ in true }, provideImage: { ram[$0] }
        )
        #expect(cache.isResident(a))
        #expect(cache.isResident(b))
        #expect(!cache.isResident(c))
        #expect(result.warm == [c])
        #expect(!result.pendingVisibleQualityUpgrade)
        #expect(cache.pinnedCount == 3)  // window pinned all three visible under the ample budget
        #expect(cache.effectiveMaxTexturePixels == 64)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func visiblePlaceholderReplacementFadesButPreparedOverscanDoesNot() throws {
        let cache = try #require(makeCache())
        let image = try #require(makeImage())
        let visible = uid("visible-reveal")
        let overscan = uid("prepared-overscan")
        let ram: [PhotoUID: CGImage] = [visible: image, overscan: image]
        let startedAt = 100.0

        _ = MetalGridFrameComposer.stream(
            cache: cache, visibleIDs: [visible], overscanIDs: [overscan],
            effectiveUploadPixels: 64, allowUpgrade: false, now: startedAt,
            hasImage: { ram[$0] != nil }, canRetry: { _ in true }, provideImage: { ram[$0] }
        )

        let start = MetalGridFrameComposer.buildGroups(
            slots: [slot(0, y: 0)], flatUIDs: [visible], cache: cache,
            displayMode: .squareFillCrop, cornerRadius: 11, decorations: nil, now: startedAt
        )
        let startImage = try #require(start.groups.flatMap(\.quads).first { $0.mode == .textured })
        #expect(startImage.alpha == 0)
        #expect(start.groups.flatMap(\.quads).contains { $0.mode == .thumbnailPlaceholder })
        #expect(cache.hasActiveThumbnailReveal(in: [visible], now: startedAt))

        let halfwayAt = startedAt + GridThumbnailRevealPolicy.duration * 0.5
        let halfway = MetalGridFrameComposer.buildGroups(
            slots: [slot(0, y: 0)], flatUIDs: [visible], cache: cache,
            displayMode: .squareFillCrop, cornerRadius: 11, decorations: nil, now: halfwayAt
        )
        let halfwayAlpha = try #require(halfway.groups.flatMap(\.quads).first { $0.mode == .textured }).alpha
        #expect(halfwayAlpha > 0.5 && halfwayAlpha < 1)

        let settledAt = startedAt + GridThumbnailRevealPolicy.duration
        let settled = MetalGridFrameComposer.buildGroups(
            slots: [slot(0, y: 0)], flatUIDs: [visible], cache: cache,
            displayMode: .squareFillCrop, cornerRadius: 11, decorations: nil, now: settledAt
        )
        #expect(settled.groups[0].quads[0].alpha == 1)
        #expect(!cache.hasActiveThumbnailReveal(in: [visible], now: settledAt))

        // The first pass intentionally prioritizes missing visible media. A following pass may upload the
        // prepared overscan tile, but it must remain immediately opaque when it later enters the viewport.
        _ = MetalGridFrameComposer.stream(
            cache: cache, visibleIDs: [visible], overscanIDs: [overscan],
            effectiveUploadPixels: 64, allowUpgrade: false, now: 200,
            hasImage: { ram[$0] != nil }, canRetry: { _ in true }, provideImage: { ram[$0] }
        )
        #expect(cache.isResident(overscan))
        #expect(cache.thumbnailRevealOpacity(for: overscan, now: 200) == 1)
        #expect(!cache.hasActiveThumbnailReveal(in: [overscan], now: 200))
    }
}
