import CoreGraphics
import Foundation
import MediaCache
import PhotosCore
import Testing

@testable import TimelineFeature

@Suite("App infrastructure")
struct AppInfrastructureTests {
    @Test func windowFrameStaysOnScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let fallback = CGSize(width: 1080, height: 720)

        // Reachable frame is returned unchanged.
        let onScreen = CGRect(x: 100, y: 100, width: 800, height: 600)
        #expect(WindowFramePolicy.validate(onScreen, screens: [screen], fallbackSize: fallback) == onScreen)

        // A frame on a vanished display is re-centred (keeping its size) onto the primary screen.
        let offScreen = CGRect(x: 6000, y: 6000, width: 800, height: 600)
        let recovered = WindowFramePolicy.validate(offScreen, screens: [screen], fallbackSize: fallback)
        #expect(recovered.size == offScreen.size)
        #expect(WindowFramePolicy.isSufficientlyVisible(recovered, on: [screen]))

        // No screens to fallback size at origin (headless/test).
        let headless = WindowFramePolicy.validate(.zero, screens: [], fallbackSize: fallback)
        #expect(headless.size == fallback)

        // Empty saved frame with screens to centred fallback size, on screen.
        let firstRun = WindowFramePolicy.validate(.zero, screens: [screen], fallbackSize: fallback)
        #expect(firstRun.size == fallback)
        #expect(WindowFramePolicy.isSufficientlyVisible(firstRun, on: [screen]))
    }

    @Test func videoLogFieldsContract() {
        let fields = videoViewerLogFields(
            state: .buffering(0.5),
            localURLExists: true,
            assetPlayable: false,
            playerItemStatus: 0,
            error: nil
        )
        #expect(fields["uid"] == nil, "the diagnostic never carries the identifier of a photo")
        #expect(fields["state"] == "buffering")
        #expect(fields["progress"] == "0.50")
        #expect(fields["localURLExists"] == "true")
        #expect(fields["assetPlayable"] == "false")
        #expect(fields["playerItemStatus"] == "0")
        #expect(fields["error"] == "none")
    }

    //
    // The timeline query-plan guard lives with `TimelineMetadataStore` in PhotosCoreTests.
    // It checks the store schema and load statement directly.
}
