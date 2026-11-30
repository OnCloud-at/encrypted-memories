import AVFoundation
import SwiftUI

/// How a card shows its video: like its photo. The video fills the square card and is cropped around its centre, as the
/// thumbnail is (`scaledToFill`), inside the same card shape, so nothing moves between the still and the playing card.
/// The player layer applies the track's rotation (`preferredTransform`) itself, so portrait and rotated videos fill the
/// card, too. The full viewer keeps the true aspect ratio; this only applies to cards.
enum OnThisDayCardMedia {
    /// Fill the card and crop, never letterbox.
    static let videoGravity: AVLayerVideoGravity = .resizeAspectFill
}

/// The playing video of a card, in the card's size and shape.
struct OnThisDayCardVideo: View {
    let player: AVPlayer
    let side: CGFloat

    var body: some View {
        OnThisDayPlayerLayerView(player: player)
            .frame(width: side, height: side)
            .clipShape(OnThisDayMotion.cardShape)
            .allowsHitTesting(false)
    }
}

#if os(iOS)
    import UIKit

    /// A view whose layer is the player layer.
    final class OnThisDayPlayerLayerPlatformView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer {
            guard let playerLayer = layer as? AVPlayerLayer else {
                preconditionFailure("the layer class is AVPlayerLayer")
            }
            return playerLayer
        }
    }

    struct OnThisDayPlayerLayerView: UIViewRepresentable {
        let player: AVPlayer

        func makeUIView(context: Context) -> OnThisDayPlayerLayerPlatformView {
            let view = OnThisDayPlayerLayerPlatformView()
            view.isUserInteractionEnabled = false
            view.playerLayer.videoGravity = OnThisDayCardMedia.videoGravity
            view.playerLayer.player = player
            return view
        }

        func updateUIView(_ view: OnThisDayPlayerLayerPlatformView, context: Context) {
            if view.playerLayer.player !== player { view.playerLayer.player = player }
        }
    }
#elseif os(macOS)
    import AppKit

    /// A view whose backing layer is the player layer.
    final class OnThisDayPlayerLayerPlatformView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { nil }

        override func makeBackingLayer() -> CALayer { playerLayer }
    }

    struct OnThisDayPlayerLayerView: NSViewRepresentable {
        let player: AVPlayer

        func makeNSView(context: Context) -> OnThisDayPlayerLayerPlatformView {
            let view = OnThisDayPlayerLayerPlatformView()
            view.playerLayer.videoGravity = OnThisDayCardMedia.videoGravity
            view.playerLayer.player = player
            return view
        }

        func updateNSView(_ view: OnThisDayPlayerLayerPlatformView, context: Context) {
            if view.playerLayer.player !== player { view.playerLayer.player = player }
        }
    }
#endif
