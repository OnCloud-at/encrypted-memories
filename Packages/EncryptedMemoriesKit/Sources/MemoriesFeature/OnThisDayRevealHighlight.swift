import GridCore
import PhotosCore
import SwiftUI

/// Briefly marks the photo that "Show in Library" revealed. The host asks its grid to centre the photo by identity,
/// then this view draws a fading ring at the tile's frame. Without a visible tile, nothing is drawn and the library
/// keeps the place it jumped to.
@MainActor
@Observable
public final class OnThisDayRevealHighlight {
    public private(set) var frame: CGRect?
    @ObservationIgnored private var hiding: Task<Void, Never>?

    public init() {}

    /// Centres `uid` in the grid behind `proxy` and marks its tile. `space` converts the window frame into the
    /// coordinate space of the overlay that draws the ring.
    public func reveal(_ uid: PhotoUID, in proxy: GridProxy<PhotoUID>, space: @escaping (CGRect) -> CGRect?) {
        hiding?.cancel()
        frame = nil
        proxy.scrollToItem?(uid)
        hiding = Task { [weak self] in
            try? await Task.sleep(for: OnThisDayMotion.revealHighlightDelay)
            guard !Task.isCancelled, let self, let window = proxy.windowFrameForItem?(uid) else { return }
            self.frame = space(window)
            try? await Task.sleep(for: OnThisDayMotion.revealHighlightDuration)
            guard !Task.isCancelled else { return }
            self.frame = nil
        }
    }

    public func clear() {
        hiding?.cancel()
        frame = nil
    }
}

/// Draws the ring of an `OnThisDayRevealHighlight`. Place it as an overlay over the grid in the same coordinate
/// space that the highlight's `space` function converts into.
public struct OnThisDayRevealHighlightView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let highlight: OnThisDayRevealHighlight

    public init(highlight: OnThisDayRevealHighlight) {
        self.highlight = highlight
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            if let frame = highlight.frame {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(.tint, lineWidth: OnThisDayMotion.revealHighlightLineWidth)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.08)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: highlight.frame)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
