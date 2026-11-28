import GridCore
import PhotosCore
import SwiftUI

/// Briefly marks the photo that "Show in Library" revealed. The host makes its grid centre the photo by identity,
/// then this view draws a fading ring at the tile's frame. Without a visible tile, nothing is drawn and the library
/// keeps the place it jumped to.
@MainActor
@Observable
public final class OnThisDayRevealHighlight {
    /// The tile's frame in window coordinates (top-left origin) while the mark shows.
    public private(set) var frame: CGRect?
    @ObservationIgnored private var hiding: Task<Void, Never>?

    public init() {}

    /// Marks the tile of `uid` in the grid behind `proxy` once the grid has drawn the jump to it.
    public func mark(_ uid: PhotoUID, in proxy: GridProxy<PhotoUID>) {
        hiding?.cancel()
        frame = nil
        hiding = Task { [weak self] in
            try? await Task.sleep(for: OnThisDayMotion.revealHighlightDelay)
            guard !Task.isCancelled, let self, let window = proxy.windowFrameForItem?(uid) else { return }
            self.frame = window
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

/// Draws the ring of an `OnThisDayRevealHighlight` over the grid. It converts the tile's window frame into its own
/// coordinates, so the host can place it anywhere above the grid.
public struct OnThisDayRevealHighlightView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let highlight: OnThisDayRevealHighlight

    public init(highlight: OnThisDayRevealHighlight) {
        self.highlight = highlight
    }

    @State private var origin: CGPoint = .zero

    public var body: some View {
        // Only the ring is a view; the frame measures where the overlay sits in the window.
        ZStack(alignment: .topLeading) {
            if let frame = highlight.frame {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(.tint, lineWidth: OnThisDayMotion.revealHighlightLineWidth)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX - origin.x, y: frame.minY - origin.y)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.08)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGPoint.self) {
            $0.frame(in: .global).origin
        } action: {
            origin = $0
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: highlight.frame)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
