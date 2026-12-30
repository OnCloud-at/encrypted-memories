import CoreGraphics
import Foundation
import GridCore
import Metal
import MetalGridTextureAppKitAdapter
import MetalGridTextureCore
import MetalGridTextureUIKitAdapter
import MetalRenderingCore
import PhotosCore
import QuartzCore
import Testing

@testable import TimelineFeature

private func uid(_ s: String) -> PhotoUID { PhotoUID(volumeID: "v", nodeID: s) }

@Suite struct MetalGridUploadDedupTests {
    @Test func sameUIDNotUploadedTwiceConcurrently() {
        var lru = GridTextureResidencyPolicy<PhotoUID>(capacity: 10, costCapacity: .max, uploadBudgetPerFrame: 10)
        let (a, b, c) = (uid("a"), uid("b"), uid("c"))
        lru.beginFrame(pinned: [])
        #expect(lru.selectUploads(wanted: [a, b]) == [a, b])  // a,b now in flight
        #expect(lru.selectUploads(wanted: [a, b, c]) == [c])  // a,b deduped to only c
        lru.completeUpload(a, cost: 1)
        #expect(lru.selectUploads(wanted: [a, b, c]) == [])  // a resident, b & c in flight to none
    }
}

@Suite struct MetalGridRendererSmokeTests {
    /// Catches MSL compile failures (e.g. reserved-keyword collisions) that otherwise only surface as the
    /// "Metal unavailable" fallback at runtime. Skipped on hosts with no Metal device.
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func rendererBuildsAndShaderCompiles() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        _ = try #require(MetalGridRenderer(device: device))
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @MainActor func failedGrowthKeepsTheLastFrameAndTheSmallerBuffers() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        var available = true
        let renderer = try #require(
            MetalGridRenderer(device: device) { bytes in
                available ? device.makeBuffer(length: bytes, options: .storageModeShared) : nil
            })
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 16, height: 16, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        let surface = try #require(device.makeTexture(descriptor: descriptor))
        let image = try #require(device.makeTexture(descriptor: descriptor))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = surface
        let drawable = TestDrawable(texture: surface)
        let target = MetalGridDrawableTarget(
            drawable: drawable, renderPassDescriptor: pass, presentsWithTransaction: true)
        let size = CGSize(width: 16, height: 16)
        let quad = MetalGridQuad(rect: CGRect(origin: .zero, size: size), radius: 0)
        func draw(_ count: Int) -> Bool {
            let group = MetalGridRenderGroup(source: .sharedTexture(image), quads: Array(repeating: quad, count: count))
            return renderer.render(to: target, viewportSize: size, groups: [group])
        }
        for _ in 0..<3 { try #require(draw(1)) }
        available = false
        drawable.presented = false
        #expect(!draw(32))
        #expect(!drawable.presented)
        for _ in 0..<3 { #expect(draw(1)) }
        #expect(draw(0))
    }

    private final class TestDrawable: NSObject, CAMetalDrawable {
        let texture: MTLTexture
        let layer = CAMetalLayer()
        var presented = false
        init(texture: MTLTexture) { self.texture = texture }
        func present() { presented = true }
        func present(at presentationTime: CFTimeInterval) { present() }
        func present(afterMinimumDuration duration: CFTimeInterval) { present() }
        func addPresentedHandler(_ block: @escaping MTLDrawablePresentedHandler) {}
        var presentedTime: CFTimeInterval { 0 }
        var drawableID: Int { 0 }
    }
}
