import AppKit
import DesignSystem
import GridCore
import MediaCache
import PhotosCore
import SwiftUI
import TimelineCore

public struct TimelineView: View {
    @State private var model: TimelineViewModel
    /// The AppKit thumbnail feed that wraps `model.feed`; the Metal grid draws its images.
    private let feed: ThumbnailFeed
    @Binding private var level: Int
    /// Leading overlap of the floating sidebar (0 when collapsed). The grid lays its tiles out past this inset
    /// itself, but the SwiftUI placeholder/empty/error states are plain centered views - without this they'd
    /// center over the full detail width (which runs under the sidebar) and read as shifted too far left.
    @Environment(\.gridLeadingEventInset) private var leadingInset: CGFloat
    private let emptyLibraryBackupAction: LibraryEmptyBackupAction?
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void
    private let proxy: GridProxy<PhotoUID>?
    private let routeScrollGeneration: Int
    private let routeInitialScrollAnchor: GridScrollAnchor<PhotoUID>?
    private let searchText: String
    private let searchTerms: String?
    /// True while the semantic engine is resolving the current non-empty query. During this
    /// phase the timeline must not expose lexical fallback content or a premature empty state.
    private let isSearchPending: Bool
    /// UIDs the on-device Smart Search ranked for `searchText` (nil = semantic search inactive).
    private let semanticMatches: PhotoSearchMatches?
    /// Resolved result set of a selected structured suggestion. `searchText` is then its display title only.
    private let requiredUIDs: Set<PhotoUID>?
    private let filtersPeople: Bool
    private let peopleAccess: Set<UUID>
    private let peopleRevoked: Bool
    private let contextMenuForPhotos: ((Set<PhotoUID>) -> NSMenu?)?
    private let collection: ShownSmartCollection?
    private let onRetryCollection: () -> Void
    /// Library filters (favorites, photos, videos). They narrow the same projection as a search query.
    private let refinement: TimelineRefinement
    private let onClearRefinement: (() -> Void)?
    private let selectionMode: Bool
    private let onSelectionChange: (Set<PhotoUID>) -> Void
    private let media: FullMediaProvider?
    private let metadataProvider: PhotoMetadataProvider?
    private let favoriteUIDs: Set<PhotoUID>
    private let isOffline: Bool
    private let dragOutProvider: (any OriginalFileProvider)?
    private let onDragOutFailed: ((DragOutFailureKind) -> Void)?
    private let gridProfile: GridLevelProfile
    private let gridProfileResolver: TimelineGridProfileResolver?
    private let gridFillOrder: GridFillOrder
    private let initialViewportPlacement: TimelineInitialViewportPlacement
    @State private var searchProjection: TimelineSearchProjection?
    /// The list that `searchProjection` belongs to.
    @State private var projectedListID: AnyHashable?
    @State private var searchCoordinator: TimelineSearchProjectionCoordinator
    @State private var photoNames: PhotoNameIndex?
    @State private var monthMarkers: [TimelineDateMarker] = []
    @State private var monthMarkerRevision: Int?
    /// The trailing width the date scrubber covers right now; the scroll date label stays left of it.
    @State private var scrubberTrailingReservation = TimelineDateScrubber.dormantTrailingReservation

