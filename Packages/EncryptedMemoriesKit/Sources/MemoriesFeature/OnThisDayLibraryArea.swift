import DesignSystemCore
import GridCore
import MediaFeedCore
import PhotosCore
import SwiftUI
import TimelineCore

/// The On This Day area as the library hosts place it: below the top bar, across the library's whole width, with its
/// year row starting beside a sidebar (`OnThisDayAreaFrame`), on the library's surface, at most
/// `OnThisDayMotion.areaMaxHeightFraction` of the library's height, with its own vertical scrolling when its content is
/// taller. Place it as a top-aligned overlay over the library grid, with no insets of its own: it reads the bars and
/// the sidebar from the library's safe area. It keeps its height in `placement`, so the grid moves its rows down by it,
/// and "Show in Library" asks the grid behind `gridProxy` for the photo. Without library data it takes no space at all.
public struct OnThisDayLibraryArea: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    /// The app lock or the privacy cover hides the library.
    @Environment(\.protectedContentIsCovered) private var isProtectedCoverShown
    private let model: OnThisDayModel
    private let isShown: Bool
    private let cover: OnThisDayLibraryCover
    private let thumbnails: ThumbnailFeedCore
    private let streamer: (any VideoStreamProvider)?
    private let placement: OnThisDayLibraryPlacement
    private let gridProxy: GridProxy<PhotoUID>
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void
    private let onShare: OnThisDayCardShare?
    private let onHaptic: (OnThisDayHaptic) -> Void
    private let onHidden: (UndoNoticeContent) -> Void
    /// The area's own height; the visible height is this height up to the cap.
    @State private var contentHeight: CGFloat = 0
    /// Where the area sits in the library that the overlay covers; nil until the library is measured.
    @State private var frame: OnThisDayAreaFrame?
    /// The context menu of one of the area's cards shows.
    @State private var cardMenuCover = OnThisDayCardMenuCover()

    /// - Parameters:
    ///   - isShown: whether the host shows the area now (`OnThisDayHostState.allowsArea` and the model is open).
    ///   - cover: what covers the library on this host. Together with the app lock and the privacy cover it is the one
    ///     input that stops inline playback.
    ///   - onHidden: shows the undo notice of a memory that a person just hid, in the host's undo notice.
    public init(
        model: OnThisDayModel,
        isShown: Bool,
        cover: OnThisDayLibraryCover,
        thumbnails: ThumbnailFeedCore,
        streamer: (any VideoStreamProvider)?,
        placement: OnThisDayLibraryPlacement,
        gridProxy: GridProxy<PhotoUID>,
        onOpen: @escaping (PhotoItem, [PhotoItem]) -> Void,
        onShare: OnThisDayCardShare? = nil,
        onHaptic: @escaping (OnThisDayHaptic) -> Void = { _ in },
        onHidden: @escaping (UndoNoticeContent) -> Void
    ) {
        self.model = model
        self.isShown = isShown
        self.cover = cover
        self.thumbnails = thumbnails
        self.streamer = streamer
        self.placement = placement
        self.gridProxy = gridProxy
        self.onOpen = onOpen
        self.onShare = onShare
        self.onHaptic = onHaptic
        self.onHidden = onHidden
    }

    public var body: some View {
        // No reader view covers the library: the frame only measures it, so touches and VoiceOver reach the library
        // and the bars everywhere outside the area.
        let showsArea = isShown && model.content != .unavailable
        VStack(spacing: 0) {
            if showsArea {
                capped(maxHeight: frame?.maxHeight ?? 0)
                    .padding(.top, OnThisDayMotion.areaTopPadding)
                    .librarySurfaceBackground()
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
        .padding(.top, frame?.top ?? 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // The area spans under a sidebar; `frame` keeps it below the top bar and its year row beside the sidebar.
        .ignoresSafeArea(.container)
        // Read after `ignoresSafeArea`: here the proxy is the unobstructed library with the real safe area of the
        // host's bars and sidebar. Inside it the safe area reads as zero.
        .onGeometryChange(for: OnThisDayAreaFrame.self) {
            OnThisDayAreaFrame(
                unobstructed: $0.size, safeArea: $0.safeAreaInsets,
                foldTop: $0.activeDivisions.horizontalFold?.minY)
        } action: {
            frame = $0
        }
        // A new model, for example of another account, takes the current state at once.
        .onChange(of: coverInput, initial: true) { _, input in
            input.model.setLibraryCovered(input.covered)
        }
        // A widget link to a photo takes the same "Show in Library" step as the area's own button. SwiftUI cancels the
        // wait when the area leaves the screen, starts its task again or a newer link arrives; a start again takes the
        // same link.
        .task(id: model.linkRequestSignal) {
            guard let uid = await OnThisDayWidgetRoute.takePendingPhoto(in: model) else { return }
            OnThisDayShowInLibrary.perform(uid, model: model, gridHoldsItem: gridHoldsItem, onReveal: revealInGrid)
        }
    }

    private func gridHoldsItem(_ uid: PhotoUID) -> Bool { gridProxy.containsItem?(uid) ?? false }

    private func revealInGrid(_ uid: PhotoUID) { placement.reveal(uid, in: gridProxy) }

    private var coverInput: CoverInput {
        let cover = cover.adding(protectedCoverShows: isProtectedCoverShown, cardMenuShows: cardMenuCover.isCovered)
        return CoverInput(model: model, covered: cover.isCovered)
    }

    /// The area at its own height up to the cap; above the cap it scrolls vertically. One area instance in every
    /// case, so its playback and card state never move between two views.
    private func capped(maxHeight: CGFloat) -> some View {
        let cardLimit = min(
            OnThisDayMotion.cardSideLimit,
            max(OnThisDayMotion.cardSideFloor, maxHeight * OnThisDayMotion.cardShareOfArea))
        return ScrollView(.vertical) {
            area.environment(\.onThisDayCardLimit, cardLimit)
                .environment(
                    \.onThisDayCardSize,
                    OnThisDayMotion.cardSide(
                        availableWidth: frame?.width ?? 0, displayScale: displayScale,
                        thumbnailPixels: thumbnails.defaultThumbnailPixels)
                )
                .environment(\.onThisDayRowInsets, frame?.rowInsets ?? OnThisDayRowInsets())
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
        // A test-only handle on whether the area is capped and scrolls; VoiceOver does not read identifiers.
        .accessibilityIdentifier(contentHeight > maxHeight ? "onThisDay.area.scrolls" : "onThisDay.area")
    }

    private var area: some View {
        OnThisDayArea(
            model: model, thumbnails: thumbnails, streamer: streamer,
            gridHoldsItem: gridHoldsItem,
            onOpen: onOpen,
            onReveal: revealInGrid,
            onShare: onShare,
            onHaptic: onHaptic,
            cardMenuCover: cardMenuCover,
            onHidden: onHidden)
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

/// Where the On This Day area sits in the library that a host overlays with it, one rule for iPhone, iPad, iPhone Duo
/// and Mac. The library reports its top bar and a sidebar as its safe area:
/// - the area starts right below the top bar, so the bar never covers a card;
/// - it spans the library's whole width, and its year row starts beside the sidebar: the sidebar's width is the row's
///   leading inset, so the first stack shows beside it and the row scrolls under it. A closed sidebar leaves none.
/// The grid moves its first row down by the area's height (`OnThisDayLibraryPlacement.gridTopAccessoryHeight`), so the
/// rows start where the area ends.
struct OnThisDayAreaFrame: Equatable {
    /// The distance from the library's top edge to the area: the top bar.
    let top: CGFloat
    /// What covers the year row at its leading and trailing edges.
    let rowInsets: OnThisDayRowInsets
    let width: CGFloat
    /// The tallest the area may be: a share of the library between its bars, and on iPhone Duo in tabletop never past
    /// the top of the fold, so its cards and controls stay above it (Apple's `ReservedRegion`: with a horizontal
    /// division, content stacks above and below the fold). Taller content scrolls inside the area.
    let maxHeight: CGFloat

    /// - Parameters:
    ///   - unobstructed: the size of the library inside its safe area.
    ///   - safeArea: the library's bars and sidebar.
    ///   - foldTop: the top of an active horizontal fold, in the coordinates of the unobstructed library, or nil.
    init(unobstructed: CGSize, safeArea: EdgeInsets, foldTop: CGFloat?) {
        top = safeArea.top
        width = max(0, unobstructed.width - safeArea.leading - safeArea.trailing)
        rowInsets = OnThisDayRowInsets(leading: safeArea.leading, trailing: safeArea.trailing)
        let share = max(0, unobstructed.height) * OnThisDayMotion.areaMaxHeightFraction
        if let foldTop {
            maxHeight = max(0, min(share, foldTop - OnThisDayMotion.areaTopPadding))
        } else {
            maxHeight = share
        }
    }
}
