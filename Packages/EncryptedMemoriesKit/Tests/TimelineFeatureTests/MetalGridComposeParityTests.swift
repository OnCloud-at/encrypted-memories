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

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func twoPhotosThatExchangeShareOneFrameWithoutDistortion() throws {
        let cache = try #require(makeCache())
        let wide = uid("wide")
        let tall = uid("tall")
        let ram: [PhotoUID: CGImage] = [
            wide: try #require(makeImage(width: 64, height: 32)), tall: try #require(makeImage(width: 32, height: 64)),
        ]
        _ = MetalGridFrameComposer.stream(
            cache: cache, visibleIDs: [wide, tall], overscanIDs: [],
            effectiveUploadPixels: 64, allowUpgrade: false, now: 0,
            hasImage: { ram[$0] != nil }, canRetry: { _ in true }, provideImage: { ram[$0] }
        )
        let whole = TileContentDisplayTransition(from: .aspectFitInsideSquare, to: .aspectFitInsideSquare, progress: 0)
        let slot = CGRect(x: 0, y: 0, width: 100, height: 100)
        let quads = MetalGridFrameComposer.buildZoomGroups(
            frame: GridZoomFrame(
                draws: [GridZoomDraw(index: 0, rect: slot, incoming: 1, exchange: 0.5)], content: whole),
            flatUIDs: [wide, tall], cache: cache, cornerRadius: 6, decorations: nil
        ).groups.flatMap(\.quads)
        // Half way between a frame of 100 x 50 and one of 50 x 100: both photos fill 75 x 75, each cropped on its
        // long side only. The old photo is the opaque base, the new one lies over it with its share.
        #expect(quads.map(\.mode) == [.textured, .textured])
        #expect(quads.allSatisfy { $0.rect == CGRect(x: 12.5, y: 12.5, width: 75, height: 75) })
        #expect(quads.map(\.alpha) == [1, 0.5])
        #expect(quads[0].uvMin == SIMD2(0.25, 0) && quads[0].uvMax == SIMD2(0.75, 1))
        #expect(quads[1].uvMin == SIMD2(0, 0.25) && quads[1].uvMax == SIMD2(1, 0.75))

        let transition = TileContentDisplayTransition(from: .squareFillCrop, to: .aspectFitInsideSquare, progress: 0.5)
        func firstPhoto(incoming: Int?) throws -> MetalGridQuad {
            let frame = GridZoomFrame(
                draws: [GridZoomDraw(index: 0, rect: slot, incoming: incoming)], content: transition)
            return try #require(
                MetalGridFrameComposer.buildZoomGroups(
                    frame: frame, flatUIDs: [wide, tall], cache: cache, cornerRadius: 6, decorations: nil
                ).groups.flatMap(\.quads).first)
        }
        let single = try firstPhoto(incoming: nil)
        let exchanging = try firstPhoto(incoming: 1)
        #expect(single.rect == exchanging.rect && single.uvMin == exchanging.uvMin && single.uvMax == exchanging.uvMax)
        #expect(abs(single.uvMin.x - 1.0 / 6) < 1e-6)

        for pair in [[wide, uid("missing")], [uid("missing"), tall]] {
            let frame = GridZoomFrame(
                draws: [GridZoomDraw(index: 0, rect: slot, incoming: 1, exchange: 0.25)], content: whole)
            let mixed = MetalGridFrameComposer.buildZoomGroups(
                frame: frame, flatUIDs: pair, cache: cache, cornerRadius: 6, decorations: nil
            ).groups.flatMap(\.quads)
            #expect(mixed.map(\.mode) == [.thumbnailPlaceholder, .textured])
            #expect(mixed.last?.alpha == (pair.first == wide ? 0.75 : 0.25))
        }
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
        let next = uid("missing-overscan")
        func prepare() -> [PhotoUID] {
            MetalGridFrameComposer.stream(
                cache: cache, visibleIDs: [visible], overscanIDs: [overscan, next],
                effectiveUploadPixels: 64, allowUpgrade: false, now: 200,
                hasImage: { ram[$0] != nil }, canRetry: { _ in true }, provideImage: { ram[$0] }
            ).warm
        }
        #expect(prepare() == [next])
        #expect(cache.isResident(overscan))
        #expect(cache.thumbnailRevealOpacity(for: overscan, now: 200) == 1)
        #expect(!cache.hasActiveThumbnailReveal(in: [overscan], now: 200))

        cache.setResidencyPressureScale(0)
        #expect(!cache.isResident(overscan))
        #expect(prepare().isEmpty)
        #expect(cache.isResident(visible))
        #expect(!cache.isResident(overscan))
        cache.setResidencyPressureScale(1)
        #expect(prepare() == [next])
        #expect(cache.isResident(overscan))
    }
}