    public init(
        model: TimelineViewModel,
        feed: ThumbnailFeed,
        level: Binding<Int>? = nil,
        gridProfile: GridLevelProfile = TimelineGridProfiles.productionDefaultProfile,
        gridFillOrder: GridFillOrder = .newestBottomTrailing,
        initialViewportPlacement: TimelineInitialViewportPlacement = .automatic,
        proxy: GridProxy<PhotoUID>? = nil,
        routeScrollGeneration: Int = 0,
        routeInitialScrollAnchor: GridScrollAnchor<PhotoUID>? = nil,
        searchText: String = "",
        searchTerms: String? = nil,
        isSearchPending: Bool = false,
        semanticMatches: PhotoSearchMatches? = nil,
        requiredUIDs: Set<PhotoUID>? = nil,
        filtersPeople: Bool = false,
        peopleAccess: Set<UUID> = [],
        peopleRevoked: Bool = false,
        collection: ShownSmartCollection? = nil,
        onRetryCollection: @escaping () -> Void = {},
        refinement: TimelineRefinement = .all,
        onClearRefinement: (() -> Void)? = nil,
        selectionMode: Bool = false,
        media: FullMediaProvider? = nil,
        metadataProvider: PhotoMetadataProvider? = nil,
        favoriteUIDs: Set<PhotoUID> = [],
        isOffline: Bool = false,
        dragOutProvider: (any OriginalFileProvider)? = nil,
        onDragOutFailed: ((DragOutFailureKind) -> Void)? = nil,
        emptyLibraryBackupAction: LibraryEmptyBackupAction? = nil,
        onSelectionChange: @escaping (Set<PhotoUID>) -> Void = { _ in },
        contextMenuForPhotos: ((Set<PhotoUID>) -> NSMenu?)? = nil,
        onOpen: @escaping (PhotoItem, [PhotoItem]) -> Void = { _, _ in }
    ) {
        _model = State(initialValue: model)
        self.feed = feed
        _level = level ?? .constant(gridProfile.defaultLevel)
        self.gridProfile = gridProfile
        self.gridFillOrder = gridFillOrder
        self.initialViewportPlacement = initialViewportPlacement
        let productionConfig = TimelineGridProfileConfiguration.production
        self.gridProfileResolver = gridProfile == productionConfig.defaultProfile ? productionConfig.resolver : nil
        self.proxy = proxy
        self.routeScrollGeneration = routeScrollGeneration
        self.routeInitialScrollAnchor = routeInitialScrollAnchor
        self.searchText = searchText
        self.searchTerms = searchTerms
        self.isSearchPending = isSearchPending
        self.semanticMatches = semanticMatches
        self.requiredUIDs = requiredUIDs
        self.filtersPeople = filtersPeople
        self.peopleAccess = peopleAccess
        self.peopleRevoked = peopleRevoked
        self.contextMenuForPhotos = contextMenuForPhotos
        self.collection = collection
        self.onRetryCollection = onRetryCollection
        self.refinement = refinement
        self.onClearRefinement = onClearRefinement
        self.selectionMode = selectionMode
        self.media = media
        self.metadataProvider = metadataProvider
        self.favoriteUIDs = favoriteUIDs
        self.isOffline = isOffline
        self.dragOutProvider = dragOutProvider
        self.onDragOutFailed = onDragOutFailed
        self.onSelectionChange = onSelectionChange
        self.emptyLibraryBackupAction = emptyLibraryBackupAction
        self.onOpen = onOpen
        _searchProjection = State(initialValue: nil)
        _searchCoordinator = State(initialValue: TimelineSearchProjectionCoordinator())
    }

