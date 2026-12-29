import CoreGraphics
import GridCore
import Metal
import MetalGridComposeCore
import MetalGridTextureAppKitAdapter
import MetalGridTextureCore
import MetalRenderingCore
import PhotosCore
import Testing

@Suite @MainActor struct MetalGridKnownTilePlaceholderCompositionTests {
    private func cache(maxResidentBytes: Int = 1_000_000, maxUploads: Int = 8) throws -> MetalGridTextureCache<PhotoUID>
    {
        let device = try #require(MTLCreateSystemDefaultDevice())
        return try #require(
            MetalGridTextureCache(
                device: device,
                budget: GridTextureBudget(
                    maxUploadsPerFrame: maxUploads, maxUploadBytesPerFrame: 1_000_000,
                    maxCachedTextures: 8, maxResidentBytes: maxResidentBytes, overscanFraction: 1
                ),
                maxTexturePixels: 64, glyphRasterizer: AppKitMetalGridGlyphRasterizer()))
    }

    private func slot(_ index: Int, side: CGFloat) -> GridRenderSlot {
        GridRenderSlot(index: index, column: 0, row: index, rect: CGRect(x: 0, y: 0, width: side, height: side))
    }

    @Test func knownMissingTilesUseTheirOwnGeometryAndNoUnknownTilesAreInvented() throws {
        let cache = try cache()
        let id = PhotoUID(volumeID: "v", nodeID: "photo")
        let result = MetalGridFrameComposer.buildGroups(
            slots: [slot(0, side: 48), slot(1, side: 200)], flatUIDs: [id], cache: cache,
            displayMode: .squareFillCrop, cornerRadius: GridVisualConstants.thumbnailCornerRadius,
            decorations: nil, now: 1)
        let placeholders = result.groups.flatMap(\.quads).filter { $0.mode == .thumbnailPlaceholder }
        #expect(result.realCount == 0)
        #expect(placeholders.count == 1)
        let tile = try #require(placeholders.first)
        #expect(tile.rect == CGRect(x: 0, y: 0, width: 48, height: 48))
        #expect(tile.radius == 0)

        let large = MetalGridFrameComposer.buildGroups(
            slots: [slot(0, side: 200)], flatUIDs: [id], cache: cache,
            displayMode: .squareFillCrop, cornerRadius: GridVisualConstants.thumbnailCornerRadius, decorations: nil)
        let largeTile = try #require(large.groups.flatMap(\.quads).first { $0.mode == .thumbnailPlaceholder })
        #expect(largeTile.radius == 6)
    }

    @Test func lightMovesAndReduceMotionIsStatic() throws {
        let cache = try cache()
        let id = PhotoUID(volumeID: "v", nodeID: "photo")
        func light(_ time: Double, reduceMotion: Bool) throws -> Float {
            var pulse = MetalGridPlaceholderPulse(reduceMotion: reduceMotion)
            pulse.update(loadingCount: 1, now: 0)
            let result = MetalGridFrameComposer.buildGroups(
                slots: [slot(0, side: 100)], flatUIDs: [id], cache: cache,
                displayMode: .squareFillCrop, cornerRadius: 11, decorations: nil,
                now: time, placeholderPulse: pulse)
            return try #require(result.groups.flatMap(\.quads).first { $0.mode == .thumbnailPlaceholder }).borderWidth
        }
        #expect(try light(0.25, reduceMotion: false) < light(1, reduceMotion: false))
        #expect(try light(0.25, reduceMotion: true) == light(1, reduceMotion: true))
    }

    @Test func realThumbnailReplacesThePlaceholder() throws {
        let cache = try cache()
        let id = PhotoUID(volumeID: "v", nodeID: "photo")
        var pulse = MetalGridPlaceholderPulse(reduceMotion: true)
        func draw(
            _ mode: TileContentDisplayMode, favorite: Bool = false
        ) throws -> (
            tile: MetalGridQuad, mark: MetalGridQuad, realCount: Int
        ) {
            let result = MetalGridFrameComposer.buildGroups(
                slots: [slot(0, side: 100)], flatUIDs: [id], cache: cache,
                displayMode: mode, cornerRadius: 11,
                decorations: MetalGridDecorations(
                    accent: MetalGridAccent(.white), selectionMode: !favorite, selected: [],
                    favorites: favorite ? [id] : [],
                    overlay: { _ in .empty }),
                placeholderPulse: pulse)
            let quads = result.groups.flatMap(\.quads)
            try #require(quads.count == 2)
            return (quads[0], quads[1], result.realCount)
        }
        pulse.setAppearance(dark: false, highContrast: false)
        let missing = try draw(.squareFillCrop)
        #expect(missing.tile.mode == .thumbnailPlaceholder)
        #expect(missing.mark.color.x < missing.tile.color.y)
        pulse.setAppearance(dark: false, highContrast: true)
        let contrasted = try draw(.squareFillCrop)
        #expect(contrasted.tile.color.z < missing.tile.color.z)
        let context = try #require(
            CGContext(
                data: nil, width: 2, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        cache.beginFrame(pinned: [id])
        cache.uploadVisible(wanted: [id]) { _ in image }
        let photo = try draw(.squareFillCrop)
        #expect(photo.realCount == 1)
        #expect(photo.tile.mode == .textured)
        #expect(photo.mark.mode == .textured)
        #expect(photo.mark.color == SIMD4(repeating: 1))
        let narrow = try draw(.aspectFitInsideSquare)
        #expect(!narrow.tile.rect.contains(narrow.mark.rect))
        #expect(narrow.mark.color.x < photo.mark.color.x)
        let croppedFavorite = try draw(.squareFillCrop, favorite: true)
        let narrowFavorite = try draw(.aspectFitInsideSquare, favorite: true)
        #expect(croppedFavorite.mark.color == SIMD4(repeating: 1))
        #expect(narrowFavorite.mark.color == narrow.mark.color)
        pulse.setAppearance(dark: true, highContrast: true)
        #expect(try draw(.aspectFitInsideSquare).mark.color == photo.mark.color)
    }

    @Test func saturatedCacheCannotKeepAPlaceholderAnimatingForever() throws {
        let cache = try cache(maxResidentBytes: 4)
        let id = PhotoUID(volumeID: "v", nodeID: "saturated")
        let context = try #require(
            CGContext(
                data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        cache.beginFrame(pinned: [id])
        cache.uploadVisible(wanted: [id]) { _ in image }
        #expect(cache.residencySaturatedThisFrame)
        #expect(!cache.isResident(id))
        var pulse = MetalGridPlaceholderPulse()
        pulse.update(visible: [id], now: 0) { !cache.isResident($0) }
        #expect(pulse.isAnimating)
        pulse.update(visible: [id], now: 5) { !cache.isResident($0) }
        #expect(!pulse.isAnimating)
        pulse.update(visible: [id], now: 50) { !cache.isResident($0) }
        #expect(!pulse.isAnimating)
    }
}
