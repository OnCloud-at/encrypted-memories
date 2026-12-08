import CoreGraphics
import Foundation
import GridCore
import Metal
import MetalGridTextureAppKitAdapter
import MetalGridTextureCore
import MetalGridTextureUIKitAdapter
import MetalRenderingCore
import PhotosCore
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
        let renderer = try #require(MetalGridRenderer(device: device))
        #expect(renderer.hasAuxiliaryPipelines)
    }
}