    public var body: some View {
        Group {
            switch model.gridState {
            case .loading:
                // Route switches (RAW / album / trash …) show the same animated Proton mark as the app's launch
                // veil - never a black surface, never a stale grid. The leading inset keeps the 64pt mark
                // centered in the visible area when the floating sidebar is open.
                if isOffline {
                    OfflineContentUnavailableView()
                        .padding(.leading, leadingInset)
                } else {
                    GridLoadingMark()
                        .padding(.leading, leadingInset)
                }
            case .empty where collection?.content == .failed, .loaded where collection?.content == .failed:
                Group {
                    if collection?.route.personID != nil {
                        ContentUnavailableView {
                            Label(L10n.string("people.unavailable"), systemImage: "person.2")
                        }
                    } else {
                        LibraryLoadErrorView(retryCollection: onRetryCollection)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.leading, leadingInset)
            case .empty:
                emptyState
                    .padding(.leading, leadingInset)
            case .failed(let message, let retryable):
                if isOffline {
                    OfflineContentUnavailableView()
                        .padding(.leading, leadingInset)
                } else {
                    errorState(message, retryable: retryable)
                        .padding(.leading, leadingInset)
                }
            case .loaded:
                let showsMonthLabels = gridProfile.showsMonthLabels(level: level)
                let showsScrubber =
                    showsMonthLabels && monthMarkerRevision == gridDataRevision && monthMarkers.count > 1
                ZStack(alignment: .trailing) {
                    if isEmptySearchResult {
                        searchEmptyState
                            .padding(.leading, leadingInset)
                    } else if !displayedItems.isEmpty {
                        MetalProductionGridView(
                            sections: displayedSections,
                            allItems: displayedItems,
                            dataRevision: gridDataRevision,
                            sourceRevision: model.gridSourceRevision,
                            feed: feed,
                            level: $level,
                            routeScrollGeneration: routeScrollGeneration,
                            routeInitialScrollAnchor: routeInitialScrollAnchor,
                            gridProfile: gridProfile,
                            gridProfileResolver: gridProfileResolver,
                            gridFillOrder: gridFillOrder,
                            initialViewportPlacement: initialViewportPlacement,
                            onOpen: onOpen,
                            proxy: proxy,
                            contextMenuForPhotos: contextMenuForPhotos,
                            showsPeopleResults: isPeopleProjection,
                            selectionMode: selectionMode,
                            allowsPhotoActions: !model.isProvisionalPresentation,
                            isProvisionalPresentation: model.isProvisionalPresentation,
                            allowsPlaceholderContentReady: model.initialLibraryLoadState.allowsPlaceholderContentReady,
                            onSelectionChange: onSelectionChange,
                            favoriteUIDs: favoriteUIDs,
                            uploadBadges: hasSearchQuery ? .empty : model.pendingUploadBadges,
                            media: media,
                            metadataProvider: metadataProvider,
                            dragOutProvider: dragOutProvider,
                            onDragOutFailed: onDragOutFailed,
                            showsScrollDateLabel: TimelineScrollDateLabelEligibility.showsLabel(
                                isLoading: isSearchResultPending,
                                hasFailure: model.initialLibraryLoadState.failure != nil,
                                hasProjectionCriteria: hasSearchQuery,
                                resolvedProjection: resolvedSearchProjection),
                            scrollDateLabelTrailingInset: showsScrubber ? scrubberTrailingReservation : 0,
                            scrollDateLabelListID: scrollDateLabelListID
                        )
                        .ignoresSafeArea(edges: .bottom)

                        if showsScrubber {
                            TimelineDateScrubber(
                                markers: monthMarkers,
                                onTrailingReservationChange: { scrubberTrailingReservation = $0 }
                            ) { marker in
                                proxy?.scrollToFlatIndex?(marker.index)
                            }
                        }
                    }

                    if isSearchResultPending {
                        GridLoadingMark()
                            .padding(.leading, leadingInset)
                            .background(timelineSurfaceBackground)
                            .transition(.opacity)
                    }
                }
            }
        }
        .background(timelineSurfaceBackground)
        .task { await model.load() }
        .task(id: projectionQuery) {
            photoNames = await TimelineFileNameSearchSource.names(forQuery: projectionQuery, from: metadataProvider)
        }
        .task(id: searchProjectionRequest) { await resolveSearchProjection() }
        .task(id: markerRequest) { await resolveMonthMarkers(for: markerRequest) }
        .onChange(of: hasSearchQuery) { _, hasQuery in
            guard !hasQuery else { return }
            searchProjection = nil
            Task { await searchCoordinator.cancel() }
        }
        .onAppear { MetalGridRuntime.logResolutionOnce() }
    }

    private var timelineSurfaceBackground: Color {
        ProtonColor.librarySurface
    }

    private var emptyState: some View {
        LibraryEmptyView(filter: model.filter, backupAction: emptyLibraryBackupAction)
            .librarySurfaceBackground()
    }

    /// The library-load error screen. The Retry affordance appears only when a retry can help
    /// (`retryable`); both platforms read the same flag from the load failure.
    private func errorState(_ message: String, retryable: Bool) -> some View {
        LibraryLoadErrorView(message: message, retryable: retryable) {
            Task { await model.retry() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
        .librarySurfaceBackground()
    }

    @ViewBuilder
    private var searchEmptyState: some View {
        if let collection, requiredUIDs == nil, TimelineSearchQuery(normalizedSearchText).isEmpty {
            LibraryEmptyView(copy: collection.emptyStateCopy)
                .librarySurfaceBackground()
        } else if requiredUIDs == nil, TimelineSearchQuery(normalizedSearchText).isEmpty, refinement.isActive {
            ContentUnavailableView {
                Label(L10n.string("library.filter_empty_title"), systemImage: "line.3.horizontal.decrease")
            } description: {
                Text(L10n.string("library.filter_empty_description"))
            } actions: {
                if let onClearRefinement {
                    Button(L10n.string("library.filter_remove"), action: onClearRefinement)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .librarySurfaceBackground()
        } else {
            ContentUnavailableView.search(text: searchText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .librarySurfaceBackground()
        }
    }

    private var normalizedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The photos of the open smart collection are not known, so no result of another list may stand in for them.
    private var awaitsCollection: Bool { collection != nil && collection?.photos == nil }

    /// Whether the grid shows a projection instead of the library: a search query, a suggestion, a smart collection, or
    /// a filter.
    private var hasSearchQuery: Bool {
        requiredUIDs != nil || collection != nil || !TimelineSearchQuery(normalizedSearchText).isEmpty
            || refinement.isActive
    }

    /// A structured suggestion replaces the text query: its title is display text, not search terms.
    private var projectionQuery: String {
        TimelineSearchProjectionKey.queryText(
            normalizedSearchText, personTerms: searchTerms, requiredUIDs: requiredUIDs)
    }

    private var isPeopleProjection: Bool { filtersPeople || collection?.route.personID != nil }

    private var searchKey: TimelineSearchProjectionKey {
        TimelineSearchProjectionKey(
            sourceRevision: model.contentRevision,
            query: projectionQuery,
            context: TimelineSearchContext(
                activeFilter: model.filter, favoriteUIDs: favoriteUIDs, photoNames: photoNames),
            semanticMatches: searchTerms != nil || requiredUIDs == nil ? semanticMatches : nil,
            refinement: refinement,
            requiredUIDs: requiredUIDs,
            filtersPeople: isPeopleProjection,
            peopleAccess: peopleAccess,
            peopleRevoked: peopleRevoked,
            collectionUIDs: collection?.photos
        )
    }

    private var searchProjectionRequest: TimelineSearchProjectionKey? {
        guard hasSearchQuery, !isSearchPending, !awaitsCollection else { return nil }
        return searchKey
    }

    private var resolvedSearchProjection: TimelineSearchProjection? {
        guard hasSearchQuery, !awaitsCollection, searchProjection?.key == searchKey else { return nil }
        return searchProjection
    }

    private var displayedSections: [TimelineSection] {
        if gridFillOrder == .topLeading {
            let items = displayedItems
            guard let first = items.first else { return [] }
            // The Metal data source and viewer must consume the same cached presentation order.
            return [TimelineSection(id: "grid-presentation", date: first.captureTime, title: "", items: items)]
        }
        guard hasSearchQuery else { return model.gridSections }
        return searchProjection?.retained(for: searchKey).sections ?? (isPeopleProjection ? [] : model.currentSections)
    }

    private var displayedItems: [PhotoItem] {
        guard hasSearchQuery else { return model.gridItems }
        return searchProjection?.retained(for: searchKey).presentationItems
            ?? (isPeopleProjection ? [] : model.presentationItems)
    }

    /// The result on screen. While an open smart collection grows, its last result stays until the next one is ready.
    private var usableProjection: TimelineSearchProjection? {
        if let resolvedSearchProjection { return resolvedSearchProjection }
        guard collection != nil || isPeopleProjection, !awaitsCollection,
            projectedListID == scrollDateLabelListID
        else { return nil }
        guard let searchProjection else { return nil }
        let retained = searchProjection.retained(for: searchKey)
        return isPeopleProjection && retained !== searchProjection ? nil : retained
    }

    private var isSearchResultPending: Bool {
        hasSearchQuery && collection?.content != .failed
            && (usableProjection == nil || (!isPeopleProjection && isSearchPending))
    }

    private var isEmptySearchResult: Bool {
        hasSearchQuery && !isSearchResultPending && usableProjection?.snapshot.isEmpty == true
    }

    private var gridDataRevision: Int {
        if hasSearchQuery, let projection = searchProjection?.retained(for: searchKey) {
            return Int(truncatingIfNeeded: projection.revision)
        }
        return Int(truncatingIfNeeded: model.gridSourceRevision &* 2)
    }

    /// The list the grid shows: the library of one filter, or one search. A refresh keeps the identity.
    private var scrollDateLabelListID: AnyHashable {
        guard hasSearchQuery else { return AnyHashable(model.filter) }
        return AnyHashable(
            TimelineScrollDateLabelList(
                query: filtersPeople ? normalizedSearchText : projectionQuery, filter: model.filter,
                refinement: refinement, requiredUIDs: isPeopleProjection ? nil : requiredUIDs,
                peopleAccess: peopleAccess,
                collection: collection?.route))
    }

    private var markerRequest: TimelineMarkerRequest {
        TimelineMarkerRequest(
            dataRevision: gridDataRevision,
            showsMonthLabels: gridProfile.showsMonthLabels(level: level)
        )
    }

    private func resolveSearchProjection() async {
        guard let key = searchProjectionRequest else { return }
        let listID = scrollDateLabelListID
        let sections = model.currentSections
        guard let projection = await searchCoordinator.resolve(sections: sections, key: key),
            !Task.isCancelled,
            searchProjectionRequest == key
        else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            searchProjection = projection
            projectedListID = listID
            if key.filtersPeople, projection.snapshot.isEmpty { onSelectionChange?([]) }
        }
    }

    private func resolveMonthMarkers(for request: TimelineMarkerRequest) async {
        guard request.showsMonthLabels else {
            monthMarkers = []
            monthMarkerRevision = request.dataRevision
            return
        }
        monthMarkerRevision = nil
        let items = displayedItems
        let task = Task.detached(priority: .userInitiated) {
            TimelineDateMarkers.markers(items: items, granularity: .month)
        }
        let markers = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, markerRequest == request else { return }
        monthMarkers = markers
        monthMarkerRevision = request.dataRevision
    }
}

private struct TimelineMarkerRequest: Hashable {
    let dataRevision: Int
    let showsMonthLabels: Bool
}

private struct TimelineScrollDateLabelList: Hashable {
    let query: String
    let filter: PhotoFilter
    let refinement: TimelineRefinement
    let requiredUIDs: Set<PhotoUID>?
    let peopleAccess: Set<UUID>
    let collection: PhotoFilter?
}

struct TimelineDateScrubber: View {
    /// The track column while nobody hovers it, the column while it shows a date, and the trailing margin.
    static let dormantWidth: CGFloat = 32
    static let expandedWidth: CGFloat = 112
    static let trailingMargin: CGFloat = 8
    /// The trailing width the dormant scrubber takes from the grid.
    static let dormantTrailingReservation = dormantWidth + trailingMargin
    /// The date pill's centre, measured from the trailing edge of the expanded column.
    static let pillCenterInset: CGFloat = 66
    /// The date pill's text; the grid's scroll date label uses the same type and padding.
    static let pillFontSize: CGFloat = 13
    static let pillHorizontalPadding: CGFloat = 10
    static let pillVerticalPadding: CGFloat = 6

    let markers: [TimelineDateMarker]
    /// Reports the trailing width the scrubber covers whenever it changes, so other trailing content stays clear.
    var onTrailingReservationChange: (CGFloat) -> Void = { _ in }
    let onJump: (TimelineDateMarker) -> Void

    @State private var activeIndex: Int?
    @State private var hovering = false
    @State private var pillWidth: CGFloat = 0

    /// The trailing width the scrubber covers: its dormant column, its expanded column while it is hovered or
    /// dragged, or the date pill, whichever reaches furthest from the trailing edge.
    static func trailingReservation(isExpanded: Bool, pillWidth: CGFloat?) -> CGFloat {
        guard isExpanded else { return dormantTrailingReservation }
        let column = expandedWidth + trailingMargin
        guard let pillWidth else { return column }
        return max(column, trailingMargin + pillCenterInset + pillWidth / 2)
    }

    private var trailingReservation: CGFloat {
        Self.trailingReservation(
            isExpanded: hovering || activeIndex != nil, pillWidth: activeIndex != nil ? pillWidth.rounded(.up) : nil)
    }

    var body: some View {
        GeometryReader { geometry in
            let active = activeIndex.flatMap { markers[safe: $0] }
            ZStack(alignment: .trailing) {
                Color.clear
                    .frame(width: hovering || active != nil ? 7 : 4)
                    .glassEffect(in: Capsule(style: .continuous))
                    .opacity(hovering || active != nil ? 0.72 : 0.22)
                    .padding(.trailing, 10)

                if let active, let index = activeIndex {
                    TimelineDateScrubberPill(text: active.text)
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.width
                        } action: {
                            pillWidth = $0
                        }
                        .position(
                            x: geometry.size.width - Self.pillCenterInset,
                            y: markerY(index: index, height: geometry.size.height))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let index = markerIndex(at: value.location.y, height: geometry.size.height)
                        guard activeIndex != index, let marker = markers[safe: index] else { return }
                        activeIndex = index
                        onJump(marker)
                    }
                    .onEnded { _ in activeIndex = nil }
            )
            .onHover { hovering = $0 }
        }
        .frame(width: hovering || activeIndex != nil ? Self.expandedWidth : Self.dormantWidth)
        .padding(.trailing, Self.trailingMargin)
        .padding(.vertical, 96)
        .allowsHitTesting(markers.count > 1)
        .onChange(of: trailingReservation, initial: true) { _, reservation in onTrailingReservationChange(reservation) }
    }

    private func markerIndex(at y: CGFloat, height: CGFloat) -> Int {
        guard markers.count > 1 else { return 0 }
        let normalized = min(max(y / max(height, 1), 0), 1)
        return min(markers.count - 1, max(0, Int((normalized * CGFloat(markers.count)).rounded(.down))))
    }

    private func markerY(index: Int, height: CGFloat) -> CGFloat {
        guard markers.count > 1 else { return height / 2 }
        let q = CGFloat(index) / CGFloat(markers.count - 1)
        return min(max(12, q * height), max(12, height - 12))
    }
}

/// The date the scrubber shows beside the pointer while it is dragged.
struct TimelineDateScrubberPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: TimelineDateScrubber.pillFontSize, weight: .semibold))
            // Regular Liquid Glass flips its content between light and dark over the photos.
            .foregroundStyle(.primary)
            .padding(.horizontal, TimelineDateScrubber.pillHorizontalPadding)
            .padding(.vertical, TimelineDateScrubber.pillVerticalPadding)
            .glassEffect(in: Capsule(style: .continuous))
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
