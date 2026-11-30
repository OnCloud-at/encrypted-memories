#if os(macOS)
    import AVFoundation
    import AppKit
    import SwiftUI
    import Testing

    @testable import MemoriesFeature

    /// A card's video fills the card like its photo: aspect fill, in the card's own square, so nothing moves when the
    /// card starts to play. The player layer applies a rotated track's transform itself.
    @MainActor
    @Suite struct OnThisDayCardVideoTests {
        @Test func theVideoFillsTheSquareCardWithoutLetterboxing() throws {
            #expect(OnThisDayCardMedia.videoGravity == .resizeAspectFill)
            let host = NSHostingView(rootView: OnThisDayCardVideo(player: AVPlayer(), side: 148))
            host.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
            host.layoutSubtreeIfNeeded()

            let layerView = try #require(Self.playerView(in: host))

            #expect(layerView.playerLayer.videoGravity == .resizeAspectFill)
            #expect(layerView.bounds.size == CGSize(width: 148, height: 148))
            #expect(layerView.playerLayer.player != nil)
        }

        private static func playerView(in view: NSView) -> OnThisDayPlayerLayerPlatformView? {
            if let match = view as? OnThisDayPlayerLayerPlatformView { return match }
            for child in view.subviews {
                if let match = playerView(in: child) { return match }
            }
            return nil
        }
    }
#endif
