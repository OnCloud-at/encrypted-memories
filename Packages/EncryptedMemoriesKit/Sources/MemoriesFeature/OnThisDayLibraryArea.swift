import DesignSystemCore
import MediaFeedCore
import PhotosCore
import SwiftUI
import TimelineCore

/// The On This Day area as the library hosts place it: below the top bar, on the library background, at most
/// `OnThisDayMotion.areaMaxHeightFraction` of the library's height, with its own vertical scrolling when its content
/// is taller. Place it as a top-aligned overlay over the library grid; it reports its height so the grid moves its
/// rows down by it. Without library data it takes no space at all.
public struct OnThisDayLibraryArea: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let model: OnThisDayModel
    private let isShown: Bool
    private let insets: EdgeInsets
    private let thumbnails: ThumbnailFeedCore
    private let streamer: (any VideoStreamProvider)?
    private let gridHoldsItem: (PhotoUID) -> Bool
    private let onHeightChange: (CGFloat) -> Void
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void
    private let onReveal: (PhotoUID) -> Void
    /// The area's own height; the visible height is this height up to the cap.
    @State private var contentHeight: CGFloat = 0
    /// The height of the library that the overlay covers.
    @State private var libraryHeight: CGFloat = 0

    /// - Parameters:
    ///   - isShown: whether the host shows the area now (`OnThisDayHostState.allowsArea` and the model is open).
    ///   - insets: the space of the host's bars and sidebar that the overlay covers.
    ///   - onHeightChange: the height the area takes, zero when it is not shown.
    public init(
        model: OnThisDayModel,
        isShown: Bool,
        insets: EdgeInsets = EdgeInsets(),
        thumbnails: ThumbnailFeedCore,
        streamer: (any VideoStreamProvider)?,
        gridHoldsItem: @escaping (PhotoUID) -> Bool,
        onHeightChange: @escaping (CGFloat) -> Void,
        onOpen: @escaping (PhotoItem, [PhotoItem]) -> Void,
        onReveal: @escaping (PhotoUID) -> Void
    ) {
        self.model = model
        self.isShown = isShown
        self.insets = insets
        self.thumbnails = thumbnails
        self.streamer = streamer
        self.gridHoldsItem = gridHoldsItem
        self.onHeightChange = onHeightChange
        self.onOpen = onOpen
        self.onReveal = onReveal
    }

    public var body: some View {
        // No reader view covers the library: the frame only measures it, so touches and VoiceOver reach the library
        // and the bars everywhere outside the area.
        VStack(spacing: 0) {
            if isShown, model.content != .unavailable {
                let available = max(0, libraryHeight - insets.top - insets.bottom)
                capped(maxHeight: available * OnThisDayMotion.areaMaxHeightFraction)
                    .padding(.top, OnThisDayMotion.areaTopPadding)
                    .background(ProtonColor.backgroundNorm)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            onHeightChange($0)
        }
        .padding(.top, insets.top)
        .padding(.leading, insets.leading)
        .padding(.trailing, insets.trailing)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            libraryHeight = $0
        }
    }

    /// The area at its own height up to the cap; above the cap it scrolls vertically. One area instance in every
    /// case, so its playback and card state never move between two views.
    private func capped(maxHeight: CGFloat) -> some View {
        let cardLimit = min(
            OnThisDayMotion.cardSideLimit,
            max(OnThisDayMotion.cardSideFloor, maxHeight * OnThisDayMotion.cardShareOfArea))
        return ScrollView(.vertical) {
            area.environment(\.onThisDayCardLimit, cardLimit).onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                contentHeight = $0
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(contentHeight > maxHeight ? .automatic : .hidden)
        .frame(height: min(contentHeight, maxHeight))
    }

    private var area: some View {
        OnThisDayArea(
            model: model, thumbnails: thumbnails, streamer: streamer, gridHoldsItem: gridHoldsItem,
            onOpen: onOpen, onReveal: onReveal)
    }
}
