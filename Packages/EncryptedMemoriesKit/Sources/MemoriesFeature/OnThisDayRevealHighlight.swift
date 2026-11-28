import GridCore
import PhotosCore
import SwiftUI

/// What the library hosts keep for On This Day beside the grid: the height the open area takes above the first row,
/// the photo that "Show in Library" asks the grid to centre, and its brief mark. iPhone, iPad and Mac use it the same
/// way, so no host repeats this state.
@MainActor
@Observable
public final class OnThisDayLibraryPlacement {
    /// The height the area reports; the grid moves its rows down by it while the area shows.
    public internal(set) var areaHeight: CGFloat = 0
    /// The photo the grid centres by identity; a new signal asks again for the same photo.
    public private(set) var revealUID: PhotoUID?
    public private(set) var revealSignal = 0
    public let highlight = OnThisDayRevealHighlight()

    public init() {}

    /// The space above the grid's first row: the area's height while it shows, otherwise none.
    public func gridTopAccessoryHeight(isShown: Bool) -> CGFloat { isShown ? areaHeight : 0 }

    /// The area has closed. The grid jumps to the photo in the same update that removes the area's space, and the
    /// photo is marked briefly.
    func reveal(_ uid: PhotoUID, in proxy: GridProxy<PhotoUID>) {
        revealUID = uid
        revealSignal &+= 1
        highlight.mark(uid, in: proxy)
    }
}

/// Briefly marks the photo that "Show in Library" revealed. The host makes its grid centre the photo by identity,
/// then this view draws a fading ring at the tile's frame. The ring follows the tile while the library scrolls,
/// resizes or rotates, and ends early once the tile leaves the screen. Without a visible tile, nothing is drawn and
/// the library keeps the place it jumped to.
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
            let clock = ContinuousClock()
            let end = clock.now.advanced(by: OnThisDayMotion.revealHighlightDuration)
            while !Task.isCancelled, clock.now < end {
                guard let self else { return }
                guard let tile = proxy.windowFrameForItem?(uid) else { break }
                if self.frame != tile { self.frame = tile }
                try? await Task.sleep(for: OnThisDayMotion.revealHighlightFollowInterval)
            }
            guard !Task.isCancelled else { return }
            self?.frame = nil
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
        // Only the ring's appearance animates; while it follows the tile it moves with every frame.
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: highlight.frame != nil)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
