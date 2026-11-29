import DesignSystemCore
import GridCore
import MediaFeedCore
import PhotosCore
import SwiftUI
import TimelineCore

/// The On This Day area as the library hosts place it: below the top bar, on the library background, at most
/// `OnThisDayMotion.areaMaxHeightFraction` of the library's height, with its own vertical scrolling when its content
/// is taller. Place it as a top-aligned overlay over the library grid; it keeps its height in `placement`, so the grid
/// moves its rows down by it, and "Show in Library" asks the grid behind `gridProxy` for the photo. Without library
/// data it takes no space at all.
public struct OnThisDayLibraryArea: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The app lock or the privacy cover hides the library.
    @Environment(\.protectedContentIsCovered) private var isProtectedCoverShown
    private let model: OnThisDayModel
    private let isShown: Bool
    private let isCoveredByPresentation: Bool
    private let insets: EdgeInsets
    private let thumbnails: ThumbnailFeedCore
    private let streamer: (any VideoStreamProvider)?
    private let placement: OnThisDayLibraryPlacement
    private let gridProxy: GridProxy<PhotoUID>
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void
    /// The area's own height; the visible height is this height up to the cap.
    @State private var contentHeight: CGFloat = 0
    /// The height of the library that the overlay covers.
    @State private var libraryHeight: CGFloat = 0

    /// - Parameters:
    ///   - isShown: whether the host shows the area now (`OnThisDayHostState.allowsArea` and the model is open).
    ///   - isCoveredByPresentation: something the host presents covers the library: the viewer from any path, a
    ///     sheet or Settings. Together with the app lock it is the one input that stops inline playback.
    ///   - insets: the space of the host's bars and sidebar that the overlay covers.
    public init(
        model: OnThisDayModel,
        isShown: Bool,
        isCoveredByPresentation: Bool,
        insets: EdgeInsets = EdgeInsets(),
        thumbnails: ThumbnailFeedCore,
        streamer: (any VideoStreamProvider)?,
        placement: OnThisDayLibraryPlacement,
        gridProxy: GridProxy<PhotoUID>,
        onOpen: @escaping (PhotoItem, [PhotoItem]) -> Void
    ) {
        self.model = model
        self.isShown = isShown
        self.isCoveredByPresentation = isCoveredByPresentation
        self.insets = insets
        self.thumbnails = thumbnails
        self.streamer = streamer
        self.placement = placement
        self.gridProxy = gridProxy
        self.onOpen = onOpen
    }

    public var body: some View {
        // No reader view covers the library: the frame only measures it, so touches and VoiceOver reach the library
        // and the bars everywhere outside the area.
        let showsArea = isShown && model.content != .unavailable
        VStack(spacing: 0) {
            if showsArea {
                let available = max(0, libraryHeight - insets.top - insets.bottom)
                capped(maxHeight: available * OnThisDayMotion.areaMaxHeightFraction)
                    .padding(.top, OnThisDayMotion.areaTopPadding)
                    .background(ProtonColor.backgroundNorm)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        // Every way the area opens or closes moves it with the rows below: the calendar control, a link, selection
        // mode, a filter, the overview and Show in Library. The grid moves its rows over the same time and curve.
        .animation(OnThisDayMotion.areaAnimation(reduceMotion: reduceMotion), value: showsArea)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            placement.areaHeight = $0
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
        // A new model, for example of another account, takes the current state at once.
        .onChange(of: coverInput, initial: true) { _, input in
            input.model.setLibraryCovered(input.covered)
        }
    }

    private var coverInput: CoverInput {
        CoverInput(model: model, covered: isCoveredByPresentation || isProtectedCoverShown)
    }

    /// The area at its own height up to the cap; above the cap it scrolls vertically. One area instance in every
    /// case, so its playback and card state never move between two views.
    private func capped(maxHeight: CGFloat) -> some View {
        let cardLimit = min(
            OnThisDayMotion.cardSideLimit,
            max(OnThisDayMotion.cardSideFloor, maxHeight * OnThisDayMotion.cardShareOfArea))
        return ScrollView(.vertical) {
            area.environment(\.onThisDayCardLimit, cardLimit)
                .environment(\.onThisDayAreaScrolls, contentHeight > maxHeight)
                .onGeometryChange(for: CGFloat.self) {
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
            model: model, thumbnails: thumbnails, streamer: streamer,
            gridHoldsItem: { [gridProxy] in gridProxy.containsItem?($0) ?? false },
            onOpen: onOpen,
            onReveal: { [placement, gridProxy] in placement.reveal($0, in: gridProxy) })
    }
}

/// What covers the library, for the model that shows the area now.
private struct CoverInput: Equatable {
    let model: OnThisDayModel
    let covered: Bool

    static func == (lhs: CoverInput, rhs: CoverInput) -> Bool {
        lhs.model === rhs.model && lhs.covered == rhs.covered
    }
}
