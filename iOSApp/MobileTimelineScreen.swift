import AlbumCore
import AlbumsFeature
import DesignSystemCore
import Foundation
import GridCore
import MLSearchCore
import MLSearchFeature
import MemoriesFeature
import PhotoViewerCore
import PhotosCore
import SwiftUI
import TimelineCore
import TimelineUIKitFeature
import UIKit
import UploadCore

enum MobileTimelineSurface: Equatable {
    case library
    case search

    var title: String {
        switch self {
        case .library: L10n.string("library.title")
        case .search: String(localized: "tab.search")
        }
    }

    /// Whether the activity pill shows on this surface, from the shared rule and the state of `library`.
    @MainActor func presentsActivityBanner(
        connectivity: LibraryConnectivityBannerState, library: MobileLibraryModel
    ) -> Bool {
        LibraryActivityBannerPresentation.isPresented(
            connectivity: connectivity, hasRefreshMessage: false,
            showsRefreshActivity: library.showsRefreshActivity, hasThumbnailWork: library.isBackgroundLoading,
            showsLibrary: self == .library)
    }
}

/// The shared library and search timeline. Each native tab owns only its presentation state; both surfaces
/// use the same Metal grid, projection pipeline, selection contract and viewer router.
struct MobileTimelineScreen: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.tabBarPlacement) private var tabBarPlacement
    @Environment(\.verticalBarEdge) private var verticalBarEdge
    @Environment(\.scenePhase) private var scenePhase
    @Environment(MobileLibraryModel.self) private var model
    let surface: MobileTimelineSurface
    /// Whether the Photos tab is the active surface. Threaded into the grid so a hidden grid stops its
    /// render loop; defaults to true so previews/other embeds keep the grid live.
    var isActive: Bool = true
    private let searchPerson: FacePersonID?
    private let clearSearchPerson: () -> Void
    /// Extra points reserved between the safe-area top and the first grid row while the search scope
    /// picker is presented (issue #944). Passed straight through to `UIKitTimelineGrid.scopeBarGap`;
    /// zero on every surface without a scope picker.
    var scopeBarGap: CGFloat = 0
    /// Bumped when the active library tab is retapped. The grid observes it and performs the scroll.
    var scrollToLatestSignal: Int = 0
    @Binding private var searchText: String
    @Binding private var searchScope: MLSearchScope
    private let searchLanding: MobileSearchLandingContent
    /// Selected structured suggestion. It owns the result while the field still shows its title.
    private let activeSearchSuggestion: TimelineSearchSuggestion?
    @Environment(MobileViewerRouter.self) private var viewerRouter
    @Environment(MobileSceneContext.self) private var sceneContext
    @State private var selection = MobileGridSelectionController()
    @State private var networkMonitor = NetworkMonitor.shared
    /// Frosted-bar height, read once from the key window and cached. Reading it during `body` would cycle
    /// layout under the safe-area-ignoring overlay.
    @State private var topFrostHeight: CGFloat = mobileTopBarFrostHeightDefault
    // Search uses the same shared coordinator as macOS. Core owns semantic/native execution and
    // rank fusion; this view only commits the resulting UID order to the grid.
    @State private var committedSearchText = ""
    /// The structured suggestion that owned `committedSearchText` when it was committed. It keeps the result
    /// authoritative while an edit of its title is still debouncing.
    @State private var committedSuggestion: TimelineSearchSuggestion?
    @State private var searchDebounce = SearchCommitDebounce()
    @State private var semanticQuery: MLSmartSearchQueryCoordinator?
    /// Identity of the lifecycle the coordinator is bound to - a new session rebinds it.
    @State private var semanticQueryLifecycle: ObjectIdentifier?
    @State private var searchProjection: TimelineSearchProjection?
    @State private var photoNames = TimelineFileNameSearchSource()
    @State private var searchCoordinator = TimelineSearchProjectionCoordinator()
    /// Apple-style stacked library refinements. Core evaluates these off-main with AND semantics across
    /// independent groups and OR semantics within the media-kind group.
    @State private var refinement: TimelineRefinement = .all
    @State private var displayMode: TileContentDisplayMode = .initial
    @State private var gridProxy = GridProxy<PhotoUID>()
    @State private var dateNavigation = UIKitTimelineDateNavigation()
    @State private var searchReturnAnchor: GridScrollAnchor<PhotoUID>?
    @State private var projectionRestoreAnchor: GridScrollAnchor<PhotoUID>?
    @State private var projectionRestoreSignal = 0
    @State private var contentTransitionSignal = 0
    @State private var refinementTopPlacementSignal = 0
    @State private var refinementTopPlacementPending = false
    @State private var searchSessionActive = false
    @State private var contextMenu = MobileGridContextMenuController()
    @State private var showEmptyLibraryBackupSettings = false
    @State private var showAlbumPicker = false
    /// The native toolbar keeps its slots mounted from frame one, but its content appears only after the
    /// launch cover has finished dissolving. This prevents both chrome-over-cover and title relocation.
    @State private var launchChromeVisible = false
    /// The height of the open On This Day area and the photo that "Show in Library" asks the grid for.
    @State private var onThisDayPlacement = OnThisDayLibraryPlacement()
    /// The grid's context menu or its share sheet covers the screen.
    @State private var gridShowsSystemPresentation = false
    /// A sheet, an alert, a dialog or a cover of this window covers the library, as last read from UIKit.
    @State private var windowPresentsOverLibrary = false
    /// Plays the feedback of On This Day's haptic events.
    @State private var onThisDayHaptics = MobileOnThisDayHaptics()

    init(
        surface: MobileTimelineSurface = .library,
        isActive: Bool = true,
        scopeBarGap: CGFloat = 0,
        scrollToLatestSignal: Int = 0,
        searchText: Binding<String> = .constant(""),
        searchScope: Binding<MLSearchScope> = .constant(.all),
        searchLanding: MobileSearchLandingContent = MobileSearchLandingContent(),
        activeSearchSuggestion: TimelineSearchSuggestion? = nil,
        searchPerson: FacePersonID? = nil,
        clearSearchPerson: @escaping () -> Void = {}
    ) {
        self.surface = surface
        self.isActive = isActive
        self.scopeBarGap = scopeBarGap
        self.scrollToLatestSignal = scrollToLatestSignal
        _searchText = searchText
        _searchScope = searchScope
        self.searchLanding = searchLanding
        self.activeSearchSuggestion = activeSearchSuggestion
        self.searchPerson = searchPerson
        self.clearSearchPerson = clearSearchPerson
    }

    private var canSelect: Bool { model.loadState.isContentReady && !model.items.isEmpty }
    private var connectivityBannerState: LibraryConnectivityBannerState {
        .resolve(
            isOnline: networkMonitor.isOnline,
            didRecentlyRestoreConnection: networkMonitor.didRecentlyRestoreConnection
        )
    }
    private var libraryBannerIsPresented: Bool {
        surface.presentsActivityBanner(connectivity: connectivityBannerState, library: model)
    }
    private var libraryBannerMessage: String {
        switch connectivityBannerState {
        case .offline:
            L10n.string("library.title_offline")
        case .connectionRestored:
            L10n.string("library.title_online_restored")
        case .hidden:
            "\(L10n.string("library.title_activity")) …"
        }
    }
    private var libraryBannerVisualState: LibraryActivityBannerState {
        switch connectivityBannerState {
        case .offline:
            .offline
        case .connectionRestored:
            .success
        case .hidden:
            .working
        }
    }

    var body: some View {
        NavigationStack {
            content
                .mobileGridContextMenu(contextMenu, model: model, shown: { deletionMembership })
                .modifier(
                    MobileTimelineDateTitle(
                        navigation: surface == .library && !selection.isSelecting && !visibleItems.isEmpty
                            ? dateNavigation : nil,
                        fallback: selection.barTitle(default: surface.title),
                        showsFallback: surface != .library || selection.isSelecting || tabBarPlacement != .topBar,
                        placesTitleAboveGrid: surface == .library && UIDevice.current.userInterfaceIdiom == .phone,
                        chromeIsVisible: launchChromeVisible)
                )
                .toolbar { toolbarContent }
                .mobileAlbumPicker(isPresented: $showAlbumPicker, picker: albumPicker)
                // The UIKit share presenter must stay inside the stack. As a sibling of the NavigationStack it
                // hides the navigation controller from the role-search tab, and iOS falls back to a top drawer
                // field that collapses after the tab is re-entered instead of the bottom field above the keyboard.
                .mobileSharePresentation(selection: selection)
                .mobileSelectionBars(isSelecting: selection.isSelecting)
                .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: selection.isSelecting)
                .onChange(of: searchScope) { _, scope in
                    semanticQuery?.setScope(scope)
                    // A suggestion's result set answers only the Smart Search scope. Commit its title again: another
                    // scope searches it as text, and Smart Search returns to the suggestion. Typed text needs nothing
                    // here; the semantic coordinator reruns it in the new scope. The shared rule decides it from this
                    // screen's own commit decision, which commits only the selected suggestion.
                    let outcome = SmartSearchDiscoveryModel.scopeChangeCommit(
                        suggestionAnswersText: SmartSearchDiscoveryModel.answeringSuggestion(
                            activeSearchSuggestion, for: searchText) != nil,
                        decision: SmartSearchDiscoveryModel.commitDecision(
                            selected: activeSearchSuggestion, for: searchText, scope: scope))
                    if outcome.clearsSemanticQuery { semanticQuery?.clear() }
                    if outcome.recommit { scheduleSearchCommit(searchText) }
                }
                .onChange(of: searchText) { _, value in scheduleSearchCommit(value) }
                .onChange(of: searchPerson) { _, _ in scheduleSearchCommit(searchText) }
                .onChange(of: semanticQuery?.isMissingPickedPerson(searchPerson) == true) { _, missing in
                    if missing { clearSearchPerson() }
                }
                .onChange(of: selection.isSelecting || refinement.isActive) { _, hidesArea in
                    // Only the library screen owns the area; the search screen's own selection leaves it alone.
                    if hidesArea, surface == .library { sceneContext.onThisDay.model?.close() }
                }
                .onChange(of: sceneContext.onThisDay.model?.isExpanded == true) { _, isExpanded in
                    guard surface == .library else { return }
                    if isExpanded { endOnThisDayBlockers() } else { selection.cancelGuardedShare() }
                }
                .task(id: sceneContext.onThisDay.model?.playingUID) { await followWindowPresentations() }
                .onChange(of: model.timeline.map(ObjectIdentifier.init)) { _, _ in
                    selection.cancelGuardedShare()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        sceneContext.onThisDay.model?.sceneDidBecomeActive()
                    } else if phase == .background {
                        selection.cancelGuardedShare()
                    }
                }
                .onChange(
                    of: !isActive || viewerRouter.presentation != nil
                        || !MobileAppProtection.gate.admits(.app)
                ) { _, covered in
                    if covered { selection.cancelGuardedShare() }
                }
                .onChange(of: activeSearchSuggestion) { _, suggestion in
                    // The search tab replaces the selected suggestion with its current version after a library
                    // change. The grid follows it while the committed text still shows its title.
                    if let current = SmartSearchDiscoveryModel.answeringSuggestion(
                        suggestion, for: normalizedCommittedSearchText),
                        committedSuggestion?.id == current.id
                    {
                        committedSuggestion = current
                    } else if committedSuggestion == nil,
                        SmartSearchDiscoveryModel.usesSuggestionResults(in: searchScope),
                        SmartSearchDiscoveryModel.answeringSuggestion(suggestion, for: searchText) != nil
                    {
                        // A saved row was searched as text before its result set existed. Commit the result set.
                        scheduleSearchCommit(searchText)
                    }
                }
                .onDisappear {
                    searchDebounce.cancel()
                    selection.cancelGuardedShare()
                }
                .task(id: nameQuery) {
                    await photoNames.load(forQuery: nameQuery, from: model.backend)
                }
                .taskForIdentity(searchProjectionRequest) { await resolveSearchProjection($0) }
                .onChange(of: hasProjectionCriteria) { _, hasCriteria in
                    guard !hasCriteria else { return }
                    refinementTopPlacementPending = false
                    searchProjection = nil
                    Task { await searchCoordinator.cancel() }
                }
                .task(id: showsLibraryLoadingCover) {
                    if showsLibraryLoadingCover {
                        launchChromeVisible = false
                        return
                    }
                    if reduceMotion {
                        launchChromeVisible = true
                    } else {
                        withAnimation(.easeInOut(duration: LibraryLoadingCoverMetrics.fadeDuration)) {
                            launchChromeVisible = true
                        }
                    }
                }
        }
        .overlay {
            LibraryActivityBannerOverlay(
                isPresented: libraryBannerIsPresented,
                message: libraryBannerMessage,
                state: libraryBannerVisualState,
                bottomPadding: selection.isSelecting ? 84 : 20,
                isActiveSurface: isActive
            )
        }
        .mobileSelectionAlerts(
            selection: selection, shown: { deletionMembership },
            onConfirmTrash: { selection.performTrash($0, in: model) })
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        if surface == .library {
            let keepsLeadingGroup = horizontalSizeClass == .compact || !selection.isSelecting
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    sceneContext.settingsPresented = true
                } label: {
                    Label(String(localized: "library.account_settings"), systemImage: "person.crop.circle")
                }
                .disabled(selection.isSelecting)
                .opacity(launchChromeVisible && !selection.isSelecting ? 1 : 0)
                .allowsHitTesting(launchChromeVisible && !selection.isSelecting)
                .accessibilityLabel(String(localized: "library.account_settings"))
                .accessibilityIdentifier("library.settings")
                .accessibilityHidden(!launchChromeVisible || selection.isSelecting)
            }
            .sharedBackgroundVisibility(launchChromeVisible && keepsLeadingGroup ? .automatic : .hidden)
            // Also reachable through the Settings command (⌘,), so it may leave a compressed bar first.
            .mobileVisibilityPriority(.low)
        }
        // The calendar leaves the bar in selection mode so the selection title has room.
        if surface == .library, !selection.isSelecting {
            ToolbarItem(placement: .topBarTrailing) {
                OnThisDayCalendarButton(
                    model: sceneContext.onThisDay.model, isVisible: launchChromeVisible && scenePhase == .active,
                    isAreaShown: showsOnThisDayArea
                ) {
                    toggleOnThisDay()
                }
                // The area belongs to the whole library; a filter shows another list.
                .disabled(!onThisDayHostState.canOpenFromControl)
                .opacity(launchChromeVisible ? 1 : 0)
                .allowsHitTesting(launchChromeVisible)
                .accessibilityHidden(!launchChromeVisible)
                .accessibilityIdentifier("library.onThisDay")
            }
            .sharedBackgroundVisibility(launchChromeVisible ? .automatic : .hidden)
            .mobileVisibilityPriority(horizontalSizeClass == .regular ? .high : .low)
        }
        if surface == .library, !selection.isSelecting {
            ToolbarItem(placement: horizontalSizeClass == .compact ? .topBarLeading : .topBarTrailing) {
                libraryOptionsMenu
                    .disabled(!canSelect || !launchChromeVisible)
                    .mobileControlVisibility(launchChromeVisible)
            }
            .sharedBackgroundVisibility(launchChromeVisible ? .automatic : .hidden)
            .mobileVisibilityPriority(horizontalSizeClass == .compact ? .highest : .high)
            if horizontalSizeClass != .compact {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
        }
        if !showsSearchLanding || selection.isSelecting {
            ProminentToolbarItem(placement: selectionPlacement, isProminent: selection.isSelecting) {
                Button {
                    selection.toggleMode(reduceMotion: reduceMotion)
                } label: {
                    MobileSelectionModeLabel(
                        isSelecting: selection.isSelecting,
                        usesSymbol: surface == .library && horizontalSizeClass == .compact && !selection.isSelecting
                    )
                }
                .disabled(!canSelect)
                .opacity(launchChromeVisible ? 1 : 0)
                .allowsHitTesting(launchChromeVisible)
                .accessibilityHidden(!launchChromeVisible)
            }
            .sharedBackgroundVisibility(launchChromeVisible ? .automatic : .hidden)
            // Select/Done must stay in the bar on every bar axis: it is the only way to leave selection mode.
            .mobileVisibilityPriority(.highest)
        }
        if selection.isExporting, !selection.isSelecting {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: selection.cancelGuardedShare) {
                    HStack {
                        ProgressSpinner()
                        Image(systemName: "xmark")
                    }
                }
                .accessibilityLabel(L10n.string("action.cancel"))
            }
        }
        // Keep all item identities mounted. The system can then morph the bar as one native transition.
        MobileSelectionToolbarItems(
            selection: selection,
            canAddToAlbum: model.albumActions?.canAddPhotos == true,
            showAlbumPicker: $showAlbumPicker,
            onShare: startShare,
            favoriteAction: surface == .library ? (selectedAllFavorited, toggleSelectedFavorites) : nil,
            onTrash: { selection.requestTrash(in: model) },
            albumPicker: albumPicker
        )
    }

    private var selectionPlacement: ToolbarItemPlacement {
        if #available(iOS 27.0, *), surface == .library, horizontalSizeClass == .compact {
            return .topBarPinnedTrailing
        }
        return .topBarTrailing
    }

    @ViewBuilder private func albumPicker(regularPresentation: Bool) -> some View {
        MobileAlbumDestinationPicker(
            model: model,
            photoUIDs: model.selectedUIDs(selection.selected),
            regularPresentation: regularPresentation,
            onCompleted: {
                showAlbumPicker = false
                selection.finish(reduceMotion: reduceMotion)
            }
        )
    }

    private var libraryOptionsMenu: some View {
        Menu {
            LibraryRefinementMenuContent(
                refinement: refinementBinding,
                favoritesAvailable: model.favoriteFilterAvailability == .available
            )
            Section {
                let availability =
                    gridProxy.zoomAvailability?()
                    ?? (canZoomIn: false, canZoomOut: false)
                Button {
                    gridProxy.zoomIn?()
                } label: {
                    Label(String(localized: "library.display_zoom_in"), systemImage: "plus.magnifyingglass")
                }
                .disabled(!availability.canZoomIn)

                Button {
                    gridProxy.zoomOut?()
                } label: {
                    Label(String(localized: "library.display_zoom_out"), systemImage: "minus.magnifyingglass")
                }
                .disabled(!availability.canZoomOut)

                Divider()

                Toggle(isOn: aspectRatioGridBinding) {
                    Label(String(localized: "library.display_aspect_grid"), systemImage: "aspectratio")
                }
                .disabled(gridProxy.contentModeState?().toggleAvailable == false)
            }
        } label: {
            Label(String(localized: "library.options"), systemImage: "line.3.horizontal.decrease")
                .labelStyle(.iconOnly)
                .foregroundStyle(refinement.isActive ? ProtonColor.primary : ProtonColor.textNorm)
        }
        .accessibilityLabel(String(localized: "library.options"))
        .accessibilityIdentifier("library.options")
        .accessibilityValue(refinement.localizedSummary)
    }

    /// Every change goes through `updateRefinement`, which also places the filtered grid at its first result.
    private var refinementBinding: Binding<TimelineRefinement> {
        Binding(
            get: { refinement },
            set: { next in updateRefinement { $0 = next } }
        )
    }

    private func resetRefinement() {
        updateRefinement { $0 = .all }
    }

    private func updateRefinement(_ update: (inout TimelineRefinement) -> Void) {
        var next = refinement
        update(&next)
        guard next != refinement else { return }
        // A bounded Apple-style filter is a new reading surface, not a temporary replacement of the current
        // full-library viewport. Its newest result starts at top-leading. Clearing every filter returns to the
        // canonical full-library bottom-trailing edge through the fill-order transition below.
        refinementTopPlacementPending = next.isActive
        if !next.isActive {
            contentTransitionSignal &+= 1
        }
        refinement = next
    }

    private var aspectRatioGridBinding: Binding<Bool> {
        Binding(
            get: { displayMode == .aspectFitInsideSquare },
            set: { enabled in
                displayMode = enabled ? .aspectFitInsideSquare : .squareFillCrop
                gridProxy.setContentMode?(displayMode)
            }
        )
    }

    private var selectedAllFavorited: Bool {
        guard !selection.selected.isEmpty else { return false }
        return FavoriteMutationPolicy.target(for: selection.selected, current: model.displayedFavoriteUIDs) == false
    }

    /// The grid keeps the last authoritative projection mounted while a newer query resolves. The expensive
    /// filter/flatten work runs once in TimelineCore, never synchronously from `body`.
    private var visibleItems: [PhotoItem] {
        guard hasProjectionCriteria else { return model.gridItems }
        return searchProjection?.retained(for: searchKey).presentationItems
            ?? (searchPerson == nil ? model.items : [])
    }

    /// Separates full-library and projected identities by parity. The UIKit host can then distinguish a real
    /// content replacement from selection, toolbar and presentation updates without scanning every photo UID.
    private var visibleContentRevision: UInt64 {
        if hasProjectionCriteria, let projection = searchProjection?.retained(for: searchKey) {
            return projection.revision
        }
        return model.gridRevision
    }

    private var deletionMembership: ((PhotoUID) -> Bool)? {
        let showsGrid =
            isActive && !showsSearchLanding && !isProjectionPending && !coversLoadingLibrary
            && !model.isProvisionalPresentation && model.loadState.failure == nil && viewerRouter.presentation == nil
        return showsGrid ? gridProxy.containsItem : nil
    }

    private var showsSearchLanding: Bool {
        surface == .search && searchPerson == nil && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the system scope picker is presented above this grid. Mirrors `SmartSearchScopesModifier`:
    /// the picker lists scopes only when more than one is available and activates on text entry.
    private var showsSearchScopePicker: Bool {
        surface == .search
            && (model.smartSearch?.availableSearchScopes.count ?? 1) > 1
            && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var fixtureGridLevel: Int? {
        #if DEBUG
            return MobileUITestLaunch.denseGridSmokeLevel
        #else
            return nil
        #endif
    }

    @ViewBuilder private var content: some View {
        let visibleItems = self.visibleItems
        ZStack(alignment: .topLeading) {
            ProtonColor.backgroundNorm.ignoresSafeArea()

            if let feed = model.thumbnailFeed, !visibleItems.isEmpty {
                UIKitTimelineGrid(
                    items: visibleItems,
                    contentRevision: visibleContentRevision,
                    thumbnailFeed: feed,
                    metadataProvider: model.backend,
                    level: fixtureGridLevel,
                    fillOrder: hasProjectionCriteria ? .topLeading : .library,
                    initialViewportPlacement: hasProjectionCriteria ? .oldest : .automatic,
                    displayMode: displayMode,
                    selectionMode: selection.isSelecting,
                    selectedUIDs: selection.selected,
                    uploadBadges: hasProjectionCriteria ? .empty : model.pendingPresentation.uploadBadges,
                    isActive: isActive && !showsSearchLanding,
                    scopeBarGap: showsSearchScopePicker ? scopeBarGap : 0,
                    topAccessoryHeight: onThisDayPlacement.gridTopAccessoryHeight(isShown: showsOnThisDayArea),
                    topAccessoryAnimationDuration: OnThisDayMotion.areaDuration,
                    revealItem: onThisDayPlacement.revealUID,
                    revealSignal: onThisDayPlacement.revealSignal,
                    scrollToLatestSignal: scrollToLatestSignal,
                    scrollToTopSignal: refinementTopPlacementSignal,
                    proxy: gridProxy,
                    restoreScrollAnchor: projectionRestoreAnchor,
                    restoreScrollSignal: projectionRestoreSignal,
                    contentTransitionSignal: contentTransitionSignal,
                    prefersReducedMotion: reduceMotion,
                    showsScrollDateLabel: TimelineScrollDateLabelEligibility.showsLabel(
                        isLoading: showsLibraryLoadingCover || showsSearchLanding,
                        hasFailure: model.loadState.failure != nil,
                        hasProjectionCriteria: hasProjectionCriteria,
                        resolvedProjection: resolvedSearchProjection),
                    dateNavigation: surface == .library ? dateNavigation : nil,
                    allowsPhotoActions: !model.isProvisionalPresentation,
                    isProvisionalPresentation: model.isProvisionalPresentation,
                    allowsPlaceholderContentReady: model.loadState.allowsPlaceholderContentReady,
                    onFirstContentReady: { withAnimation(.spring(duration: 0.55)) { model.markFirstContentReady() } },
                    onOpenPhoto: open,
                    onToggleSelection: selection.toggle,
                    onSelectionChanged: selection.replace(with:),
                    dragOutProvider: model.backend == nil ? nil : model.viewerMedia,
                    onDragOutFailed: { selection.actionError = MobileSelectionError(message: $0.localizedMessage) },
                    contextMenuActions: { contextMenu.actions(for: $0, model: model) },
                    onContextMenuAction: { action, items in
                        contextMenu.perform(action, items: items, model: model, router: viewerRouter)
                    },
                    onSystemPresentationChange: { gridShowsSystemPresentation = $0 }
                )
                // Extend the scroll surface below the floating navigation and tab bars. The UIKit grid keeps
                // its safe-area content inset, so only the newest edge exposes protected space below the final
                // row; as soon as the user scrolls away, thumbnails move naturally beneath Liquid Glass.
                .ignoresSafeArea(.container, edges: verticalBarEdge == nil ? .all : [.top, .bottom])
                .allowsHitTesting(launchChromeVisible && !showsLibraryLoadingCover && !showsSearchLanding)
                .accessibilityHidden(!launchChromeVisible || showsLibraryLoadingCover)
                .accessibilityHidden(showsSearchLanding)
                .opacity(showsSearchLanding ? 0 : 1)
            }

            if showsSearchLanding {
                MobileSearchLandingScreen(content: searchLanding)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: showsSearchLanding)
        .safeAreaInset(edge: .bottom) { backupCard }
        // Paint status over the resolved content bounds so flexible overlays remain centered.
        .overlay { overlay }
        .overlay { OnThisDayRevealHighlightView(highlight: onThisDayPlacement.highlight) }
        .overlay(alignment: .top) { onThisDayArea }
        .overlay(alignment: .top) { TopFrostBar(height: topFrostHeight) }
        .task(id: verticalSizeClass) {
            // Wait until UIKit has committed the new safe-area insets for a rotation before sizing the frost.
            await Task.yield()
            topFrostHeight = mobileTopBarFrostHeight(in: sceneContext)
        }
    }

    /// A status banner takes the card's place while it shows.
    @ViewBuilder private var backupCard: some View {
        if surface == .library, !hasProjectionCriteria, !selection.isSelecting, model.loadState.isContentReady,
            !model.isCompletelyEmpty, !libraryBannerIsPresented,
            IntroductionLaunch.card(offersBackup: { model.offersBackup }, hasPeople: { false })
                == .backup
        {
            IntroductionCard(card: .backup) { showEmptyLibraryBackupSettings = true }
                .padding()
        }
    }

    private var showsLibraryLoadingCover: Bool { !isProjectionPending && coversLoadingLibrary }
    private var coversLoadingLibrary: Bool {
        model.loadState.isLoading && (networkMonitor.isOnline || !model.items.isEmpty)
    }

    @ViewBuilder private var overlay: some View {
        if !showsSearchLanding {
            ZStack {
                if isProjectionPending {
                    GridLoadingMark()
                        .background(ProtonColor.backgroundNorm)
                        .transition(.opacity)
                } else if !networkMonitor.isOnline && model.items.isEmpty
                    && (model.loadState.isLoading || model.loadState.failure != nil)
                {
                    OfflineContentUnavailableView()
                } else if model.isCompletelyEmpty && !model.showsPendingPhotos {
                    LibraryEmptyView(backupAction: emptyLibraryBackupAction)
                } else if let failure = model.loadState.failure {
                    LibraryLoadErrorView(message: failure.message, retryable: failure.retryable) {
                        Task { await model.retry() }
                    }
                } else if isEmptySearchResult {
                    // Same empty-search treatment as the macOS timeline.
                    ContentUnavailableView.search(text: committedSearchText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isEmptyRefinementResult {
                    ContentUnavailableView {
                        Label(
                            L10n.string("library.filter_empty_title"),
                            systemImage: "line.3.horizontal.decrease.circle"
                        )
                    } description: {
                        Text(L10n.string("library.filter_empty_description"))
                    } actions: {
                        Button(L10n.string("library.filter_remove")) {
                            resetRefinement()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .sheet(isPresented: $showEmptyLibraryBackupSettings) {
                if let backup = model.photoBackup {
                    NavigationStack {
                        MobileBackupScreen(
                            controller: backup, uploadCoordinator: model.facade?.uploadCoordinator
                        )
                        .toolbar {
                            ProminentToolbarItem(placement: .confirmationAction) {
                                Button {
                                    showEmptyLibraryBackupSettings = false
                                } label: {
                                    Label(L10n.string("action.done"), systemImage: "checkmark").textBarItem()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: On This Day

    /// What the library screen shows, for the shared rule of when the area can show.
    private var onThisDayHostState: OnThisDayHostState {
        OnThisDayHostState(
            showsWholeLibrary: surface == .library, isSelecting: selection.isSelecting,
            hasFilterOrSearch: refinement.isActive)
    }

    /// Anything that this window presents over the library covers it: every sheet, alert, dialog and cover, read from
    /// UIKit like the route gate does, and the grid's context menu and share sheet. The viewer counts from the moment
    /// it is asked for, so the card video stops before the viewer starts its own player.
    /// A hidden tab and a scene that is not active count, too: the shared rule of `OnThisDayLibraryCover` decides.
    private var onThisDayCover: OnThisDayLibraryCover {
        OnThisDayLibraryCover(
            viewerShows: viewerRouter.presentation != nil, presentationShows: windowPresentsOverLibrary,
            menuShows: gridShowsSystemPresentation, sceneIsInactive: scenePhase != .active, libraryIsHidden: !isActive)
    }

    /// UIKit posts no notification for a presentation. Only while a card video plays does the screen read the window's
    /// presentations, every 100 ms; a presentation stops the video and ends the reading. Without a playing video
    /// nothing can stop, so the screen keeps no presentation state then.
    private func followWindowPresentations() async {
        guard surface == .library, sceneContext.onThisDay.model?.playingUID != nil else {
            windowPresentsOverLibrary = false
            return
        }
        while !Task.isCancelled, sceneContext.onThisDay.model?.playingUID != nil {
            let presents = sceneContext.presentsOverContent
            if windowPresentsOverLibrary != presents { windowPresentsOverLibrary = presents }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private var showsOnThisDayArea: Bool {
        onThisDayHostState.allowsArea && sceneContext.onThisDay.model?.isExpanded == true
    }

    /// The memories area below the navigation bar. It takes real space: the grid moves its rows down by its height.
    @ViewBuilder private var onThisDayArea: some View {
        // Only the library screen shows the area and reports what covers the library; the search screen never does.
        if surface == .library, let onThisDay = sceneContext.onThisDay.model, let feed = model.thumbnailFeed {
            OnThisDayLibraryArea(
                model: onThisDay,
                isShown: showsOnThisDayArea,
                cover: onThisDayCover,
                thumbnails: feed.feedCore,
                streamer: model.backend,
                placement: onThisDayPlacement,
                gridProxy: gridProxy,
                onOpen: { item, items in openOnThisDay(item, in: items) },
                onShare: model.backend == nil ? nil : prepareMemoryShare,
                onHaptic: { onThisDayHaptics.play($0) },
                onHidden: { model.undoNotice = $0 }
            )
        }
    }

    private func prepareMemoryShare(_ share: OnThisDayShareSelection) -> (@MainActor () -> Void)? {
        guard isActive, scenePhase == .active, let account = model.onThisDayAccount?.id, let timeline = model.timeline,
            let window = sceneContext.window, let stillAdmitted = MobileAppProtection.gate.continuedAdmission(of: .app)
        else { return nil }
        let canShare: @MainActor () -> Bool = {
            [weak model, weak timeline, weak viewerRouter, weak sceneContext, weak window] in
            guard let timeline, let viewerRouter, let sceneContext, let window,
                let activation = window.windowScene?.activationState
            else { return false }
            return share.isCurrent && stillAdmitted() && model?.onThisDayAccount?.id == account
                && model?.timeline === timeline && viewerRouter.presentation == nil
                && !sceneContext.settingsPresented && sceneContext.window === window
                && (activation == .foregroundActive || activation == .foregroundInactive)
        }
        guard canShare() else { return nil }
        return { [weak model, weak selection] in
            guard let model else { return }
            selection?.startShare(
                items: [share.item], backend: model.viewerMedia, canShare: canShare,
                missingComponents: share.missingComponents)
        }
    }

    /// A link or a Shortcuts action opened the area: selection mode and a filter end first, so the area shows.
    private func endOnThisDayBlockers() {
        guard sceneContext.onThisDay.model?.isExpanded == true else { return }
        let blockers = onThisDayHostState.blockersToEndForRoute
        if blockers.selection { selection.finish(reduceMotion: reduceMotion) }
        if blockers.filterOrSearch { resetRefinement() }
    }

    private func toggleOnThisDay() {
        guard let onThisDay = sceneContext.onThisDay.model else { return }
        onThisDayPlacement.highlight.clear()
        onThisDay.toggle()
    }

    /// Opens the existing viewer on a memory, with all the years shown today.
    private func openOnThisDay(_ item: PhotoItem, in items: [PhotoItem]) {
        guard let index = items.firstIndex(where: { $0.uid == item.uid }) else { return }
        viewerRouter.presentation = MobileViewerPresentation(
            index: index, items: items, context: ViewerCollectionContext(filter: .all),
            followsLibraryReplacements: true, memorySource: sceneContext.onThisDay.model)
    }

    private var emptyLibraryBackupAction: LibraryEmptyBackupAction? {
        model.photoBackup.map { backup in
            LibraryEmptyBackupAction(isAvailable: backup.isAvailable, isEnabled: backup.isEnabled) {
                showEmptyLibraryBackupSettings = true
            }
        }
    }

    private func open(_ item: PhotoItem) {
        if !hasProjectionCriteria {
            guard let index = model.gridIndex(of: item.uid) else { return }  // O(1), not an O(n) firstIndex scan
            viewerRouter.presentation = MobileViewerPresentation(
                index: index, items: model.gridItems, context: ViewerCollectionContext(filter: .all),
                followsLibraryReplacements: true
            )
        } else {
            // While searching, the viewer pages through the filtered result set to match macOS. A replacement need
            // not match the search, so this viewer keeps its photos.
            let items = visibleItems
            guard let index = items.firstIndex(where: { $0.uid == item.uid }) else { return }
            viewerRouter.presentation = MobileViewerPresentation(
                index: index, items: items, context: ViewerCollectionContext(filter: .all)
            )
        }
    }

    private var normalizedCommittedSearchText: String {
        MLSmartSearchQueryCoordinator.normalized(committedSearchText)
    }

    /// The resolved result set of the selected suggestion while the committed text still shows its title.
    private var committedSuggestionMatches: Set<PhotoUID>? {
        guard let committedSuggestion, committedSuggestion.owns(searchText: normalizedCommittedSearchText)
        else { return nil }
        return committedSuggestion.matchingUIDs
    }

    private var hasSearchQuery: Bool {
        return searchPerson != nil || committedSuggestionMatches != nil
            || !TimelineSearchQuery(normalizedCommittedSearchText).isEmpty
    }

    private var hasProjectionCriteria: Bool {
        hasSearchQuery || refinement.isActive
    }

    private var isCommittedSemanticSearchPending: Bool {
        MLSmartSearchQueryCoordinator.isProjectionPending(
            semanticQuery, query: normalizedCommittedSearchText, person: searchPerson,
            hasCommittedSuggestion: committedSuggestionMatches != nil)
    }

    /// The text query that file names can match; a structured suggestion has none.
    private var nameQuery: String {
        committedPeopleFilter?.terms ?? (committedSuggestionMatches == nil ? normalizedCommittedSearchText : "")
    }

    private var committedPeopleFilter: MLPeopleQueryFilter? {
        semanticQuery?.personFilter(for: searchPerson)
    }

    private var searchKey: TimelineSearchProjectionKey {
        if searchPerson == nil, let committedSuggestionMatches {
            // A structured suggestion replaces the text query: its title is display text, not search terms.
            return TimelineSearchProjectionKey(
                sourceRevision: model.timelineRevision,
                query: "",
                context: TimelineSearchContext(favoriteUIDs: model.favoriteUIDs),
                semanticMatches: nil,
                refinement: refinement,
                requiredUIDs: committedSuggestionMatches
            )
        }
        return TimelineSearchProjectionKey(
            sourceRevision: model.timelineRevision,
            query: nameQuery,
            context: TimelineSearchContext(favoriteUIDs: model.favoriteUIDs, photoNames: photoNames.index),
            semanticMatches: semanticQuery?.matches(
                forCommittedQuery: normalizedCommittedSearchText, person: searchPerson),
            refinement: refinement,
            requiredUIDs: committedPeopleFilter?.photos,
            personID: searchPerson?.rawValue
        )
    }

    private var searchProjectionRequest: TimelineSearchProjectionKey? {
        guard hasProjectionCriteria, !isCommittedSemanticSearchPending, !photoNames.isPending(for: nameQuery)
        else { return nil }
        return searchKey
    }

    private var resolvedSearchProjection: TimelineSearchProjection? {
        guard let request = searchProjectionRequest, searchProjection?.key == request else { return nil }
        return searchProjection
    }

    private var isProjectionPending: Bool {
        hasProjectionCriteria && (isCommittedSemanticSearchPending || resolvedSearchProjection == nil)
    }

    private var isSearchResultPending: Bool {
        hasSearchQuery && isProjectionPending
    }

    private var isEmptySearchResult: Bool {
        hasSearchQuery && !isSearchResultPending && resolvedSearchProjection?.snapshot.isEmpty == true
    }

    private var isEmptyRefinementResult: Bool {
        !hasSearchQuery
            && refinement.isActive
            && !isProjectionPending
            && resolvedSearchProjection?.snapshot.isEmpty == true
    }

    private func resolveSearchProjection(_ key: TimelineSearchProjectionKey) async {
        guard !Task.isCancelled, searchProjectionRequest == key else { return }
        let sections = model.sections
        guard let projection = await searchCoordinator.resolve(sections: sections, key: key),
            !Task.isCancelled,
            searchProjectionRequest == key
        else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            searchProjection = projection
            if !model.isProvisionalPresentation {
                selection.selected = TimelineSnapshot.retainedSelection(selection.selected, in: projection.snapshot)
            }
            contentTransitionSignal &+= 1
            if refinementTopPlacementPending, key.refinement == refinement {
                refinementTopPlacementPending = false
                refinementTopPlacementSignal &+= 1
            }
        }
    }

    /// Debounced search commit - the exact macOS pipeline: the semantic coordinator sees every
    /// keystroke (it debounces internally and discards stale epochs), while the committed
    /// lexical query updates after a short pause so the grid never refilters per keystroke.
    private func scheduleSearchCommit(_ value: String) {
        searchDebounce.cancel()
        let normalizedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedValue.isEmpty && searchPerson == nil {
            if searchSessionActive {
                searchSessionActive = false
                projectionRestoreAnchor = searchReturnAnchor
                projectionRestoreSignal &+= 1
            }
        } else if !searchSessionActive {
            // Capture before the debounced query replaces the library projection. Clearing the native search
            // field can then restore the exact photo and sub-row offset the user was looking at.
            searchReturnAnchor = gridProxy.currentScrollAnchor?()
            searchSessionActive = true
        }
        if let smartSearch = model.smartSearch {
            let lifecycle = smartSearch.lifecycleActor
            if semanticQueryLifecycle != ObjectIdentifier(lifecycle) {
                // Bind the coordinator to the lifecycle for this session.
                semanticQuery = MLSmartSearchQueryCoordinator(
                    lifecycle: lifecycle,
                    initialScope: searchScope
                )
                semanticQueryLifecycle = ObjectIdentifier(lifecycle)
            }
        } else {
            semanticQuery = nil
            semanticQueryLifecycle = nil
        }
        if searchPerson == nil,
            case .structured(let suggestion) = SmartSearchDiscoveryModel.commitDecision(
                selected: activeSearchSuggestion, for: normalizedValue, scope: searchScope)
        {
            // A selected suggestion already carries its result set. Commit it in the same update, without the
            // typing debounce, so the grid never shows the full library in between; a semantic query for its
            // title would only compete.
            semanticQuery?.clear()
            committedSuggestion = suggestion
            committedSearchText = value
            return
        }
        semanticQuery?.update(query: value, person: searchPerson)
        if normalizedValue.isEmpty && searchPerson == nil {
            committedSuggestion = nil
            committedSearchText = ""
            return
        }
        searchDebounce.schedule(after: .milliseconds(280)) {
            committedSuggestion = nil
            committedSearchText = value
        }
    }

    private func startShare() {
        guard model.backend != nil else { return }
        let chosen = model.selectedItems(selection.selected)  // O(k log k), not an O(n) filter
        // Pending photos share from Apple Photos, every other photo from Proton.
        selection.startShare(items: chosen, backend: model.viewerMedia)
    }

    private func toggleSelectedFavorites() {
        selection.performFavorite { uids in
            await model.toggleFavorite(uids)
        }
    }
}

private struct MobileTimelineDateTitle: ViewModifier {
    let navigation: UIKitTimelineDateNavigation?
    let fallback: String
    let showsFallback: Bool
    let placesTitleAboveGrid: Bool
    let chromeIsVisible: Bool

    func body(content: Content) -> some View {
        let period = navigation?.period
        let title = period?.month ?? fallback
        let isVisible = chromeIsVisible && (period != nil || showsFallback)
        VStack(spacing: 0) {
            if placesTitleAboveGrid && isVisible {
                heading(title, period: period)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
            content
        }
        .mobileNavigationTitle(title, isVisible: isVisible && !placesTitleAboveGrid)
        .toolbar {
            if !placesTitleAboveGrid, chromeIsVisible, let navigation, let period {
                ToolbarTitleMenu { yearActions(period.years, navigation: navigation) }
            }
        }
    }

    @ViewBuilder private func heading(
        _ title: String, period: TimelineScrollDateLabelController.Navigation?
    ) -> some View {
        if let navigation, let period {
            Menu {
                yearActions(period.years, navigation: navigation)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    headingText(title)
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(ProtonColor.textNorm)
            }
            .accessibilityAddTraits(.isHeader)
        } else {
            headingText(title)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func headingText(_ title: String) -> some View {
        Text(title)
            .font(.title2.weight(.semibold))
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func yearActions(
        _ years: [TimelineScrollDateIndex.Year], navigation: UIKitTimelineDateNavigation
    ) -> some View {
        ForEach(years, id: \.start) { year in
            Button(year.title) { navigation.jump(to: year.start) }
        }
    }
}

/// Identifiable payload for the viewer sheet - the full item list plus the tapped index, so the viewer can page.
struct MobileViewerPresentation: Identifiable {
    let id = UUID()
    let index: Int
    let items: [PhotoItem]
    let context: ViewerCollectionContext
    var showsInfoInitially = false
    /// The whole-library viewer follows photos that the backup replaced; other collections keep their photos.
    var followsLibraryReplacements = false
    var memorySource: OnThisDayModel?
    var duplicateGroup: ExactDuplicatesModel.ViewerGroup?
}

/// A successful viewer mutation removes the current item from the collection that opened it. Filtered grids
/// own their local snapshot, so this tiny presentation event lets them reconcile immediately without a second
/// server fetch or a whole-library scan on the main actor.
struct MobileViewerMutation: Equatable {
    let id = UUID()
    let uid: PhotoUID
}

/// App-wide viewer presentation state, owned above the size-class-adaptive shell. Screens write
/// `presentation`; the single `fullScreenCover` lives in `MobileMainTabView`, so a live iPad window resize
/// may change the underlying shell without dismissing open media.
@MainActor @Observable final class MobileViewerRouter {
    var presentation: MobileViewerPresentation?
    private(set) var completedMutation: MobileViewerMutation?
    /// A revert to original failed after its viewer closed. This scene shows the failure once, when no viewer is up.
    private(set) var revertFailedAfterViewerClosed = false

    func noteCompletedMutation(uid: PhotoUID) {
        completedMutation = MobileViewerMutation(uid: uid)
    }

    func noteRevertFailedAfterViewerClosed() { revertFailedAfterViewerClosed = true }

    func clearRevertFailure() { revertFailedAfterViewerClosed = false }
}

/// Frost height uses the scene window's top inset plus the inline navigation-bar height.
///
/// Read the inset after layout settles; initialization-time reads can trigger a SwiftUI layout cycle under
/// full-bleed overlays.
let mobileTopBarFrostHeightDefault: CGFloat = 91

@MainActor
func mobileTopBarFrostHeight(in scene: MobileSceneContext) -> CGFloat {
    scene.topSafeAreaInset + 44
}
