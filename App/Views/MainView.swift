import AlbumCore
import AlbumsFeature
import AppKit
import AppRouteIntents
import Combine
import CoreLocation
import DesignSystem
import DesignSystemCore
import GridCore
import MLSearchCore
import MLSearchFeature
import MapFeature
import MediaByteCache
import MediaCache
import MediaLocationCore
import MemoriesFeature
import PhotoLibraryBackupAdapter
import PhotoViewerFeature
import PhotosCore
import ProtonDriveBackend
import SwiftUI
import TimelineCore
import TimelineFeature
import UniformTypeIdentifiers
import UploadCore
import UploadFeature

struct MainView: View {
    @AppStorage(AppSettingsKey.mapAndPlacesEnabled) private var mapAndPlacesEnabled =
        AppSettingsDefault.mapAndPlacesEnabled
    @AppStorage(AppSettingsKey.sidebarMediaTypesExpanded) private var mediaTypesExpanded = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    @Environment(\.undoManager) private var undoManager
    @Environment(\.scenePhase) private var scenePhase

    let model: AppModel
    let facade: ProtonClientFacade
    let backend: any PhotosBackend
    @Bindable var uploadCoordinator: UploadCoordinator

    @State private var timelineModel: TimelineViewModel
    @State private var mapClusterModel: TimelineViewModel
    @State private var startViewer: PhotoViewerModel?
    @State private var similarViewer: PhotoViewerModel?
    private var viewerModel: PhotoViewerModel? {
        get { similarViewer ?? startViewer }
        nonmutating set {
            similarViewer = nil
            startViewer = newValue
        }
    }
    /// A revert to original failed after the viewer closed. This window shows the failure once.
    @State private var revertFailedAfterViewerClosed = false
    /// Set when the viewer opens: only a viewer of the whole library without search or filter follows replacements.
    @State private var viewerFollowsReplacements = false
    /// The viewer opened from somewhere other than a grid tile, for example an On This Day card: it opens and
    /// closes without a zoom from or into a grid cell.
    @State private var viewerHasNoGridSource = false
    /// 0 is largest; 5 is the densest overview.
    @State private var level = TimelineGridLevelPreference.level(for: TimelineGridProfiles.productionDefaultProfile)
    @State private var temporalMode: TimelineTemporalMode = .allPhotos
    /// Library filters of the Mediathek, shared with iPhone and iPad through `LibraryRefinementMenuContent`.
    @State private var refinement: TimelineRefinement = .all
    @State private var temporalProjection = TimelineTemporalProjection.loading(mode: .years)
    @State private var focusedTemporalYear: Int?
    // Levels L0-L3 use this content mode. Overview levels always crop to a square.
    @State private var gridContentMode: TileContentDisplayMode = .initial

    /// Suspends the title-bar frost while the Metal surface is being scaled during resize.
    @State private var gridLiveResizeActive = false
    @State private var sidebarWidth: CGFloat
    @State private var columnVisibility: NavigationSplitViewVisibility  // native sidebar show/hide
    @State private var restoredInitialSidebarVisibility = false
    private let initiallyShowsSidebar: Bool
    @State private var albumActions: AlbumActionCoordinator
    @State private var showCreateAlbum = false
    @State private var albumAddRequest: AlbumAddRequest?
    @State private var selection: PhotoFilter = .all
    @State private var smartCollections = SmartCollectionModel()
    @State private var people = PeopleModel()

    private var portrait: PeopleThumbnail {
        PeoplePortrait.reader(for: model.smartSearch) { [feed] in
            await feed.feedCore.cachedDecoded(for: $0, mayDecode: $1)?.image
        }
    }
    /// Identifies this window for the shared route inbox.
    @State private var routeWindow = UUID()
    /// On This Day of the signed-in account in this window.
    @State private var onThisDay = OnThisDayAccountBinding()
    @State private var memoryShare = MacMemorySharePresenter()
    @Environment(\.appearsActive) private var windowAppearsActive
    /// The window shows an alert, a dialog or a sheet over the library.
    @State private var windowShowsSheet = false
    /// A context menu, a pull-down menu or a popover of this window is open.
    @State private var windowShowsMenu = false
    /// The height of the open On This Day area and the photo that "Show in Library" asks the grid for.
    @State private var onThisDayPlacement = OnThisDayLibraryPlacement()
    @State private var mapClusterPresentation: MapClusterPresentation?
    @State private var mapResetSignal = 0
    /// The Duplicates route of this account. Nil while the account cannot merge duplicates.
    @State private var duplicates: ExactDuplicatesModel?
    @State private var confirmsDuplicateMergeAll = false
    /// The list that the Duplicates route shows.
    @State private var duplicatesRoute = ExactDuplicatesRoute()
    /// The group of duplicates whose photos the open viewer shows, with the merge tools below them.
    @State private var duplicateViewerGroup: DuplicateViewerGroup?
    @State private var mapClusterPageIndex = 0
    @State private var mapClusterRouteGeneration = 0
    @State private var routeScrollGeneration = 0
    /// Stores a layout-independent photo anchor for each visited route.
    /// Routes without an anchor open at the newest photo.
    @State private var routeScrollPositions: [PhotoFilter: GridScrollAnchor<PhotoUID>] = [:]
    /// Holds the initial anchor for the current route generation.
    /// Route changes set it before loading sections.
    @State private var routeInitialScrollAnchor: GridScrollAnchor<PhotoUID>? = nil
    @State private var searchText = ""
    @State private var peopleTokens: [PeopleSearchToken] = []
    @State private var committedSearchText = ""
    /// Debounced, epoch-guarded semantic query pipeline (shared Core). Created once Smart Search
    /// is configured; publishes ranked UIDs the timeline widens its lexical results with.
    @State private var semanticQuery: MLSmartSearchQueryCoordinator?
    @State private var searchScope: MLSearchScope = .all
    @State private var searchDebounce = SearchCommitDebounce()
    @State private var searchHistory = TimelineSearchHistory()
    private var searchDiscovery: SmartSearchDiscoveryModel { model.searchSuggestions.discovery }
    @State private var searchHold = LibraryRuntimeActivityHold(.search)
    /// The structured suggestion that owned `committedSearchText` when it was committed.
    @State private var committedSuggestion: TimelineSearchSuggestion?
    /// A search text that may be a suggestion title, held until a current refresh decides how to run it.
    @State private var pendingSuggestionText: String?
    /// Bounds the wait for `pendingSuggestionText`; cancelled when the text changes or is decided.
    @State private var pendingSuggestionDeadlineTask: Task<Void, Never>?
    /// A saved row that was chosen before its result set existed. Its title runs as text until the row resolves.
    @State private var pendingSavedSuggestion: SmartSearchDiscoveryScheduler.SavedSelection?
    // Shared-element transition between a photo and its grid cell.
    @State private var gridProxy = GridProxy<PhotoUID>()
    @State private var mapClusterGridProxy = GridProxy<PhotoUID>()
    /// The timeline content revision whose visible frame the Metal host has fully drawn. The shared load-state
    /// policy may present a non-empty cached revision while Proton validation continues in the background.
    @State private var renderedLibraryRevision: UInt64?
    @State private var veilSettleTask: Task<Void, Never>?
    @State private var zoom: ZoomTransition?
    // Real height of the native window toolbar (its top safe-area inset). The viewer lays its media out
    // below this, so the open/close zoom must fly the photo into the SAME region to avoid a shrink/jump.
    @State private var topBarInset: CGFloat = 0
    @State private var networkMonitor = NetworkMonitor.shared
    // Selection + export.
    @State private var selectionMode = false
    @State private var selectedUIDs: Set<PhotoUID> = []
    @State private var isExporting = false
    /// 0…1 download progress for the top-bar ring (blended across all selected items).
    @State private var exportFraction: Double = 0
    /// The running export, so the progress menu can cancel it mid-download (partial ZIP is discarded).
    @State private var exportTask: Task<Void, Never>?
    @State private var confirmLargeExport = false
    @State private var pendingExportItems: [PhotoItem] = []
    @State private var pendingExportZipName: String?
    /// Above this many selected items, downloading a ZIP asks for confirmation first.
    private let largeExportThreshold = 50
    private struct TrashRequest: PhotoDeletionRequest {
        var uids: Set<PhotoUID> { Set(items.map(\.uid)) }
        let title: String
        let items: [PhotoItem]
        let route: PhotoFilter
        let closeViewer: Bool
        let burstMessage: String?
        let pending: PendingGridSession.Deletion?
        weak var facade: ProtonClientFacade?
    }

    @State private var trashRequest: TrashRequest?
    @State private var confirmAlbumPhotoAction = false
    @State private var emptyPrompt: RecentlyDeletedEmptying.Prompt?
    @State private var isTrashMutating = false
    @State private var isEmptyingTrash = false
    @State private var isSavingToLibrary = false
    @State private var confirmDeleteAlbum = false
    @State private var isDeletingAlbum = false
    /// The Add Photos picker of the shown album while it is open.
    @State private var addPhotosPicker: AlbumPhotoPickerModel?
    @State private var albumDeleteFailureMessage: String?
    @State private var albumCoverFailureMessage: String?
    @State private var isSettingAlbumCover = false
    @State private var exportFailureTitle: String?
    @State private var exportFailureMessage: String?
    /// Set when a trash/restore API call fails. Local projections change only after server success, so a
    /// failed request never needs to reconstruct optimistic state or risks showing a false success.
    @State private var trashActionFailureMessage: String?
    @State private var albumMembershipFailureMessage: String?
    /// A failed drag-out (drag-to-Finder) staging session, surfaced through the shared alert surface.
    @State private var dragOutFailureMessage: String?
    // Favorites (read from server so iOS favorites show up; toggle writes back).
    private var favorites: Set<PhotoUID> { favoriteState.favorites }
    private var favoritesLoaded: Bool { favoriteState.availability == .available }
    @State private var favoriteState = FavoriteState()
    @State private var favoriteFailed = false
    /// Offers to undo the last delete of photos that were not backed up yet.
    @State private var undoNotice: UndoNoticeContent?
    /// Refresh routes and the library activity banner state.
    @State private var libraryRefresh = MacLibraryRefreshController()
    @State private var libraryChangeMonitor = LibraryChangeMonitor()
    @State private var windowReport: Task<Void, Never>?
    private let feed: ThumbnailFeed
    private let temporalCoverImageLoader: TimelineTemporalCoverImageLoader
    private let zoomOpenSpring = (response: 0.34, damping: 0.86)
    private let zoomCloseSpring = (response: 0.32, damping: 0.88)

    init(model: AppModel, facade: ProtonClientFacade) {
        self.model = model
        self.facade = facade
        self.backend = facade.backend
        self.uploadCoordinator = facade.uploadCoordinator
        _albumActions = State(initialValue: AlbumActionCoordinator(repository: facade.albums))
        // Use the SHARED, account-configured cache (AppModel.prepareBackend calls
        // OfflineLibraryManager.shared.configure(session:) before this view is built) so the encrypted
        // disk cache uses the durable per-account session-derived key and survives relaunch. A fresh
        // ThumbnailCache() here would stay on a per-process ephemeral key and re-crawl the whole library
        // every launch.
        let feed = ThumbnailFeed(
            cache: OfflineLibraryManager.shared.cache,
            loader: facade.librarySources
        )
        self.feed = feed
        self.temporalCoverImageLoader = TimelineTemporalCoverImageLoader(
            media: backend,
            previewCache: OfflineLibraryManager.shared.previewCache,
            originalsCache: OfflineLibraryManager.shared.originalsCache
        )
        _timelineModel = State(
            initialValue: TimelineViewModel(
                repository: backend, feed: feed.feedCore, library: backend, supportSources: .shared))
        _mapClusterModel = State(
            initialValue: TimelineViewModel(repository: backend, feed: feed.feedCore, library: backend))
        let sidebarVisible = SidebarPersistence.resolvedVisible()
        let width = SidebarPersistence.resolvedWidth()
        initiallyShowsSidebar = sidebarVisible
        // Always mount the native sidebar column once. Starting NavigationSplitView directly in `.detailOnly`
        // leaves AppKit's navigation toolbar item at x=22, underneath the traffic lights, until the first real
        // sidebar toggle. Restore the persisted visibility after the first rendered revision, while the launch
        // cover is still up, so AppKit establishes the native sidebar/titlebar geometry first.
        _sidebarWidth = State(initialValue: width)
        _columnVisibility = State(initialValue: .all)
    }

    /// Opens a pending link or Shortcuts route once the shared gate allows it. The viewer, sheets, alerts and
    /// dialogs block it; the gate is checked again until the route opens. While App Lock closes the app, the wait
    /// ends when the app opens instead of asking again on a timer.
    private func openPendingRoute() async {
        while AppRoutes.inbox.pending != nil, !Task.isCancelled {
            let blockedByAppLock = !MacAppProtection.shared.gate.admits(.app)
            let libraryWindow = NSApp.windows.first { $0.identifier?.rawValue == "library" }
            let route = AppRoutes.inbox.open(
                window: routeWindow,
                isActiveWindow: true,
                // On This Day of this window must exist before its route opens, so the route is never lost.
                libraryReady: !timelineModel.initialLibraryLoadState.isLoading
                    && (onThisDay.model != nil || onThisDayAccount == nil),
                presentationBlocked: viewerModel != nil || duplicateViewerGroup != nil
                    || libraryWindow?.attachedSheet != nil || NSApp.modalWindow != nil || blockedByAppLock
                    || IntroductionLaunch.releaseTakesPriority
            )
            if let route {
                // A route without a library, such as the privacy settings, keeps what the window shows.
                if let filter = route.photoFilter {
                    revealMediaTypes(for: filter)
                    selection = filter
                }
                switch route {
                case .onThisDay, .onThisDayPhoto:
                    // A widget link to a photo then shows it as "Show in Library" does.
                    openOnThisDay(for: route)
                case .privacySettings:
                    // The widget's off state: Settings opens on its Privacy tab with the Widgets switch.
                    model.selectedSettingsTab = .privacy
                    openSettings()
                case .library, .collection: break
                }
                return
            }
            if blockedByAppLock {
                await MacAppProtection.shared.gate.waitUntilAdmitted(.app)
            } else {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func revealMediaTypes(for route: PhotoFilter) {
        if !mediaTypesExpanded, CollectionsCatalog.mediaTypeRoutes.contains(route) {
            mediaTypesExpanded = true
        }
    }

    var body: some View {
        ZStack {
            // NATIVE shell: NavigationSplitView gives the macOS-26 floating Liquid-Glass sidebar (native title,
            // toggle, glass to the top corner) for free. The sidebar floats over the detail column and is its
            // leading safe area. The grid extends under it; everything else is laid out beside it.
            synchronizedToolbar {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    SidebarView(
                        catalog: CollectionsCatalog(
                            albums: albumActions, search: model.smartSearch?.snapshot, duplicates: duplicates,
                            showsLibrary: true, showsMap: mapAndPlacesEnabled),
                        coordinator: albumActions,
                        thumbnailFeed: feed,
                        sourceAnalysisRevision: model.sourceAnalysisRevision,
                        selection: $selection,
                        mediaTypesExpanded: $mediaTypesExpanded,
                        onReselectMap: {
                            guard viewerModel == nil, zoom == nil, mapClusterPresentation == nil else { return }
                            mapResetSignal &+= 1
                        },
                        onRetryAlbums: { Task { await loadAlbums() } },
                        onCreateAlbum: { presentCreateAlbum() },
                        onOpenSmartSearchSettings: {
                            model.selectedSettingsTab = .smartSearch
                            openSettings()
                        },
                        onDropPhotos: { album, uids in
                            Task { await addDroppedPhotos(uids, to: album) }
                        }
                    )
                    .safeAreaInset(edge: .bottom) {
                        if offersPeopleCard, people.directory?.visible.isEmpty == false {
                            IntroductionCard(card: .people) { selection = .people }.padding(8)
                        }
                    }
                    // A person can drag the sidebar's edge within the limits. The system clamps the drag; the app
                    // remembers the width. The width modifier must stay outermost, or the limits do not apply.
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.width
                    } action: {
                        SidebarPersistence.saveWidth($0)
                    }
                    .navigationSplitViewColumnWidth(
                        min: SidebarMetrics.minWidth, ideal: sidebarWidth, max: SidebarMetrics.maxWidth)
                } detail: {
                    // The split view lays the detail column out beside the sidebar on every frame. Everything that
                    // covers the library sits in this column, so nothing follows the sidebar on its own.
                    ZStack {
                        libraryDetail
                        libraryCovers
                    }
                }
            }
            .task(id: model.albumCatalogRevision) { await loadAlbums() }
            .task(id: ObjectIdentifier(facade)) { await installDuplicates() }
            .onAppear {
                attachOfflineManager()
                attachPendingGrid()
                AppMemoryPressureCoordinator.shared.attachFeed(feed)
                gridProxy.onContentReady = { revision in
                    renderedLibraryRevision = revision
                    timelineModel.markInitialContentReady()
                    evaluateVeilLift()
                }
                gridProxy.liveResizeChanged = { @MainActor [state = self.$gridLiveResizeActive] active in
                    state.wrappedValue = active
                }
                evaluateVeilLift()
            }
            .onChange(of: librarySettled) { _, _ in evaluateVeilLift() }
            .onChange(of: timelineModel.contentRevision) { _, _ in evaluateVeilLift() }
            // Split out of this chain: inline, the added handlers exceed the type-checker's time budget.
            .applying { searchDiscoveryLifecycle($0) }
            .applying { mapAndPlacesLifecycle($0) }
            .applying { viewerFollowLifecycle($0) }
            .applying { favoriteFailureAlert($0) }
            .applying { smartCollectionLifecycle($0) }
            .task(id: temporalProjectionRequestID) {
                await rebuildTemporalProjection()
            }
            .onChange(of: libraryRefresh.isBusy) { _, _ in evaluateVeilLift() }
            .onChange(of: selection) { oldValue, newValue in
                emptyPrompt = nil
                revealMediaTypes(for: newValue)
                endSelection()
                if newValue != .all {
                    temporalMode = .allPhotos
                    focusedTemporalYear = nil
                }
                if newValue != .map {
                    mapClusterPresentation = nil
                }
                if newValue != .duplicates {
                    duplicatesRoute = ExactDuplicatesRoute()
                }
                if newValue == .people || newValue.personID != nil { clearSearch() }
                // Switching sidebar route while a photo/video is open: close the viewer INSTANTLY so the new tab's
                // grid (or Map) just shows. No zoom-back-to-cell - the photo's cell usually isn't in the new
                // route, and the expectation is simply "tab switches, photo closes."
                if viewerModel != nil {
                    zoom = nil
                    viewerModel = nil
                }
                // Remember where the user was in the route they're leaving (the grid still shows it at this
                // point, so the proxy reports the OLD route's anchor). Returning to that route re-pins it.
                if let anchor = gridProxy.currentScrollAnchor?() {
                    routeScrollPositions[oldValue] = anchor
                }
                // Non-timeline routes (for example the Map overlay) keep the last grid route underneath.
                guard newValue.hasTimeline else { return }
                // Set the route anchor and generation before loading route data. The host consumes the one-shot
                // placement when geometry is valid.
                routeInitialScrollAnchor = routeScrollPositions[newValue]
                routeScrollGeneration += 1
                Task { await timelineModel.select(newValue, resuming: libraryChangeMonitor) }
            }
            .onChange(of: model.pendingTrash.localUIDs) { _, _ in
                timelineModel.setPendingTrash(model.pendingTrash)
            }
            .onChange(of: timelineModel.wholeLibraryListingStartedAt) { _, listedSince in
                // A complete listing with unchanged content still proves which photos Proton lacks.
                model.pendingGrid?.setRemote(timelineModel.wholeLibraryTimeline, listedSince: listedSince)
            }
            .onChange(of: timelineModel.wholeLibraryContentRevision) { _, _ in
                model.pendingGrid?.setRemote(
                    timelineModel.wholeLibraryTimeline, listedSince: timelineModel.wholeLibraryListingStartedAt)
                let items = timelineModel.wholeLibraryItemsForViewer
                // New/removed assets flow into the Smart Search index on its next background pass.
                model.updateSmartSearchAssets(
                    items,
                    authority: timelineModel.wholeLibraryInventoryAuthority
                )
            }
            .onChange(of: timelineModel.wholeLibraryInventoryAuthorityRevision) { _, _ in
                model.updateSmartSearchAssets(
                    timelineModel.wholeLibraryItemsForViewer,
                    authority: timelineModel.wholeLibraryInventoryAuthority
                )
            }
            .onDisappear(perform: handleDisappear)
            .onChange(of: columnVisibility) { _, newValue in
                // The sidebar button, the shortcut and the system all end here.
                SidebarPersistence.saveVisible(newValue != .detailOnly)
            }
            .onReceive(NotificationCenter.default.publisher(for: .encryptedMemoriesToggleSidebar)) { _ in
                guard MacAppProtection.shared.gate.admits(.app) else { return }
                toggleSidebar()
            }
            .onAppear {
                // The menu command shows ⌥⌘S; the key itself must bypass AppKit's hidden sidebar item.
                SidebarToggleShortcut.install {
                    NotificationCenter.default.post(name: .encryptedMemoriesToggleSidebar, object: nil)
                }
            }
            .onChange(of: networkMonitor.didRecentlyRestoreConnection) { _, restored in
                if restored {
                    retryAfterConnectivityRestored()
                }
            }
            .task { await uploadCoordinator.start() }
            .task { await startLibraryChangeMonitor() }
            .onReceive(Self.windowChanges) { _ in reportWindowState() }
            .onReceive(NotificationCenter.default.publisher(for: .encryptedMemoriesUploadPhotos)) { notification in
                guard MacAppProtection.shared.gate.admits(.app) else { return }
                performUploadUIAction(.uploadPhotos, trigger: uploadTrigger(from: notification))
            }
            .onReceive(NotificationCenter.default.publisher(for: .encryptedMemoriesUploadFolder)) { notification in
                guard MacAppProtection.shared.gate.admits(.app) else { return }
                performUploadUIAction(.uploadFolder, trigger: uploadTrigger(from: notification))
            }
            .onReceive(NotificationCenter.default.publisher(for: .encryptedMemoriesShowUploadQueue)) { notification in
                guard MacAppProtection.shared.gate.admits(.app) else { return }
                performUploadUIAction(.showQueue, trigger: uploadTrigger(from: notification))
            }
            .onReceive(NotificationCenter.default.publisher(for: .encryptedMemoriesNewAlbum)) { _ in
                guard MacAppProtection.shared.gate.admits(.app) else { return }
                presentCreateAlbum()
            }
            .onReceive(NotificationCenter.default.publisher(for: .encryptedMemoriesRefreshLibrary)) { _ in
                guard MacAppProtection.shared.gate.admits(.app) else { return }
                refreshLibraryManually()
            }
            .onChange(of: uploadCoordinator.completedUploadRevision) { _, _ in
                guard let completed = uploadCoordinator.latestCompletedUpload else { return }
                scheduleUploadRefresh(completed)
            }
            .onChange(of: model.photoBackupController?.backedUpLibraryMutationRevision) { _, _ in
                scheduleLibraryRefreshAfterBackupUpload()
            }
            .onChange(of: model.photoBackupController?.isSyncing ?? false) { wasRunning, isRunning in
                if UploadRefreshSignalTracker.passEnded(wasRunning: wasRunning, isRunning: isRunning) {
                    libraryRefresh.backupPassDidEnd()
                }
            }
            .sheet(isPresented: $uploadCoordinator.isDestinationSheetPresented) {
                UploadDestinationSheet(coordinator: uploadCoordinator) {
                    albumActions.albums.map { UploadAlbumDestination(id: $0.id, title: $0.title) }
                }
            }
        }
        .background(
            // Reads the real top safe-area inset (= native toolbar height) so the zoom transition and the
            // viewer agree on exactly where the media sits below the opaque top bar.
            GeometryReader { geo in
                Color.clear
                    .onAppear { topBarInset = geo.safeAreaInsets.top }
                    .onChange(of: geo.safeAreaInsets.top) { _, new in topBarInset = new }
            }
        )
        .coordinateSpace(name: "root")
        .background(
            WindowSheetReader(
                onChange: { windowShowsSheet = $0 }, onMenuChange: { windowShowsMenu = $0 },
                onPopoverOpen: { memoryShare.competingPopoverDidOpen() })
        )
        .modifier(
            ReleaseIntroductionSheet(
                ready: windowAppearsActive,
                smartSearch: { model.smartSearch },
                backup: model.photoBackupController)
        )
        .task(id: AppRoutes.inbox.pending) { await openPendingRoute() }
        // Settings shows the thumbnails of hidden memories from the feed of the library window that appeared last.
        .onAppear { model.libraryWindowThumbnails = feed.feedCore }
        .task(id: OnThisDayAccountBinding.inputID(timeline: timelineModel, account: onThisDayAccount)) {
            memoryShare.cancel()
            onThisDay.follow(timeline: timelineModel, account: onThisDayAccount)
            model.showWidgetLibrary(timelineModel, ofAccount: onThisDayAccount?.id)
        }
        .onChange(of: onThisDayHostState.allowsArea) { _, allowsArea in
            if !allowsArea { closeOnThisDay() }
        }
        .onChange(of: viewerModel != nil || duplicateViewerGroup != nil) { _, opened in
            if opened { memoryShare.cancel() }
        }
        .onChange(of: windowShowsSheet) { _, covered in
            if covered { memoryShare.cancelIfUnavailable() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { onThisDay.model?.sceneDidBecomeActive() }
        }
        .sheet(isPresented: $showCreateAlbum) {
            AlbumCreationSheet(
                coordinator: albumActions,
                onAlbumsChanged: { Task { await loadAlbums() } },
                onCompleted: { _ in showCreateAlbum = false }
            )
        }
        .albumPhotoPickerSheet(
            $addPhotosPicker, library: timelineModel, albumItems: isAlbumGridLoaded ? timelineModel.allItems : nil,
            albumRevision: timelineModel.contentRevision,
            onAlbumChanged: {
                Task {
                    await timelineModel.refreshLibrary()
                    await loadAlbums()
                }
            }
        ) { picker in
            // The picker grid runs on a timeline model of its own, so the album grid underneath keeps its route.
            MacAlbumPhotoPickerGrid(
                picker: picker, feed: feed, uploadBadges: timelineModel.pendingPresentation.uploadBadges,
                makeGridModel: { TimelineViewModel(repository: backend, feed: feed.feedCore, library: backend) })
        }
        .photoDeletionAlert(
            $trashRequest, shown: { request in { isShownForDeletion(request, $0) } },
            onRefused: { trashActionFailureMessage = $0 }, confirm: trashPhotos
        )
        .confirmationDialog(
            L10n.string("albums.remove_photos_title"),
            isPresented: $confirmAlbumPhotoAction,
            titleVisibility: .visible
        ) {
            Button(L10n.string("albums.remove_photos_action")) { removeSelectedFromCurrentAlbum() }
            Button(L10n.string("action.delete"), role: .destructive) { trashSelected() }
            Button(L10n.string("action.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.string("albums.remove_photos_message"))
        }
        .emptyTrashAlert(
            $emptyPrompt, lifetime: model.duplicatesLifetime, includesProtonTrash: !timelineModel.allItems.isEmpty,
            duplicates: facade.exactDuplicates, directory: facade.accountDataDirectory, empty: emptyTrash
        )
        .alert(L10n.string("albums.delete_title"), isPresented: $confirmDeleteAlbum) {
            Button(L10n.string("albums.delete_action"), role: .destructive) { deleteCurrentAlbum() }
            Button(L10n.string("action.cancel"), role: .cancel) {}
        } message: {
            Text(L10n.string("albums.delete_message"))
        }
        .alert("export.confirm_many_title", isPresented: $confirmLargeExport) {
            Button("export.confirm_many_button") {
                let items = pendingExportItems
                let zipName = pendingExportZipName
                pendingExportItems = []
                pendingExportZipName = nil
                startExport(items, zipSuggestedName: zipName)
            }
            Button(L10n.string("action.cancel"), role: .cancel) {
                pendingExportItems = []
                pendingExportZipName = nil
            }
        } message: {
            Text("export.confirm_many_message \(pendingExportItems.count)")
        }
        .alert(
            "alert.trash_action_failed_title",
            isPresented: Binding(
                get: { trashActionFailureMessage != nil },
                set: { if !$0 { trashActionFailureMessage = nil } }
            )
        ) {
            Button(L10n.string("action.ok"), role: .cancel) { trashActionFailureMessage = nil }
        } message: {
            Text(trashActionFailureMessage ?? "")
        }
        .alert(
            L10n.string("dragout.error.title"),
            isPresented: Binding(
                get: { dragOutFailureMessage != nil },
                set: { if !$0 { dragOutFailureMessage = nil } }
            )
        ) {
            Button(L10n.string("action.ok"), role: .cancel) { dragOutFailureMessage = nil }
        } message: {
            Text(dragOutFailureMessage ?? "")
        }
        .alert(
            L10n.string("albums.remove_photos_failed_title"),
            isPresented: Binding(
                get: { albumMembershipFailureMessage != nil },
                set: { if !$0 { albumMembershipFailureMessage = nil } }
            )
        ) {
            Button(L10n.string("action.ok"), role: .cancel) { albumMembershipFailureMessage = nil }
        } message: {
            Text(albumMembershipFailureMessage ?? "")
        }
        .alert(
            L10n.string("albums.delete_failed_title"),
            isPresented: Binding(
                get: { albumDeleteFailureMessage != nil },
                set: { if !$0 { albumDeleteFailureMessage = nil } }
            )
        ) {
            Button(L10n.string("action.ok"), role: .cancel) { albumDeleteFailureMessage = nil }
        } message: {
            Text(albumDeleteFailureMessage ?? "")
        }
        .alert(
            "albums.cover_failed_title",
            isPresented: Binding(
                get: { albumCoverFailureMessage != nil },
                set: { if !$0 { albumCoverFailureMessage = nil } }
            )
        ) {
            Button(L10n.string("action.ok"), role: .cancel) { albumCoverFailureMessage = nil }
        } message: {
            Text(albumCoverFailureMessage ?? "")
        }
        .alert(
            albumActions.actionFailure?.title ?? "",
            isPresented: Binding(
                // The Add Photos sheet shows its own album failure while it is open.
                get: { albumActions.actionFailure != nil && addPhotosPicker == nil },
                set: { if !$0 { albumActions.clearActionFailure() } }
            )
        ) {
            Button(L10n.string("action.ok"), role: .cancel) {
                albumActions.clearActionFailure()
            }
        } message: {
            Text(albumActions.actionFailure?.message ?? "")
        }
        .alert(
            Text(exportFailureTitle ?? ""),
            isPresented: Binding(
                get: { exportFailureMessage != nil },
                set: {
                    if !$0 {
                        exportFailureTitle = nil
                        exportFailureMessage = nil
                    }
                }
            )
        ) {
            Button(L10n.string("action.ok"), role: .cancel) {
                exportFailureTitle = nil
                exportFailureMessage = nil
            }
        } message: {
            Text(exportFailureMessage ?? "")
        }
        .revertToOriginalFailedAlert(isPresented: revertFailedAfterViewerClosed) {
            revertFailedAfterViewerClosed = false
        }
    }

    private func handleDisappear() {
        memoryShare.cancel()
        searchDebounce.cancel()
        clearPendingSuggestionText()
        cancelVeilTasks()
        libraryRefresh.cancelBackupUploadRefresh()
        let changeMonitor = libraryChangeMonitor
        Task { await changeMonitor.stop() }
    }

    /// The map, People, Duplicates, photo viewer and notices share the native detail column.
    @ViewBuilder private var libraryCovers: some View {
        // Library Map route. Match the other library routes with a plain unavailable surface until the
        // location index contains a place; rendering an empty world map only adds visual noise.
        if selection == .map && mapAndPlacesEnabled {
            let locationIndex = OfflineLibraryManager.shared.locationIndex
            Group {
                if locationIndex.coordinates.isEmpty {
                    mapEmptyState
                } else {
                    LibraryMapScreen(
                        LibraryMapView(
                            index: locationIndex,
                            openingViewResetSignal: mapResetSignal,
                            thumbnail: { feed.memoryImage(for: $0) },
                            loadThumbnail: { await feed.cachedImage(for: $0) },
                            onSelectPhoto: { openPhotoByUID($0) },
                            onSelectCluster: { uids, coordinate in
                                showMapCluster(uids: uids, coordinate: coordinate)
                            }))
                }
            }
            .ignoresSafeArea(.container, edges: .vertical)
        }

        if selection == .people {
            PeopleScreen(
                model: people, search: model.smartSearch, thumbnail: portrait, openSettings: showPeopleSearchSettings
            ) {
                selection = .person($0.id.rawValue)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, topBarInset)
            .background(.background)
            .ignoresSafeArea(.container, edges: .vertical)
        }

        if selection == .duplicates, let duplicates {
            MacDuplicatesView(
                model: duplicates,
                thumbnailFeed: feed,
                topInset: topBarInset,
                route: $duplicatesRoute,
                confirmsMergeAll: $confirmsDuplicateMergeAll,
                item: { timelineModel.allLibraryItem(matching: $0) },
                libraryRevision: timelineModel.wholeLibraryContentRevision,
                onOpen: { openDuplicate($0, inGroup: $1, of: $2) }
            )
            .ignoresSafeArea(.container, edges: .vertical)
        }

        if showsMapClusterGrid {
            TimelineView(
                model: mapClusterModel,
                feed: feed,
                level: $level,
                gridFillOrder: .topLeading,
                initialViewportPlacement: .oldest,
                proxy: mapClusterGridProxy,
                routeScrollGeneration: mapClusterRouteGeneration,
                routeInitialScrollAnchor: nil,
                searchText: committedSearchText,
                isSearchPending: isCommittedSemanticSearchPending,
                semanticMatches: committedSemanticMatches,
                requiredUIDs: committedPeopleFilter?.photos ?? committedSuggestionMatches,
                pickedPerson: searchPerson?.rawValue,
                personTerms: committedPeopleFilter?.terms,
                selectionMode: selectionMode,
                media: backend,
                metadataProvider: backend,
                favoriteUIDs: favorites,
                isOffline: !networkMonitor.isOnline,
                dragOutProvider: backend,
                onDragOutFailed: { dragOutFailureMessage = $0.localizedMessage },
                allowsSelectionUpdates: { showsMapClusterGrid },
                onSelectionChange: { selectedUIDs = $0 },
                onProjection: retainVisibleSelection
            ) { item, items in
                openPhoto(item, items, proxy: mapClusterGridProxy)
            }
            .ignoresSafeArea(.container, edges: .vertical)
            .environment(\.gridTopBarInset, topBarInset)
            .transition(.opacity)
        }

        // Keep the viewer mounted during interactive dismissal so its pinch gesture remains active.
        if let viewerModel, zoom == nil || zoom?.interactive == true {
            let isGroup = viewerGroup(of: viewerModel) != nil
            let allowsSimilar = ViewerCollectionContext(filter: selection).allowsSimilarPhotos(
                inGroup: isGroup, showingOriginal: viewerModel.isShowingOriginal)
            PhotoViewerView(
                model: viewerModel,
                onClose: { closePhoto() },
                onPinchDismissBegan: beginInteractiveDismiss,
                onPinchDismissChanged: updateInteractiveDismiss,
                onPinchDismissEnded: { endInteractiveDismiss(shouldClose: $0) },
                isDismissing: zoom?.interactive == true,
                // A group of duplicates shows its photos in the filmstrip of the viewer.
                itemFilmstripLabel: viewerGroup(of: viewerModel)?.filmstripLabel,
                similarPhotos: allowsSimilar
                    ? model.smartSearch.map { search in
                        (timelineModel.wholeLibraryGridTimeline, search, { similarViewer = makeViewer($0, $1) })
                    } : nil,
                extraInfo: { item in
                    AnyView(
                        PeoplePhotoSection(
                            item: item, search: model.smartSearch, thumbnail: portrait,
                            picker: PersonContactPicker.present
                        ) { id in
                            if selection == .person(id.rawValue) {
                                closePhoto()
                            } else {
                                selection = .person(id.rawValue)
                            }
                        })
                }
            )
            .id(ObjectIdentifier(viewerModel))
            // Do not hide the view with opacity while dismissing. Keep it hit-testable so the gesture cannot
            // reach the grid behind it.
        }

        // Shared-element zoom overlay: a single image morphing between the cell and fullscreen.
        if let zoom { zoomOverlay(zoom) }

        uploadRefreshBanner

        UndoNoticeOverlay(notice: $undoNotice, bottomPadding: 64)
    }

    private var libraryDetail: some View {
        Group {
            if showsTemporalBrowser {
                TimelineTemporalBrowser(
                    projection: temporalProjection,
                    thumbnailFeed: feed,
                    coverImageLoader: temporalCoverImageLoader,
                    focusedYear: focusedTemporalYear,
                    onSelectYear: selectTemporalYear,
                    onOpenPhotos: { item, items in openPhoto(item, items, proxy: nil) }
                )
                .transition(.opacity)
            } else {
                TimelineView(
                    model: timelineModel,
                    feed: feed,
                    level: $level,
                    gridFillOrder: gridFillOrder,
                    proxy: gridProxy,
                    routeScrollGeneration: routeScrollGeneration,
                    routeInitialScrollAnchor: routeInitialScrollAnchor,
                    searchText: committedSearchText,
                    isSearchPending: isCommittedSemanticSearchPending,
                    semanticMatches: committedSemanticMatches,
                    requiredUIDs: committedPeopleFilter?.photos ?? committedSuggestionMatches,
                    collection: shownSmartCollection,
                    pickedPerson: searchPerson?.rawValue,
                    personTerms: committedPeopleFilter?.terms,
                    personRevoked: selection.personID != nil && people.shouldCloseDetail,
                    onRetryCollection: {
                        guard let id = selection.smartCollection else { return }
                        Task { await smartCollections.refresh(id, in: model.smartSearch) }
                    },
                    refinement: activeRefinement,
                    onClearRefinement: { applyRefinement(.all) },
                    selectionMode: selectionMode,
                    media: backend,
                    metadataProvider: backend,
                    favoriteUIDs: displayedFavorites,
                    isOffline: !networkMonitor.isOnline,
                    dragOutProvider: media,
                    onDragOutFailed: { dragOutFailureMessage = $0.localizedMessage },
                    emptyLibraryBackupAction: emptyLibraryBackupAction,
                    allowsSelectionUpdates: { [route = selection] in
                        selection == route && route.hasTimeline && !showsTemporalBrowser
                    },
                    onSelectionChange: { selectedUIDs = $0 },
                    onProjection: retainVisibleSelection,
                    contextMenuForPhotos: selection.personID == nil ? nil : peopleContextMenu,
                    onOpen: { item, items in
                        openPhoto(item, items, proxy: nil, followsReplacements: showsUnfilteredLibrary)
                    }
                )
                .environment(
                    \.gridTopAccessory,
                    GridTopAccessory(
                        height: onThisDayPlacement.gridTopAccessoryHeight(isShown: showsOnThisDayArea),
                        animationDuration: reduceMotion ? 0 : OnThisDayMotion.areaDuration,
                        revealItem: onThisDayPlacement.revealUID, revealSignal: onThisDayPlacement.revealSignal)
                )
                .transition(.opacity)
            }
        }
        .endSelectionOnPageChange(browsing: showsTemporalBrowser, person: searchPerson?.rawValue, perform: endSelection)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: temporalMode)
        .ignoresSafeArea(.container, edges: .top)
        .safeAreaInset(edge: .bottom) {
            // The empty library has its own button, and a status banner takes the card's place.
            if viewerModel == nil, showsUnfilteredLibrary, !selectionMode, !libraryBannerIsPresented,
                IntroductionLaunch.card(offersBackup: { offersBackup }, hasPeople: { false }) == .backup,
                case .loaded = timelineModel.gridState
            {
                IntroductionCard(card: .backup) {
                    model.selectedSettingsTab = .backup
                    openSettings()
                }
                .padding()
            }
        }
        .overlay {
            OnThisDayRevealHighlightView(highlight: onThisDayPlacement.highlight)
        }
        .overlay(alignment: .top) { onThisDayArea }
        .overlay(alignment: .top) {
            if viewerModel == nil {
                TopFrostBar(height: topBarInset + 12)
                    .opacity(gridLiveResizeActive ? 0 : 1)
                    .animation(.easeInOut(duration: 0.12), value: gridLiveResizeActive)
            }
        }
        .navigationTitle(viewerModel == nil ? title : "")
        .navigationSubtitle(viewerModel == nil ? shownSmartCollection?.hint ?? "" : "")
        .smartSearchToolbar(
            text: $searchText,
            scope: $searchScope,
            availableScopes: model.smartSearch?.availableSearchScopes ?? [.all],
            isEnabled: model.smartSearch?.snapshot.isSearchAvailable == true,
            isVisible: viewerModel == nil,
            placement: .toolbar,
            prompt: Text(L10n.string("search.prompt \(title)")),
            recentSearches: searchHistory.queries,
            suggestions: searchDiscovery.textSuggestions(
                content: searchDiscoveryContent,
                snapshot: model.smartSearch?.snapshot
            ).map {
                SmartSearchSuggestionItem(id: $0.id, title: $0.title, query: $0.query)
            },
            isUpdatingSuggestions: model.searchSuggestions.isRefreshing,
            onClearRecentSearches: clearSearchHistory,
            peopleTokens: $peopleTokens, peopleSearch: model.smartSearch, peopleThumbnail: portrait
        )
        .onSubmit(of: .search) { recordSearchHistory(searchText) }
        .onChange(of: searchScope) { _, scope in
            semanticQuery?.setScope(scope)
            recommitSuggestionTitle()
        }
        // Keep the native Liquid Glass toolbar. The real insets keep grid and viewer geometry aligned.
        .environment(\.gridTopBarInset, topBarInset)
        .onChange(of: PeopleModel.sourceID(model.smartSearch)) { oldSource, _ in
            guard oldSource != nil, searchPerson != nil else { return }
            clearSearch()
            semanticQuery = nil
        }
        .onChange(of: searchPerson) { _, _ in scheduleSearchCommit(searchText) }
        .onChange(of: semanticQuery?.isMissingPickedPerson(searchPerson) == true) { _, missing in
            if missing { peopleTokens = [] }
        }
        .onChange(of: searchText) { _, value in
            if searchPerson != nil
                || searchDebounce.shouldCommitFieldEdit(
                    value, committedText: committedSearchText,
                    selectedSuggestionOwnsText: committedSuggestion?.owns(searchText: value) == true)
            {
                scheduleSearchCommit(value)
            } else {
                clearPendingSuggestionText()
                semanticQuery?.clear()
            }
        }
    }

    /// Native upload menu for the system toolbar.
    private var uploadToolbarMenu: some View {
        Menu {
            Button("menu.upload_photos") { performUploadUIAction(.uploadPhotos, trigger: .toolbar) }
                .disabled(!uploadCoordinator.uploadCapabilities.canUpload)
            Button("menu.upload_folder") { performUploadUIAction(.uploadFolder, trigger: .toolbar) }
                .disabled(!uploadCoordinator.uploadCapabilities.canUpload)
            Divider()
            Button("menu.show_uploads") { performUploadUIAction(.showQueue, trigger: .toolbar) }
        } label: {
            Label("toolbar.upload", systemImage: "tray.and.arrow.up")
        }
        .help("toolbar.upload_menu_help")
        .accessibilityLabel("toolbar.upload")
        .popover(isPresented: $uploadCoordinator.isQueueVisible, arrowEdge: .top) {
            UploadQueuePanel(coordinator: uploadCoordinator)
        }
    }

    /// Native toolbar menu for actions on the selected album.
    private var albumActionsToolbarMenu: some View {
        Menu {
            Button(L10n.string("albums.add_photos_menu")) {
                guard case .album(let albumID, _) = selection else { return }
                addPhotosPicker = AlbumPhotoPickerModel(albumID: albumID, coordinator: albumActions)
            }
            .disabled(
                !AlbumPhotoPickerModel.isOffered(for: selection, coordinator: albumActions) || albumActions.isWorking
                    || isDeletingAlbum)
            Button(selectionMode ? L10n.string("action.done") : L10n.string("action.select")) {
                if selectionMode {
                    endSelection()
                } else {
                    selectionMode = true
                }
            }
            Divider()
            Button(L10n.string("albums.delete_action"), role: .destructive) {
                confirmDeleteAlbum = true
            }
            .disabled(isDeletingAlbum || !facade.albums.capabilities.canDelete)
        } label: {
            Label(L10n.string("albums.more_actions"), systemImage: "ellipsis")
                .labelStyle(.iconOnly)
        }
        .help(L10n.string("albums.more_actions"))
        .accessibilityLabel(L10n.string("albums.more_actions"))
    }

    /// Adds photos dropped on a sidebar album. The drop can land while another album change finishes; it waits for
    /// that change instead of losing the photos, and says so if the change does not finish.
    private func addDroppedPhotos(_ uids: [PhotoUID], to album: AlbumSummary) async {
        // Decide now whether the drag carried the selection: the add can wait, and the selection can change meanwhile.
        let droppedSelection = selectedUIDs.isEmpty || Set(uids) != selectedUIDs ? nil : selectedUIDs
        var waitedIntervals = 0
        while albumActions.isWorking, waitedIntervals < 300 {  // at most 30 seconds
            try? await Task.sleep(for: .milliseconds(100))
            waitedIntervals += 1
        }
        if let addition = await albumActions.addWithCatalog(uids, to: album.id) {
            // The toolbar's feedback: the added selection ends, unless the person selected something else meanwhile.
            if let droppedSelection, selectedUIDs == droppedSelection { endSelection() }
            await loadAlbums(afterAdding: addition)
        } else if albumActions.actionFailure == nil {
            albumActions.actionFailure = AlbumActionFailure(
                title: L10n.string("albums.add_failed_title"),
                message: L10n.string("albums.add_busy_message")
            )
        }
    }

    /// End pointer and checkmark selections together, including when leaving a page.
    private func endSelection() {
        activeGridProxy.clearSelection?()
        selectionMode = false
        selectedUIDs.removeAll()
    }

    /// Whether the shown album's own grid has loaded.
    private var isAlbumGridLoaded: Bool {
        guard case .album = selection else { return false }
        switch timelineModel.gridState {
        case .loaded, .empty: return true
        case .loading, .failed: return false
        }
    }

    /// Opens the shared name form.
    private func presentCreateAlbum() {
        guard albumActions.canCreate else { return }
        showCreateAlbum = true
    }

    /// Reuses one toolbar region for download progress or the Trash restore action.
    @ViewBuilder private var downloadActionItem: some View {
        if isExporting {
            exportProgressIndicator
            exportCancelButton
        } else if memoryShare.isPreparing {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(PhotoContextMenuAction.share.title)
            exportCancelButton(title: L10n.string("action.cancel"), action: memoryShare.cancel)
        } else if selection == .trash {
            Button {
                restoreSelected()
            } label: {
                if selectedUIDs.isEmpty {
                    Image(systemName: "arrow.uturn.backward")
                } else {
                    Label("\(selectedUIDs.count)", systemImage: "arrow.uturn.backward")
                }
            }
            .disabled(selectedUIDs.isEmpty || isTrashMutating)
            .help(L10n.string("contextmenu.restore"))
            .accessibilityLabel(
                selectedUIDs.isEmpty
                    ? "a11y.restore_selected_from_trash" : "a11y.restore_count_from_trash \(selectedUIDs.count)")
        } else {
            Button {
                downloadSelected()
            } label: {
                if selectedUIDs.isEmpty {
                    Image(systemName: "square.and.arrow.down")
                } else {
                    Label("\(selectedUIDs.count)", systemImage: "square.and.arrow.down")
                }
            }
            .disabled(selectedUIDs.isEmpty)
            .help(
                selectedUIDs.count > 1
                    ? "toolbar.download_count_photos_help \(selectedUIDs.count)" : "toolbar.download_original"
            )
            .accessibilityLabel(
                selectedUIDs.isEmpty
                    ? "a11y.download_selected_originals"
                    : "a11y.download_count_selected_originals \(selectedUIDs.count)")
        }
    }

    /// Determinate export progress paired with a separate cancellation control.
    private var exportProgressIndicator: some View {
        let pct = Int((exportFraction * 100).rounded())
        return ExportProgressRing(fraction: exportFraction)
            .help("export.progress_percent \(pct)")
            .accessibilityElement()
            .accessibilityLabel("export.progress_percent \(pct)")
    }

    private var exportCancelButton: some View {
        exportCancelButton(title: String(localized: "export.cancel"), action: cancelExport)
    }

    private func exportCancelButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: "xmark")
                .labelStyle(.iconOnly)
        }
        .help(title)
        .accessibilityLabel(title)
    }

    private var connectivityBannerState: LibraryConnectivityBannerState {
        .resolve(
            isOnline: networkMonitor.isOnline,
            didRecentlyRestoreConnection: networkMonitor.didRecentlyRestoreConnection
        )
    }

    private var libraryBannerIsPresented: Bool {
        LibraryActivityBannerPresentation.isPresented(
            connectivity: connectivityBannerState, hasRefreshMessage: libraryRefresh.message != nil,
            showsRefreshActivity: timelineModel.showsRefreshActivity,
            hasThumbnailWork: backgroundLibraryActivityActive,
            showsLibrary: viewerModel == nil && selection.hasTimeline)
    }

    private var uploadRefreshBanner: some View {
        let connectivityState = connectivityBannerState
        let hasUploadMessage = libraryRefresh.message != nil
        let message: String
        let visualState: LibraryActivityBannerState
        switch connectivityState {
        case .offline:
            message = L10n.string("library.title_offline")
            visualState = .offline
        case .connectionRestored:
            message = L10n.string("library.title_online_restored")
            visualState = .success
        case .hidden:
            message = libraryRefresh.message ?? "\(L10n.string("library.title_activity")) …"
            // While a refresh runs, the banner shows work, as before; the message decides the colour once it ends.
            switch hasUploadMessage && !libraryRefresh.isBusy ? libraryRefresh.tone : .working {
            case .success: visualState = .success
            case .failure: visualState = .failure
            case .working, nil: visualState = .working
            }
        }
        return LibraryActivityBannerOverlay(
            isPresented: libraryBannerIsPresented,
            message: message,
            state: visualState
        )
    }

    // MARK: - Zoom transition

    private struct MapClusterPresentation {
        let title: String
        let coordinate: CLLocationCoordinate2D
        let pager: PhotoLocationClusterPager
    }

    private struct ZoomTransition: Equatable {
        let item: PhotoItem
        let image: NSImage
        var cellFrame: CGRect
        var progress: CGFloat  // 1 = fullscreen, 0 = collapsed into the grid cell
        var interactive: Bool  // true = pinch-driven (the viewer is kept alive, invisible, behind this overlay)
    }

    @ViewBuilder private func zoomOverlay(_ z: ZoomTransition) -> some View {
        // The outer reader is the detail beside the sidebar and below the top bar. The inner layer covers the window
        // and uses its coordinates, to match the cell frames.
        GeometryReader { detail in
            let detailFrame = detail.frame(in: .global)
            GeometryReader { window in
                let origin = window.frame(in: .global).origin
                let contentRect = detailFrame.offsetBy(dx: -origin.x, dy: -origin.y)
                let full = ViewerZoomGeometry.aspectFitRect(mediaSize: z.image.size, in: contentRect)
                let p = max(0, min(1, z.progress))
                let frame = Self.lerpRect(z.cellFrame, full, p)
                let imageSize = ViewerZoomGeometry.aspectFillSize(
                    mediaSize: z.image.size, viewportSize: frame.size)
                ZStack {
                    ProtonColor.libraryViewerSurface.opacity(p)  // Reveals the grid as the photo shrinks.
                        .padding(.leading, contentRect.minX)  // Covers only the detail area.
                    Image(nsImage: z.image)
                        .resizable()
                        .frame(width: imageSize.width, height: imageSize.height)
                        .frame(width: frame.width, height: frame.height)
                        .clipped()
                        .position(x: frame.midX, y: frame.midY)
                }
            }
            .ignoresSafeArea()
        }
        .allowsHitTesting(false)
    }

    private static func lerpRect(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(
            x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
            width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
    }

    /// Open the viewer for a photo identified only by uid (a Map pin tap). Looks it up in the currently loaded
    /// library list and opens directly (no cell-zoom - the grid cell is behind the map / may be off-screen).
    private func openPhotoByUID(_ uid: PhotoUID) {
        let items = timelineModel.wholeLibraryItemsForViewer
        guard let item = timelineModel.allLibraryItem(matching: uid) else { return }
        openPhoto(item, items)
    }

    private func showMapCluster(uids: [PhotoUID], coordinate: CLLocationCoordinate2D) {
        let orderedUIDs = timelineModel.allLibraryUIDs(matching: Set(uids))
        let pager = PhotoLocationClusterPager(uids: Array(orderedUIDs.reversed()))
        guard let firstPage = pager.page(at: 0), !firstPage.uids.isEmpty else { return }
        endSelection()
        viewerModel = nil
        zoom = nil
        mapClusterPresentation = MapClusterPresentation(
            title: L10n.string("map.cluster_title"),
            coordinate: coordinate,
            pager: pager
        )
        mapClusterPageIndex = 0
        routeInitialScrollAnchor = nil
        loadMapClusterPage(firstPage.index)
    }

    private func loadMapClusterPage(_ index: Int) {
        guard let presentation = mapClusterPresentation,
            let page = presentation.pager.page(at: index)
        else { return }
        let items = timelineModel.allLibraryItems(matching: Set(page.uids))
        endSelection()
        mapClusterPageIndex = index
        mapClusterRouteGeneration += 1
        let sectionID = "map-cluster-\(mapClusterRouteGeneration)"
        Task {
            await mapClusterModel.showTransientItems(items, sectionID: sectionID)
        }
    }

    private func closeMapCluster() {
        endSelection()
        mapClusterPresentation = nil
    }

    private var backToLibraryHelp: String {
        if viewerModel == nil && selection.personID != nil { return L10n.string("people.title") }
        return String(localized: "toolbar.back_to_library")
    }

    private var showsMapClusterGrid: Bool {
        selection == .map && mapClusterPresentation != nil
    }

    private var activeGridProxy: GridProxy<PhotoUID> {
        mapClusterPresentation == nil ? gridProxy : mapClusterGridProxy
    }

    private func openPhoto(
        _ item: PhotoItem, _ items: [PhotoItem], proxy: GridProxy<PhotoUID>? = nil, followsReplacements: Bool = false,
        zoomsFromGrid: Bool = true
    ) {
        viewerFollowsReplacements = followsReplacements
        viewerHasNoGridSource = !zoomsFromGrid
        // Need the cell's on-screen frame and a thumbnail to fly; otherwise just open directly.
        let sourceProxy = proxy ?? activeGridProxy
        guard zoomsFromGrid, let cell = sourceProxy.windowFrameForItem?(item.uid),
            let img = feed.memoryImage(for: item.uid)
        else {
            viewerModel = makeViewer(item, items)
            return
        }
        zoom = ZoomTransition(item: item, image: img, cellFrame: cell, progress: 0, interactive: false)
        DispatchQueue.main.async {
            withAnimation(.spring(response: zoomOpenSpring.response, dampingFraction: zoomOpenSpring.damping)) {
                zoom?.progress = 1
            } completion: {
                viewerModel = makeViewer(item, items)
                zoom = nil
            }
        }
    }

    // MARK: Interactive pinch-to-dismiss

    /// Starts live dismissal toward the viewer's grid cell. Keeps the viewer mounted for gesture delivery.
    private func beginInteractiveDismiss() {
        // A new pinch supersedes an interactive dismissal. Preserve only a non-interactive open/close spring;
        // otherwise the gesture owns resolution.
        if let z = zoom, !z.interactive { return }
        guard let vm = viewerModel, let img = vm.image,
            let target = viewerReturnTarget(for: vm)
        else { return }
        zoom = ZoomTransition(item: target.item, image: img, cellFrame: target.cell, progress: 1, interactive: true)
    }

    /// Live pinch progress: 1 = fullscreen, 0 = collapsed into the cell.
    private func updateInteractiveDismiss(_ progress: CGFloat) {
        guard zoom?.interactive == true else { return }
        zoom?.progress = max(0, min(1, progress))
    }

    /// Fingers up: commit the close (fly the rest of the way into the cell) or spring back to fullscreen.
    private func endInteractiveDismiss(shouldClose: Bool) {
        guard zoom?.interactive == true else {
            // A photo without a visible cell has no zoom to finish.
            if shouldClose, similarViewer != nil, zoom == nil { closePhoto() }
            return
        }
        zoom?.interactive = false  // Allows the viewer to hide after the gesture ends.
        DispatchQueue.main.async {
            withAnimation(.spring(response: zoomCloseSpring.response, dampingFraction: zoomCloseSpring.damping)) {
                zoom?.progress = shouldClose ? 0 : 1
            } completion: {
                if shouldClose { viewerModel = nil }
                zoom = nil
            }
        }
    }

    private func closePhoto() {
        guard let vm = viewerModel else { return }
        // Fly back to the photo's ACTUAL cell. If it scrolled off-screen (user navigated), close
        // instantly rather than centre-scrolling (which made it always shrink into the middle).
        guard let img = vm.image, let target = viewerReturnTarget(for: vm) else {
            viewerModel = nil
            return
        }
        zoom = ZoomTransition(item: target.item, image: img, cellFrame: target.cell, progress: 1, interactive: false)
        DispatchQueue.main.async {
            withAnimation(.spring(response: zoomCloseSpring.response, dampingFraction: zoomCloseSpring.damping)) {
                zoom?.progress = 0
            } completion: {
                viewerModel = nil
                zoom = nil
            }
        }
    }

    private func viewerReturnTarget(for vm: PhotoViewerModel) -> (item: PhotoItem, cell: CGRect)? {
        // The Duplicates list covers the grid, so a viewer opened from it closes without a zoom into a hidden cell.
        // A viewer that did not open from a grid tile closes without a zoom, too.
        guard viewerGroup(of: vm) == nil, !viewerHasNoGridSource else { return nil }
        let preferredProxy = activeGridProxy
        for item in vm.gridReturnCandidates {
            if let cell = preferredProxy.windowFrameForItem?(item.uid) { return (item, cell) }
        }
        if mapClusterPresentation != nil {
            for item in vm.gridReturnCandidates {
                if let cell = gridProxy.windowFrameForItem?(item.uid) { return (item, cell) }
            }
        }
        return nil
    }

    private func makeViewer(
        _ item: PhotoItem, _ items: [PhotoItem], allowsVisibleDuplicateThumbnails: Bool = false
    ) -> PhotoViewerModel {
        let index = items.firstIndex(of: item) ?? 0
        let offline = OfflineLibraryManager.shared
        // Pending photos that are not in Proton yet open from Apple Photos; everything else from Proton.
        let media = self.media
        return PhotoViewerModel(
            items: items, index: index, feed: feed, media: media,
            streamer: media, metadataProvider: media,
            albumMembershipProvider: facade.albums,
            placeNameResolver: NativePlaceNameResolver.shared,
            hasKnownLocation: offline.locationIndex.hasKnownLocation,
            burstProvider: backend,
            previewCache: offline.previewCache,
            originalsCache: offline.originalsCache,
            allowsVisibleDuplicateThumbnails: allowsVisibleDuplicateThumbnails,
            editedOriginalProvider: backend as? any EditedPhotoOriginalProviding,
            editedPhotoReverter: facade.editedPhotoReverter,
            mutationAction: viewerMutationAction,
            isLibraryPage: { timelineModel.wholeLibraryTimeline.item(for: $0) != nil },
            onReverted: { main in
                // The edited photo moved to the Trash: it leaves the grid and the Duplicates screen at once, and the
                // refresh brings the restored original, a new library photo, into the grid.
                await timelineModel.commitTrash([main])
                if mapClusterPresentation != nil { await mapClusterModel.commitTrash([main]) }
                duplicates?.didTrashElsewhere([main.uid])
                refreshLibraryManually()
            },
            onRevertFailedAfterClose: { revertFailedAfterViewerClosed = true })
    }

    /// Shows local photos on their way to Proton in the whole-library grid.
    private func attachPendingGrid() {
        guard let session = model.pendingGrid else { return }
        session.attachFeed(
            timelineModel.feed, imageRequest: PhotoKitPlatformImages.request, fileThumbnails: folderMedia)
        // A replaced or retired session publishes an empty presentation when it closes. Only the session that the
        // connection shows may write into this timeline model.
        session.presenter.onChange = model.pendingPresentationHandler(for: session) { [timelineModel] presentation in
            timelineModel.setPendingPresentation(presentation)
        }
        timelineModel.setPendingPresentation(session.presenter.current)
        timelineModel.setPendingTrash(model.pendingTrash)
        session.setRemote(
            timelineModel.wholeLibraryTimeline, listedSince: timelineModel.wholeLibraryListingStartedAt)
    }

    /// Favorites as the app shows them: Proton favorites plus the intents of pending photos.
    private var displayedFavorites: Set<PhotoUID> {
        _ = model.pendingFavoriteRevision
        return model.pendingGrid?.displayedFavorites(favorites) ?? favorites
    }

    /// Nil while it is unknown whether anything is backed up.
    private var backupIsOff: Bool? {
        guard let photos = model.photoBackupController else { return nil }
        return photos.isEnabled ? false : model.backupController?.hasNoFolders
    }

    /// Backup can be turned on. Nil while it is unknown.
    private var offersBackup: Bool? { backupIsOff.map { $0 && model.backupController?.isAvailable == true } }

    /// The card is in the sidebar, so it needs the overview only while the sidebar shows next to a loaded library.
    private var offersPeopleCard: Bool {
        columnVisibility != .detailOnly && timelineModel.initialLibraryLoadState.isContentReady
            && IntroductionLaunch.card(offersBackup: { offersBackup }, hasPeople: { true }) == .people
    }

    private var emptyLibraryBackupAction: LibraryEmptyBackupAction? {
        model.backupController.map { backup in
            LibraryEmptyBackupAction(isAvailable: backup.isAvailable, isEnabled: backupIsOff != true) {
                model.selectedSettingsTab = .backup
                openSettings()
            }
        }
    }

    /// Pending files of the watched backup folders.
    private var folderMedia: PendingFolderMedia? {
        model.backupController.map { PendingFolderMedia(access: $0.pendingAccess) }
    }

    /// Viewer, export and drag-out media: pending photos from Apple Photos, every other photo from Proton.
    private var media: LocalPendingMediaRouter {
        LocalPendingMediaRouter(
            remote: backend, remoteVideo: backend, imageRequest: PhotoKitPlatformImages.request, files: folderMedia)
    }

    /// Takes photos that are not backed up yet out of the backup; they stay in Apple Photos. The deletion can
    /// be undone from the notice and with Edit > Undo.
    private func excludeFromBackup(_ deletion: PendingGridSession.Deletion) async -> Bool {
        guard let session = model.pendingGrid else { return false }
        let uids = deletion.uids
        let undo: @MainActor () -> Void = { [weak session] in
            guard let session else { return }
            Task { await session.restore(uids) }
        }
        return await session.delete(
            deletion,
            offerUndo: {
                undoManager?.registerUndo(withTarget: model) { _ in undo() }
                undoManager?.setActionName(L10n.string("pending.delete_notice"))
                undoNotice = UndoNoticeContent(
                    message: L10n.string("pending.delete_notice"), systemImage: "icloud.slash"
                ) { [undoManager] in
                    undoManager?.removeAllActions(withTarget: model)
                    undo()
                }
            },
            isCurrent: { session === model.pendingGrid && model.facade === facade }
        )
    }

    /// Registers this window's thumbnail feed with the shared offline-cache manager, so the Settings
    /// scene can delete the cache and read status. The thumbnail crawl is mandatory grid infrastructure,
    /// independent of the Offline Photo Library toggle.
    private func attachOfflineManager() {
        let manager = OfflineLibraryManager.shared
        manager.attach(feed: feed)
        model.configureSmartSearch(
            feedCore: feed.feedCore,
            primaryItems: timelineModel.wholeLibraryItemsForViewer,
            primaryAuthority: timelineModel.wholeLibraryInventoryAuthority,
            onPrimaryInventoryFailure: { timelineModel.reportInitialContentFailure() }
        )
    }

    // MARK: - Chrome

    /// Shared cross-platform presentation decision. It becomes settled for a rendered non-empty cache without
    /// waiting for network validation, while cached empty remains covered until Proton confirms it.
    private var librarySettled: Bool {
        guard timelineModel.initialLibraryLoadState.hasSettled else { return false }
        guard !libraryRefresh.isBusy else { return false }
        if case .loading = timelineModel.state { return false }
        return true
    }

    /// Lifts the launch veil after visible thumbnails render.
    /// Empty and failed libraries lift it immediately because they have no thumbnails to render.
    private func evaluateVeilLift() {
        guard !model.libraryReady else {
            cancelVeilTasks()
            return
        }
        guard librarySettled else {
            cancelVeilTasks()
            return
        }
        if timelineModel.allItems.isEmpty {
            restoreInitialSidebarVisibilityIfNeeded()
            cancelVeilTasks()
            model.markLibraryReady()
            return
        }

        guard renderedLibraryRevision == timelineModel.gridSourceRevision else {
            veilSettleTask?.cancel()
            veilSettleTask = nil
            return
        }
        let revision = timelineModel.gridSourceRevision
        veilSettleTask?.cancel()
        veilSettleTask = Task { @MainActor in
            if !restoredInitialSidebarVisibility, !initiallyShowsSidebar {
                // Give the initially mounted `.all` column one committed titlebar frame before closing it.
                // Without this frame AppKit does not establish the toolbar's traffic-light exclusion region.
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
            }
            restoreInitialSidebarVisibilityIfNeeded()
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled,
                librarySettled,
                renderedLibraryRevision == revision,
                timelineModel.gridSourceRevision == revision
            else { return }
            veilSettleTask = nil
            PhotoDiagnostics.shared.emit(
                "FirstContent",
                [
                    "event": "veilLift", "phase": "coldStart", "revision": "\(revision)",
                ])
            model.markLibraryReady()
        }
    }

    private func cancelVeilTasks() {
        veilSettleTask?.cancel()
        veilSettleTask = nil
    }

    private var title: String {
        if selection == .map, let mapClusterPresentation {
            return mapClusterPresentation.title
        }
        switch selection {
        case .all: return L10n.string("library.title")
        case .person: return people.title
        default: return selection.title
        }
    }

    private enum NavigationChromeState: Equatable {
        case route(String)
        case mapCluster(String)
        case viewer
    }

    private var navigationChromeState: NavigationChromeState {
        if viewerModel != nil {
            return .viewer
        }
        if selection == .map, let mapClusterPresentation {
            return .mapCluster(mapClusterPresentation.title)
        }
        return .route(title)
    }

    private var navigationChromeAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0)
    }

    private var backgroundLibraryActivityActive: Bool {
        OfflineLibraryManager.shared.isLibraryActivityActive
    }

    private func retryAfterConnectivityRestored() {
        if selection.hasTimeline {
            Task { await timelineModel.reloadAfterConnectionReturned() }
        }
        Task { await loadAlbums() }
        model.refreshLibrarySources()
        // The whole library, like the automatic start: the route open under the map may be an album, a tag or
        // Recently Deleted.
        OfflineLibraryManager.shared.restartLocationCrawl(
            items: timelineModel.wholeLibraryItemsForLocations, metadata: backend)
    }

    private var gridFillOrder: GridFillOrder {
        showsUnfilteredLibrary ? .library : .topLeading
    }

    /// Filters apply to the Mediathek only; albums and smart collections keep their own contents.
    private var activeRefinement: TimelineRefinement {
        selection == .all ? refinement : .all
    }

    // MARK: On This Day

    private var onThisDayAccount: OnThisDayAccount? { model.onThisDayAccount }

    /// What the library window shows, for the shared rule of when the area can show. The viewer is no reason: the
    /// area stays open under it, like on iPhone and iPad.
    private var onThisDayHostState: OnThisDayHostState {
        OnThisDayHostState(
            showsWholeLibrary: selection == .all,
            isSelecting: selectionMode,
            hasFilterOrSearch: searchPerson != nil
                || !committedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || committedSuggestionMatches != nil || activeRefinement.isActive,
            showsPhotoGrid: temporalMode == .allPhotos)
    }

    private var showsOnThisDayArea: Bool {
        onThisDayHostState.allowsArea && onThisDay.model?.isExpanded == true
    }

    /// What covers the library of this window, for the shared rule of `OnThisDayLibraryCover`. A window that is no
    /// longer the key window counts, too: another library window, another app or the Settings window came to the front.
    private var onThisDayCover: OnThisDayLibraryCover {
        OnThisDayLibraryCover(
            viewerShows: viewerModel != nil || duplicateViewerGroup != nil, presentationShows: windowShowsSheet,
            menuShows: windowShowsMenu, sceneIsInactive: !windowAppearsActive || scenePhase != .active)
    }

    /// The memories area below the toolbar and beside the sidebar. It takes real space: the rows move down by it.
    @ViewBuilder private var onThisDayArea: some View {
        if let model = onThisDay.model {
            OnThisDayLibraryArea(
                model: model,
                isShown: showsOnThisDayArea,
                cover: onThisDayCover,
                thumbnails: feed.feedCore,
                streamer: backend,
                placement: onThisDayPlacement,
                gridProxy: gridProxy,
                onOpen: { item, items in
                    openPhoto(item, items, proxy: nil, followsReplacements: true, zoomsFromGrid: false)
                    viewerModel?.canShowReplacement = { candidate in
                        !model.visibleViewerItems(in: [candidate]).isEmpty
                    }
                },
                onShare: { share, anchor in
                    guard let account = onThisDayAccount?.id, self.model.facade === facade else { return nil }
                    let originTimeline = timelineModel
                    return memoryShare.action(
                        for: share, at: anchor, backend: media, gate: MacAppProtection.shared.gate,
                        isCurrentWindow: { [weak originTimeline] in
                            onThisDayAccount?.id == account && self.model.facade === facade
                                && timelineModel === originTimeline && showsOnThisDayArea
                                && viewerModel == nil && duplicateViewerGroup == nil && !isExporting
                        },
                        isMenuVisible: { windowShowsMenu })
                },
                onHidden: { undoNotice = $0 }
            )
        }
    }

    private func removeHiddenViewerMemories() {
        guard let source = onThisDay.model, let viewer = viewerModel, viewer.canShowReplacement != nil else { return }
        switch source.viewerPageChange(in: viewer.items, current: viewer.index) {
        case .unchanged: break
        case .close: closePhoto()
        case .replace(let pages, let current): viewer.replacePages(pages, current: current)
        }
    }

    private func toggleOnThisDay() {
        guard let model = onThisDay.model else { return }
        if model.isExpanded { closeOnThisDay() } else { openOnThisDay() }
    }

    /// Opens the area. A link or a Shortcuts action can arrive in selection mode or with a filter or a search: those
    /// end first, so the area shows and its memories count as seen only when they are on screen.
    private func openOnThisDay(for route: AppRoute = .onThisDay) {
        guard let model = onThisDay.model else { return }
        onThisDayPlacement.highlight.clear()
        let blockers = onThisDayHostState.blockersToEndForRoute
        if blockers.selection { endSelection() }
        if blockers.filterOrSearch {
            clearSearch()
            applyRefinement(.all)
        }
        if blockers.overview {
            temporalMode = .allPhotos
            focusedTemporalYear = nil
        }
        model.open(for: route)
    }

    private func closeOnThisDay() {
        memoryShare.cancel()
        onThisDay.model?.close()
    }

    /// The grid shows the whole library without a search, a suggestion, or a filter.
    private var showsUnfilteredLibrary: Bool {
        selection == .all
            && searchPerson == nil
            && committedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && committedSuggestionMatches == nil
            && !activeRefinement.isActive
    }

    private var showsTemporalBrowser: Bool {
        temporalMode.showsBrowser(
            for: selection, searchText: committedSearchText, hasPerson: searchPerson != nil,
            refinement: activeRefinement)
    }

    /// A filter shows single photos, so it switches Years and Months to All Photos; choosing Years or Months again
    /// removes the filter (see `temporalModeBinding`). The picker and the zoom controls always match the grid.
    private var refinementBinding: Binding<TimelineRefinement> {
        Binding {
            refinement
        } set: { next in
            if next.isActive, temporalMode != .allPhotos {
                temporalModeBinding.wrappedValue = .allPhotos
            }
            applyRefinement(next)
        }
    }

    /// Every filter change starts a new reading position, like a search: a filtered grid opens at its newest
    /// result, and removing the filter returns the full library to its newest photo at the bottom.
    private func applyRefinement(_ next: TimelineRefinement) {
        guard next != refinement else { return }
        refinement = next
        routeInitialScrollAnchor = nil
        routeScrollGeneration += 1
    }

    /// Filter menu of the Mediathek, with the same entries as on iPhone and iPad.
    private var libraryFilterMenu: some View {
        Menu {
            LibraryRefinementMenuContent(refinement: refinementBinding, favoritesAvailable: favoritesLoaded)
        } label: {
            Label(
                L10n.string("library.filter"),
                systemImage: refinement.isActive
                    ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease"
            )
            .labelStyle(.iconOnly)
        }
        .help(refinement.localizedSummary)
        .accessibilityLabel(L10n.string("library.filter"))
        .accessibilityValue(refinement.localizedSummary)
    }

    private var temporalProjectionRequestID: String? {
        guard showsTemporalBrowser else { return nil }
        return "\(temporalMode.rawValue)|\(timelineModel.contentRevision)"
    }

    private var temporalModeBinding: Binding<TimelineTemporalMode> {
        Binding {
            temporalMode
        } set: { mode in
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                temporalMode = mode
                if mode != .months {
                    focusedTemporalYear = nil
                }
                if mode != .allPhotos {
                    applyRefinement(.all)
                }
            }
        }
    }

    private func rebuildTemporalProjection() async {
        let mode = temporalMode
        temporalProjection = .loading(mode: mode)
        guard showsTemporalBrowser else { return }
        let sections = currentTimelineSections
        do {
            let projection = try await TimelineTemporalProjection.build(
                mode: mode,
                sections: sections,
                calendar: Calendar.current
            )
            guard !Task.isCancelled, temporalMode == mode, showsTemporalBrowser else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                temporalProjection = projection
            }
        } catch is CancellationError {
            return
        } catch {
            temporalProjection = TimelineTemporalProjection(
                mode: mode,
                sections: [],
                calendar: Calendar.current
            )
        }
    }

    private func selectTemporalYear(_ year: TimelineTemporalYearGroup) {
        focusedTemporalYear = Calendar.current.component(.year, from: year.dateInterval.start)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            temporalMode = .months
        }
    }

    private func loadAlbums(
        afterChange token: String? = nil, afterAdding addition: AlbumActionCoordinator.Addition? = nil
    ) async {
        async let owned = albumActions.refreshCatalog(shared: false, afterChange: token, afterAdding: addition)
        async let shared: Void = albumActions.refreshSharedAlbums()
        if !favoriteState.observeLibraryToken(token, proven: token != nil) { await reloadFavorites() }
        _ = await (owned, shared)
    }

    // MARK: - Upload

    private func performUploadUIAction(_ action: UploadUIAction, trigger: UploadUITrigger) {
        DebugLog.log("[UploadUI] action=\(action.rawValue) trigger=\(trigger.rawValue)")
        switch action {
        case .uploadPhotos:
            presentUploadPhotos()
        case .uploadFolder:
            presentUploadFolder()
        case .showQueue:
            uploadCoordinator.isQueueVisible = true
        }
    }

    private func presentUploadPhotos() {
        memoryShare.cancel()
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .movie]
        panel.message = String(localized: "upload.choose_photos_message")
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        uploadCoordinator.chooseDestination(files: panel.urls)
    }

    private func presentUploadFolder() {
        memoryShare.cancel()
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "upload.choose_folder_message")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        uploadCoordinator.chooseDestination(folder: folder)
    }

    private var refreshHost: MacLibraryRefreshController.Host {
        MacLibraryRefreshController.Host(
            timelineModel: timelineModel,
            model: model,
            loadAlbums: { await loadAlbums(afterChange: $0) },
            scrollToItem: { gridProxy.scrollToItem?($0) }
        )
    }

    private func scheduleUploadRefresh(_ event: UploadCompletedEvent) {
        libraryRefresh.scheduleUploadRefresh(event, host: refreshHost)
    }

    /// A Merge All changes the library token many times; the change monitor then waits and refreshes once afterwards.
    @MainActor private func isMergingDuplicates() -> Bool {
        duplicates?.isMerging == true
    }

    private static let windowChanges = Publishers.MergeMany(
        [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
        ].map { NotificationCenter.default.publisher(for: $0) })

    /// Sample after AppKit finishes switching windows. Startup and later samples reach the monitor in order.
    private func reportWindowState() {
        let previous = windowReport
        windowReport = Task { @MainActor in
            await previous?.value
            await libraryChangeMonitor.setWindowInFront(NSApp.isActive && NSApp.keyWindow != nil)
        }
    }

    private func startLibraryChangeMonitor() async {
        // Coalesce with the timeline view's startup task, then seed monitoring with the token observed by the
        // shared cache validator. Starting earlier would consume a mutation during launch as a fresh baseline.
        await timelineModel.load()
        if timelineModel.initialLoadFailureReason == .scopeAccessLost {
            await model.recoverBackendAfterScopeAccessLoss()
            return
        }
        libraryRefresh.reconcileNewAssetThumbnails(
            timelineModel.takeInitialAuthoritativeAddedUIDs(), host: refreshHost)
        guard let provider = backend as? any LibraryChangeTokenProvider else { return }
        reportWindowState()
        await windowReport?.value
        guard !Task.isCancelled else { return }
        await libraryChangeMonitor.start(
            provider: provider,
            initialToken: timelineModel.initialLibraryChangeToken,
            holdRefresh: { await isMergingDuplicates() },
            onTerminal: { [model] _ in
                await model.recoverBackendAfterScopeAccessLoss()
            },
            onChange: {
                await libraryRefresh.performRemoteLibraryRefresh(host: refreshHost, monitor: libraryChangeMonitor)
            }
        )
    }

    private func scheduleLibraryRefreshAfterBackupUpload() {
        libraryRefresh.scheduleBackupUploadRefresh(
            host: refreshHost, passIsRunning: model.photoBackupController?.isSyncing ?? false)
    }

    private func refreshLibraryManually() {
        libraryRefresh.refreshManually(host: refreshHost)
    }

    /// Honest Map empty state, mirroring the iOS states and the standard macOS library empty surface.
    @ViewBuilder private var mapEmptyState: some View {
        let index = OfflineLibraryManager.shared.locationIndex
        MapEmptyStateView(MapEmptyState(isOnline: networkMonitor.isOnline, progress: index.scanProgress)) {
            // Scans the whole library again, like the automatic start and the iPhone map; the route left under
            // the map may hold only an album, a tag or Recently Deleted.
            OfflineLibraryManager.shared.restartLocationCrawl(
                items: timelineModel.wholeLibraryItemsForLocations, metadata: backend)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .librarySurfaceBackground()
    }

    // MARK: - Favorites / trash

    /// Gives `selection` one favorite direction through the shared order and reports a failed part.
    private func mutateFavorites(_ selection: Set<PhotoUID>) {
        let shown = displayedFavorites
        let pendingGrid = model.pendingGrid
        Task {
            let succeeded = await FavoriteState.setFavorite(
                selection, shown: shown,
                pending: pendingGrid.map { grid in { await grid.setFavorite($0, favorite: $1) } },
                remote: { try await backend.setFavorites($0, $1) }, state: { $0(&favoriteState) })
            if !succeeded { favoriteFailed = true }
        }
    }

    private func favoriteFailureAlert<Content: View>(_ view: Content) -> some View {
        view.alert(L10n.string("selection.favorite_failed"), isPresented: $favoriteFailed) {}
    }

    private func reloadFavorites(trashed: Set<PhotoUID> = [], isCurrent: () -> Bool = { true }) async {
        await FavoriteState.reload(
            trashed: trashed, read: { try? await backend.favoriteUIDs() }, isCurrent: isCurrent,
            state: { $0(&favoriteState) })
    }

    /// Indicates whether every selected photo is a favorite.
    private var selectedAllFavorited: Bool {
        let favorites = displayedFavorites
        return !selectedUIDs.isEmpty && selectedUIDs.allSatisfy { favorites.contains($0) }
    }

    /// Sets the single selected photo as the current album's cover (direct REST), then refreshes the album list
    /// so the sidebar cover updates. Keeps the selection (non-destructive).
    private func setSelectedAsAlbumCover(albumID: String) {
        guard selectedUIDs.count == 1, let uid = selectedUIDs.first, !isSettingAlbumCover else { return }
        isSettingAlbumCover = true
        Task {
            defer { isSettingAlbumCover = false }
            do {
                try await facade.albums.setAlbumCover(albumID: albumID, photoUID: uid)
                albumActions.ownedAlbumsDidChange()
                await loadAlbums()
            } catch {
                albumCoverFailureMessage = AlbumFailurePresentation.coverMessage(
                    for: error, text: libraryActionFailureText)
            }
        }
    }

    private func deleteCurrentAlbum() {
        guard case .album(let albumID, _) = selection, !isDeletingAlbum else { return }
        isDeletingAlbum = true
        Task {
            defer { isDeletingAlbum = false }
            do {
                try await facade.albums.deleteAlbum(albumID: albumID)
                albumActions.ownedAlbumsDidChange()
                endSelection()
                selection = .all
                await loadAlbums()
            } catch {
                albumDeleteFailureMessage = L10n.string("albums.delete_failed_message")
            }
        }
    }

    private func requestSelectedRemovalOrTrash() {
        if case .album = selection {
            confirmAlbumPhotoAction = true
        } else {
            trashSelected()
        }
    }

    private func removeSelectedFromCurrentAlbum() {
        guard case .album(let albumID, _) = selection,
            !selectedUIDs.isEmpty,
            !isTrashMutating
        else { return }
        let uids = Array(selectedUIDs)
        isTrashMutating = true
        Task {
            defer { isTrashMutating = false }
            do {
                try await facade.albums.removePhotos(uids, from: albumID)
                albumActions.ownedAlbumsDidChange()
                await timelineModel.select(selection)
                await loadAlbums()
                endSelection()
            } catch {
                albumMembershipFailureMessage = L10n.string("albums.remove_photos_failed_message")
            }
        }
    }

    @ToolbarContentBuilder
    private func duplicateViewerToolbar(_ viewerModel: PhotoViewerModel) -> some ToolbarContent {
        if let duplicates, let group = viewerGroup(of: viewerModel), group.model === duplicates {
            let uid = viewerModel.baseCurrent.uid
            let mergeTitle = duplicates.mergeTitle
            ToolbarItem(placement: .primaryAction) {
                Button {
                    closePhoto()
                    // The group is found at the tap: it can have split since the viewer opened.
                    Task { await duplicates.merge(containing: uid) }
                } label: {
                    Label(mergeTitle, systemImage: duplicates.mergeSymbol)
                        .labelStyle(.iconOnly)
                }
                .help(mergeTitle)
                .accessibilityLabel(mergeTitle)
                .disabled(!group.canMerge(containing: uid))
                .accessibilityIdentifier("duplicates.viewer.merge")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
    }

    private func openDuplicate(_ uid: PhotoUID, inGroup groupID: String, of list: ExactDuplicateReviewList?) {
        guard
            let opened = duplicates?.viewerItems(
                opening: uid, in: list, groupID: groupID, lookup: timelineModel.allLibraryItems(matching:))
        else { return }
        let viewer = makeViewer(
            opened.items[opened.index], opened.items, allowsVisibleDuplicateThumbnails: opened.group != nil)
        viewerFollowsReplacements = false
        viewerHasNoGridSource = false
        zoom = nil
        viewerModel = viewer
        duplicateViewerGroup = opened.group.map { DuplicateViewerGroup(viewer: viewer, context: $0) }
    }

    /// The group of duplicates that `viewer` shows. Nil for a viewer opened anywhere else, also after the viewer of a
    /// group closed and a new viewer took its memory.
    private func viewerGroup(of viewer: PhotoViewerModel) -> ExactDuplicatesModel.ViewerGroup? {
        guard let group = duplicateViewerGroup, group.viewer === viewer else { return nil }
        return group.context
    }

    /// Builds the Duplicates route for this account, or leaves it when the account cannot merge duplicates.
    private func installDuplicates() async {
        duplicates = model.makeDuplicatesModel(for: facade, thumbnails: feed.feedCore) { trashed, token in
            await commitDuplicateTrash(trashed, account: token)
        } refreshFavorites: { token in
            await reloadFavorites(isCurrent: { model.isCurrentDuplicatesAccount(token) })
        }
        if duplicates == nil, selection == .duplicates { selection = .all }
    }

    /// The finder already moved the copies to Recently Deleted; the library and its derived state stop showing them.
    private func commitDuplicateTrash(_ uids: [PhotoUID], account: ExactDuplicatesAccountLifetime.Token) async {
        guard model.isCurrentDuplicatesAccount(account) else { return }
        let locationOwner = OfflineLibraryManager.shared.captureLocationOwner()
        let trashed = Set(uids)
        await timelineModel.commitTrash(uids: trashed)
        guard model.isCurrentDuplicatesAccount(account) else { return }
        await OfflineLibraryManager.shared.reconcileLocations(
            items: timelineModel.wholeLibraryItemsForLocations,
            owner: locationOwner,
            metadata: backend,
            recrawlRestoredItems: false,
            isCurrent: { model.isCurrentDuplicatesAccount(account) }
        )
        guard model.isCurrentDuplicatesAccount(account) else { return }
        favoriteState.removeTrashed(trashed)
    }

    private func trashPhotos(_ request: TrashRequest) {
        guard request.facade === facade, !request.items.isEmpty, !isTrashMutating else { return }
        let closeViewer = request.closeViewer
        let items = request.items.filter { !$0.uid.isLocalPending }
        let uids = items.map(\.uid)
        isTrashMutating = true
        // The account configuration this trash belongs to; a later sign-in rejects its location clean-up.
        let locationOwner = OfflineLibraryManager.shared.captureLocationOwner()
        Task {
            defer { isTrashMutating = false }
            // A changed account ends the action with the same failure notice as a failed trash.
            @MainActor func facadeIsCurrent() -> Bool {
                guard model.facade === facade else {
                    trashActionFailureMessage = L10n.string("trash.delete_failed")
                    return false
                }
                return true
            }
            guard facadeIsCurrent() else { return }
            if items.count != request.items.count {
                guard let pending = request.pending, await excludeFromBackup(pending) else {
                    trashActionFailureMessage = L10n.string("trash.delete_failed")
                    return
                }
                if uids.isEmpty {
                    endSelection()
                    if closeViewer { closePhoto() }
                    return
                }
            }
            do {
                try await backend.trash(uids)
                guard facadeIsCurrent() else { return }
                await timelineModel.commitTrash(items)
                guard facadeIsCurrent() else { return }
                // A copy trashed in the viewer of a group, or anywhere else, leaves the Duplicates screen at once.
                duplicates?.didTrashElsewhere(uids)
                if mapClusterPresentation != nil { await mapClusterModel.commitTrash(items) }
                guard facadeIsCurrent() else { return }
                await OfflineLibraryManager.shared.reconcileLocations(
                    items: timelineModel.wholeLibraryItemsForLocations,
                    owner: locationOwner,
                    metadata: backend,
                    recrawlRestoredItems: false,
                    isCurrent: { model.facade === facade }
                )
                guard facadeIsCurrent() else { return }
                await reloadFavorites(trashed: Set(uids), isCurrent: { model.facade === facade })
                guard facadeIsCurrent() else { return }
                endSelection()
                if closeViewer { closePhoto() }
            } catch {
                DebugLog.log("trash: FAILED n=\(uids.count) - \(error)")
                trashActionFailureMessage = L10n.string("trash.delete_failed")
            }
        }
    }

    private func restorePhotos(_ items: [PhotoItem], closeViewer: Bool = false) {
        guard !items.isEmpty, !isTrashMutating else { return }
        let local = items.filter(\.uid.isLocalPending).map(\.uid)
        let items = items.filter { !$0.uid.isLocalPending }
        let uids = items.map(\.uid)
        isTrashMutating = true
        let restoredPendingGrid = model.pendingGrid
        // The account configuration this restore belongs to; a later sign-in rejects its location clean-up.
        let locationOwner = OfflineLibraryManager.shared.captureLocationOwner()
        Task {
            defer { isTrashMutating = false }
            if !local.isEmpty {
                // A photo deleted before upload goes back into the backup queue.
                guard await model.pendingGrid?.restore(local) == true else {
                    trashActionFailureMessage = String(localized: "alert.restore_failed_message")
                    return
                }
                if uids.isEmpty {
                    endSelection()
                    if closeViewer { closePhoto() }
                    return
                }
            }
            do {
                try await backend.restore(uids)
                let pendingRestore = await restoredPendingGrid?.restoreSources(ofRemote: uids)
                await timelineModel.commitRestore(items)
                await OfflineLibraryManager.shared.reconcileLocations(
                    items: timelineModel.wholeLibraryItemsForLocations,
                    owner: locationOwner,
                    metadata: backend,
                    recrawlRestoredItems: true
                )
                await reloadFavorites()
                if pendingRestore?.isReadable == false {
                    trashActionFailureMessage = String(localized: "alert.restore_failed_message")
                }
                endSelection()
                if closeViewer { closePhoto() }
            } catch {
                DebugLog.log("restore: FAILED n=\(uids.count) - \(error)")
                trashActionFailureMessage = String(localized: "alert.restore_failed_message")
            }
        }
    }

    private func emptyTrash() {
        let uids = Set(timelineModel.allItems.map(\.uid))
        let pending = timelineModel.pendingTrash.items.map(\.uid)
        guard selection == .trash, !uids.isEmpty || !pending.isEmpty, !isEmptyingTrash else { return }
        isEmptyingTrash = true
        Task {
            defer { isEmptyingTrash = false }
            do {
                // Photos deleted before upload only leave the list; they stay excluded and stay in Apple Photos.
                try await TrashEmptying.empty(
                    backend, pendingUIDs: pending,
                    removePending: { await model.pendingGrid?.removeFromTrashList($0) == true },
                    includesProtonTrash: !uids.isEmpty, checkingMergesWith: facade.exactDuplicates,
                    accountDataDirectory: facade.accountDataDirectory,
                    commit: { timelineModel.commitEmptyTrash(uids) },
                    recoverFromTrashFailure: { error in
                        DebugLog.log("empty-trash: FAILED n=\(uids.count) - \(error)")
                        await timelineModel.retry()
                    })
                endSelection()
            } catch {
                emptyPrompt = .failure(error)
            }
        }
    }

    private func retainVisibleSelection(in snapshot: TimelineSnapshot) {
        selectedUIDs = TimelineSnapshot.retainedSelection(selectedUIDs, in: snapshot)
    }

    private var selectedItems: [PhotoItem] {
        if mapClusterPresentation != nil {
            return mapClusterModel.allItems.filter { selectedUIDs.contains($0.uid) }
        }
        // The retained Core snapshot answers the whole-library selection without scanning every item on each
        // action. Filtered routes keep their active-route ordering and membership because their items can include
        // trash or album-only identities that are not present in the whole-library snapshot.
        return timelineModel.gridItems(matching: selectedUIDs)
    }

    private func scheduleSearchCommit(_ value: String) {
        if selection == .people || selection.personID != nil,
            searchPerson != nil || !MLSmartSearchQueryCoordinator.normalized(value).isEmpty
        {
            selection = .all
        }
        searchDebounce.cancel()
        if semanticQuery == nil, let smartSearch = model.smartSearch {
            semanticQuery = MLSmartSearchQueryCoordinator(
                lifecycle: smartSearch.lifecycleActor,
                initialScope: searchScope
            )
        }
        clearPendingSuggestionText()
        if searchPerson != nil {
            scheduleTextCommit(value)
            return
        }
        switch searchDiscovery.commitDecision(
            for: value, content: searchDiscoveryContent, snapshot: model.smartSearch?.snapshot, scope: searchScope)
        {
        case .structured(let suggestion):
            commitSuggestion(suggestion, text: value)
        case .deferUntilRefresh:
            // The menu delivers a click as plain text. While the suggestions are not current, the text and the
            // grid stay as they are; `resolvePendingSuggestionText` decides after the refresh or the deadline.
            searchDebounce.cancel()
            pendingSuggestionText = value
            pendingSuggestionDeadlineTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                resolvePendingSuggestionText(force: true)
            }
        case .text:
            scheduleTextCommit(value)
        case .savedRow(let saved):
            pendingSavedSuggestion = model.searchSuggestions.beginSavedSelection(saved)
            scheduleTextCommit(value)
        }
    }

    /// A chosen suggestion carries its exact result set. Commit it at once instead of debouncing and skip the
    /// semantic query for its display title.
    private func commitSuggestion(_ suggestion: TimelineSearchSuggestion, text value: String) {
        semanticQuery?.clear()
        if temporalMode != .allPhotos {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                temporalMode = .allPhotos
                focusedTemporalYear = nil
            }
        }
        routeInitialScrollAnchor = nil
        routeScrollGeneration += 1
        committedSuggestion = suggestion
        committedSearchText = value
        recordSearchHistory(suggestion.query)
        // A text commit that is still waiting must not overwrite this result set later.
        searchDebounce.cancel()
    }

    /// A suggestion's result set answers only the Smart Search scope. When the scope changes while the field shows
    /// a suggestion title, the title is committed again: another scope searches it as text, and Smart Search returns
    /// to the suggestion. Typed text needs nothing here; the semantic coordinator reruns it in the new scope.
    private func recommitSuggestionTitle() {
        let decision = searchDiscovery.commitDecision(
            for: searchText, content: searchDiscoveryContent, snapshot: model.smartSearch?.snapshot, scope: searchScope)
        let outcome = SmartSearchDiscoveryModel.scopeChangeCommit(
            suggestionAnswersText: activeCommittedSuggestion != nil, decision: decision)
        guard outcome.recommit else { return }
        // The scope change reran the title as text; a title that a suggestion owns must not run as a Smart Search
        // query while that suggestion is deferred.
        if outcome.clearsSemanticQuery { semanticQuery?.clear() }
        scheduleSearchCommit(searchText)
    }

    private func clearPendingSuggestionText() {
        pendingSuggestionDeadlineTask?.cancel()
        pendingSuggestionDeadlineTask = nil
        pendingSuggestionText = nil
        pendingSavedSuggestion = nil
    }

    private var savedSelectionRequest: SmartSearchDiscoveryScheduler.SavedSelectionRequest? {
        model.searchSuggestions.savedSelectionRequest(
            pendingSavedSuggestion, text: searchText, content: searchDiscoveryContent,
            snapshot: model.smartSearch?.snapshot, scope: searchScope)
    }

    private func resolvePendingSavedSuggestion() async {
        guard let request = savedSelectionRequest else { return }
        let decision = await model.searchSuggestions.resolveSavedSelection(request)
        guard !Task.isCancelled, request == savedSelectionRequest else { return }
        switch decision {
        case .resolved(let current):
            pendingSavedSuggestion = nil
            if !current.owns(searchText: searchText) { searchText = current.query }
            commitSuggestion(current, text: current.query)
        case .ended:
            pendingSavedSuggestion = nil
        case .waiting:
            break
        }
    }

    /// Decides a deferred search text as soon as the published suggestions are final for the kind that owned
    /// it, or at the deadline (`force`): a suggestion that owns it is committed, any other text runs as an
    /// ordinary search. The text is never erased.
    private func resolvePendingSuggestionText(force: Bool = false) {
        guard let pending = pendingSuggestionText else { return }
        let decision = searchDiscovery.commitDecision(
            for: pending, content: searchDiscoveryContent, snapshot: model.smartSearch?.snapshot, scope: searchScope)
        if case .deferUntilRefresh = decision, !force { return }
        clearPendingSuggestionText()
        guard pending == searchText else { return }
        if case .structured(let suggestion) = decision {
            commitSuggestion(suggestion, text: pending)
        } else {
            scheduleTextCommit(pending)
        }
    }

    private func scheduleTextCommit(_ value: String) {
        searchDebounce.cancel()
        semanticQuery?.update(query: value, person: searchPerson)
        if searchPerson == nil && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            committedSuggestion = nil
            committedSearchText = ""
            // Clearing the search returns the full timeline to its newest item.
            routeInitialScrollAnchor = nil
            routeScrollGeneration += 1
            searchDebounce.cancel()
            return
        }
        if temporalMode != .allPhotos {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                temporalMode = .allPhotos
                focusedTemporalYear = nil
            }
        }
        searchDebounce.schedule(after: .milliseconds(280)) {
            routeInitialScrollAnchor = nil
            routeScrollGeneration += 1
            committedSuggestion = nil
            committedSearchText = value
        }
    }

    /// Search-suggestion refresh and rebinding, split out of `body`: inline, these handlers exceed the
    /// type-checker's time budget for the main modifier chain.
    private func searchDiscoveryLifecycle<Content: View>(_ view: Content) -> some View {
        view
            .onChange(of: searchDiscoveryContent) { _, _ in rebindCommittedSuggestion() }
            .onChange(of: timelineModel.wholeLibraryInventoryAuthority) { _, _ in rebindCommittedSuggestion() }
            .onChange(of: model.smartSearch?.snapshot) { _, _ in rebindCommittedSuggestion() }
            .onChange(of: searchDiscovery.settledGeneration) { _, _ in
                rebindCommittedSuggestion()
                resolvePendingSuggestionText()
            }
            .onChange(of: ObjectIdentifier(searchDiscovery)) { _, _ in
                rebindCommittedSuggestion()
                resolvePendingSuggestionText()
            }
            // The first publish already decides a deferred title that no place or visual concept owned.
            .onChange(of: searchDiscovery.isCurrent(content: searchDiscoveryContent)) { _, _ in
                resolvePendingSuggestionText()
            }
            .onChange(of: searchText) { _, _ in updateSearchActivity() }
            .onChange(of: scenePhase) { _, _ in updateSearchActivity() }
            .onChange(of: windowAppearsActive) { _, _ in updateSearchActivity() }
            .onDisappear { searchHold.end() }
            .task(id: savedSelectionRequest) { await resolvePendingSavedSuggestion() }
            .task(id: searchDiscoveryTaskKey) {
                updateSearchActivity()
                model.searchSuggestions.update(
                    sections: currentTimelineSections,
                    timelineRevision: UInt64(truncatingIfNeeded: timelineModel.contentRevision),
                    favoriteUIDs: favorites,
                    coordinates: MapAndPlacesPolicy.suggestionCoordinates(
                        OfflineLibraryManager.shared.locationIndex.coordinates, enabled: mapAndPlacesEnabled),
                    smartSearch: model.smartSearch,
                    libraryIsSettled: librarySettled && !backgroundLibraryActivityActive,
                    cacheContentIsSettled: suggestionCacheContentReady,
                    firstPaintIsSettled: firstPaintContentReady,
                    inventoryAuthority: timelineModel.wholeLibraryInventoryAuthority,
                    inventoryAuthorityRevision: timelineModel.wholeLibraryInventoryAuthorityRevision,
                    placeRevision: mapAndPlacesEnabled ? OfflineLibraryManager.shared.locationIndex.placeRevision : nil,
                    locationEvidence: mapAndPlacesEnabled
                        ? OfflineLibraryManager.shared.locationIndex.placeEvidence() : nil
                )
            }
    }

    private func mapAndPlacesLifecycle<Content: View>(_ view: Content) -> some View {
        view.onChange(of: timelineModel.wholeLibraryLocationRevision) { _, _ in
            // The configuration this change belongs to. The task reads the newest library when it runs.
            let owner = OfflineLibraryManager.shared.captureLocationOwner()
            Task {
                await OfflineLibraryManager.shared.publishLocationInventory(
                    items: timelineModel.wholeLibraryItemsForLocations, owner: owner, metadata: backend,
                    isCurrent: { model.facade === facade }
                )
            }
        }
        .onChange(of: mapAndPlacesEnabled) { _, enabled in
            if enabled {
                viewerModel?.refreshPlaceNames()
                OfflineLibraryManager.shared.resumeMapAndPlaces(
                    items: timelineModel.wholeLibraryItemsForLocations, metadata: backend)
            } else {
                if selection == .map { selection = .all }
                OfflineLibraryManager.shared.pauseMapAndPlaces()
                Task { await NativePlaceNameResolver.shared.cancelPending() }
            }
        }
    }

    private func showPeopleSearchSettings() {
        model.selectedSettingsTab = .smartSearch
        openSettings()
    }

    private func stillShowsPersonPhotos(_ photos: Set<PhotoUID>) -> Bool {
        guard selection.personID != nil, !people.shouldCloseDetail else { return false }
        return photos.allSatisfy { gridProxy.containsItem?($0) == true }
    }

    private func peopleContextMenu(_ photos: Set<PhotoUID>) -> NSMenu? {
        let actions = people.actions(for: photos, stillShown: stillShowsPersonPhotos)
        guard !actions.isEmpty else { return nil }
        let menu = NSMenu()
        for action in actions {
            let item = NSMenuItem(
                title: action.title, action: #selector(PeopleMenuAction.performPeopleAction), keyEquivalent: "")
            let target = PeopleMenuAction(action)
            item.target = target
            item.representedObject = target
            item.image = NSImage(systemSymbolName: action.systemImage, accessibilityDescription: nil)
            menu.addItem(item)
        }
        return menu
    }

    private var shownSmartCollection: ShownSmartCollection? {
        if let id = selection.personID { return people.collection(for: id) }
        return selection.smartCollection.map(smartCollections.collection)
    }

    /// Leave an open collection if the device no longer offers it.
    private func smartCollectionLifecycle<Content: View>(_ view: Content) -> some View {
        view
            // The card reads the same overview as the People screen.
            .followPeople(
                people, route: offersPeopleCard && selection.personID == nil ? .people : selection,
                search: model.smartSearch
            ) {
                if selection.personID != nil { selection = .people }
            }
            .personSheets(people, thumbnail: portrait, picker: PersonContactPicker.present)
            .focusedSceneValue(
                \.peoplePhotoActions,
                selection.personID != nil && viewerModel == nil
                    ? people.actions(for: selectedUIDs, stillShown: stillShowsPersonPhotos) : nil
            )
            .onChange(of: model.smartSearch?.snapshot.isEnabled) { _, enabled in
                if enabled != true && selection.needsSmartSearch { selection = .all }
            }
            .task(id: selection.smartCollection) {
                await smartCollections.follow(selection.smartCollection, in: model.smartSearch)
            }
            .onChange(of: model.smartSearch?.snapshot.smartCollections ?? []) { _, available in
                if selection.isUnavailableSmartCollection(in: available) { selection = .all }
            }
    }

    /// An open library viewer follows a photo that the backup replaced, such as an edit in Apple Photos. Other
    /// routes keep their collection: the trash must never turn a deleted photo into its live edit, and a
    /// replacement need not match a search or a filter.
    private func viewerFollowLifecycle<Content: View>(_ view: Content) -> some View {
        view.onChange(of: timelineModel.pendingPresentation.revision) { _, _ in
            guard viewerFollowsReplacements, selection == .all else { return }
            let presentation = timelineModel.pendingPresentation
            startViewer?.followReplacements(presentation.replacements, in: presentation.snapshot)
        }
        .onChange(of: onThisDay.model?.hiddenMemories.hiddenUIDs) { _, _ in removeHiddenViewerMemories() }
        .onChange(of: onThisDay.model?.hiddenMemories.isUnknown) { _, _ in removeHiddenViewerMemories() }
        // Every path that closes or replaces the viewer of a group ends its group.
        .onChange(of: viewerModel.map(ObjectIdentifier.init)) { _, _ in
            if let group = duplicateViewerGroup, group.viewer == nil || group.viewer !== viewerModel {
                duplicateViewerGroup = nil
            }
        }
    }

    /// The search field of the Mac sits in the toolbar of the library window. A photo opened from its results stays
    /// part of the search, as on iOS. The search counts while the window appears active and is visible.
    private func updateSearchActivity() {
        searchHold.updateSearch(
            text: searchText, isShown: true, sceneIsActive: windowAppearsActive && scenePhase == .active)
    }

    private var searchDiscoveryTaskKey: String {
        SmartSearchDiscoveryScheduler.revisionKey(
            timelineRevision: UInt64(truncatingIfNeeded: timelineModel.contentRevision),
            favoriteUIDs: favorites,
            smartSearch: model.smartSearch,
            placeRevision: mapAndPlacesEnabled ? OfflineLibraryManager.shared.locationIndex.placeRevision : nil,
            inventoryAuthorityRevision: timelineModel.wholeLibraryInventoryAuthorityRevision
        ) + "|librarySettled:\(librarySettled)|thumbnailWork:\(backgroundLibraryActivityActive)"
            + "|cacheContentSettled:\(suggestionCacheContentReady)"
            + "|firstPaintSettled:\(firstPaintContentReady)"
            + "|mapAndPlaces:\(mapAndPlacesEnabled)"
    }

    private var suggestionCacheContentReady: Bool {
        favoritesLoaded && firstPaintContentReady
    }

    /// The saved rows carry no result set, so they need only the known library, not the favorites.
    private var firstPaintContentReady: Bool {
        timelineModel.initialLibraryLoadState.knownCount != nil
    }

    private var searchDiscoveryContent: SmartSearchContentIdentity {
        SmartSearchContentIdentity(
            timelineRevision: UInt64(truncatingIfNeeded: timelineModel.contentRevision),
            favoriteUIDs: favorites
        )
    }

    /// The committed suggestion while the committed text still shows its title.
    private var activeCommittedSuggestion: TimelineSearchSuggestion? {
        guard searchPerson == nil, let committedSuggestion,
            committedSuggestion.owns(searchText: normalizedCommittedSearchText)
        else { return nil }
        return committedSuggestion
    }

    /// Resolved result set of the committed suggestion while the committed text still shows its title. While the
    /// suggestions are not current the committed set stays; the grid intersects it with the current items.
    private var committedSuggestionMatches: Set<PhotoUID>? {
        guard let active = activeCommittedSuggestion else { return nil }
        switch searchDiscovery.rebind(
            active, content: searchDiscoveryContent, snapshot: model.smartSearch?.snapshot,
            activeFavorites: (currentTimelineSections, favorites),
            inventoryIsAuthoritative: timelineModel.wholeLibraryInventoryAuthority == .authoritative)
        {
        case .keep(let current): return current.matchingUIDs
        case .pending: return active.matchingUIDs
        // Nothing matches until `rebindCommittedSuggestion` runs: it clears a dropped concept, or commits any other
        // dropped title as ordinary text.
        case .drop: return []
        }
    }

    /// Keeps the committed suggestion current after a library change, a search availability change or a
    /// finished refresh. A suggestion that can no longer work is left; its title must not fall back to a lexical
    /// or semantic search while visual search is unavailable: only then is the field cleared. Any other
    /// suggestion that no longer exists keeps its text, which the user may have typed, as an ordinary search.
    private func rebindCommittedSuggestion() {
        guard let active = activeCommittedSuggestion, active.owns(searchText: searchText) else { return }
        switch searchDiscovery.rebind(
            active, content: searchDiscoveryContent, snapshot: model.smartSearch?.snapshot,
            activeFavorites: (currentTimelineSections, favorites),
            inventoryIsAuthoritative: timelineModel.wholeLibraryInventoryAuthority == .authoritative)
        {
        case .keep(let current):
            guard current != active else { break }
            committedSuggestion = current
            if !current.owns(searchText: normalizedCommittedSearchText) {
                // The title changed: the field, the committed text and the stored suggestion must agree, or
                // the grid would lose the suggestion and run the old title as text.
                searchDebounce.cancel()
                clearPendingSuggestionText()
                committedSearchText = current.query
                searchText = current.query
            }
        case .pending:
            break
        case .drop:
            let visualAvailable = SmartSearchDiscoveryModel.visualConceptsAvailable(model.smartSearch?.snapshot)
            if active.kind == .concept, !visualAvailable {
                clearSearch()
            } else {
                committedSuggestion = nil
                scheduleTextCommit(searchText)
            }
        }
    }

    private func clearSearch() {
        peopleTokens = []
        searchDebounce.cancel()
        clearPendingSuggestionText()
        semanticQuery?.clear()
        committedSuggestion = nil
        committedSearchText = ""
        searchText = ""
    }

    private var currentTimelineSections: [TimelineSection] {
        guard case .loaded(let sections) = timelineModel.state else { return [] }
        return sections
    }

    private func recordSearchHistory(_ rawQuery: String) {
        var next = searchHistory
        next.record(rawQuery)
        guard next != searchHistory else { return }
        searchHistory = next
    }

    private func clearSearchHistory() {
        searchHistory.clear()
    }

    private var searchPerson: FacePersonID? { peopleTokens.first?.id }

    private var committedPeopleFilter: MLPeopleQueryFilter? {
        semanticQuery?.personFilter(for: searchPerson)
    }

    private var normalizedCommittedSearchText: String {
        MLSmartSearchQueryCoordinator.normalized(committedSearchText)
    }

    private var isCommittedSemanticSearchPending: Bool {
        MLSmartSearchQueryCoordinator.isProjectionPending(
            semanticQuery, query: normalizedCommittedSearchText, person: searchPerson,
            hasCommittedSuggestion: committedSuggestionMatches != nil)
    }

    private var committedSemanticMatches: PhotoSearchMatches? {
        semanticQuery?.matches(forCommittedQuery: normalizedCommittedSearchText, person: searchPerson)
    }

    private func trashSelected() {
        let items = selectedItems
        requestTrash(items, closeViewer: false)
    }

    private func restoreSelected() {
        let items = selectedItems
        restorePhotos(items)
    }

    private func isShownForDeletion(_ request: TrashRequest, _ uid: PhotoUID) -> Bool {
        guard request.route == selection else { return false }
        if request.closeViewer { return viewerModel?.mutations.moveToTrashItem?.uid == uid }
        let showsGrid =
            selection == .map ? mapClusterPresentation != nil : selection.hasTimeline && !showsTemporalBrowser
        let proxy = selection == .map ? mapClusterGridProxy : gridProxy
        return viewerModel == nil && showsGrid && proxy.showsDeletionTargets && proxy.containsItem?(uid) == true
    }

    private func requestTrash(_ items: [PhotoItem], closeViewer: Bool) {
        guard !items.isEmpty else { return }
        let local = items.filter(\.uid.isLocalPending).map(\.uid)
        trashRequest = TrashRequest(
            title: L10n.deleteTitle(items: items), items: items, route: selection, closeViewer: closeViewer,
            burstMessage: closeViewer ? viewerModel?.mutations.burstMessage : nil,
            pending: local.isEmpty ? nil : model.pendingGrid?.prepareDeletion(local), facade: facade)
    }

    private func requestViewerTrash(_ viewer: PhotoViewerModel) {
        guard viewer.mutations.needsBurstReread else {
            viewer.requestTrashChange(requestTrash)
            return
        }
        viewer.rereadBurstForTrash { viewer in
            guard viewerModel === viewer else { return }
            if viewer.mutations.needsBurstReread {
                trashActionFailureMessage = L10n.string("trash.delete_failed")
            } else {
                viewer.requestTrashChange(requestTrash)
            }
        }
    }

    /// Applies detail controls at split-view scope. NavigationSplitView owns its default sidebar control so macOS
    /// places it in the sidebar's title-bar region, matching Apple Photos.
    private func synchronizedToolbar<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .toolbar { toolbarContent }
            // Keep one logical native toolbar group while its contents change. macOS can then morph the
            // system-supplied Liquid Glass shape instead of tearing down one capsule and mounting another.
            .animation(navigationChromeAnimation, value: navigationChromeState)
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            if selection.personID != nil {
                PersonTitle(model: people)
            } else {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12)
                    .contentTransition(.interpolate)
                    .accessibilityAddTraits(.isHeader)
                    // Refresh the native title's measurement and accessibility label when its text changes.
                    .id(title)
            }
        }
        .hidden(viewerModel != nil)
        .sharedBackgroundVisibility(.visible)

        ToolbarItem(placement: .navigation) {
            Button {
                if similarViewer != nil {
                    similarViewer = nil
                } else if viewerModel != nil {
                    closePhoto()
                } else if selection.personID != nil {
                    selection = .people
                } else {
                    closeMapCluster()
                }
            } label: {
                Label(L10n.string("toolbar.back"), systemImage: "chevron.left")
            }
            .help(
                similarViewer != nil ? L10n.string("toolbar.back") : backToLibraryHelp)
        }
        .hidden(viewerModel == nil && !showsMapClusterGrid && selection.personID == nil)
        .sharedBackgroundVisibility(.visible)

        if let viewerModel {
            // Apple-Photos centered two-line metadata in a pill: location/POI (or date) over the
            // secondary line. No vertical padding: the toolbar gives the pill the height of the other
            // glass groups and centers the text, so the pill never grows below them.
            ToolbarItem(placement: .principal) {
                let t = viewerTitle(viewerModel)
                VStack(spacing: 0) {
                    Text(t.line1)
                        .font(.system(size: 13, weight: .semibold))
                        .opacity(t.reservesLocationLine ? 0 : 1)
                        .lineLimit(1)
                    Text(t.line2)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .multilineTextAlignment(.center)
                .fixedSize()
                .padding(.horizontal, 16)
                // The system toolbar supplies the single glass background for the principal item.
            }
            duplicateViewerToolbar(viewerModel)
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    viewerModel.toggleInfo()
                } label: {
                    Label("toolbar.info", systemImage: viewerModel.showInfo ? "info.circle.fill" : "info.circle")
                        .labelStyle(.iconOnly)
                }
                .help("toolbar.info")
                .accessibilityLabel("toolbar.info")

                if isExporting {
                    exportProgressIndicator  // the download icon is replaced by the progress ring while exporting
                    exportCancelButton
                } else {
                    let downloadTitle =
                        viewerModel.hasBurstFilmstrip ? "toolbar.download_burst_zip" : "toolbar.download_original"
                    Button {
                        downloadViewerSelection(viewerModel)
                    } label: {
                        Label(LocalizedStringKey(downloadTitle), systemImage: "square.and.arrow.down")
                            .labelStyle(.iconOnly)
                    }
                    .help(LocalizedStringKey(downloadTitle))
                    .accessibilityLabel(LocalizedStringKey(downloadTitle))
                    .disabled(!viewerModel.canDownloadCurrentSelection)
                }

                if viewerMutationAction == .saveToLibrary {
                    saveToLibraryButton(uids: [viewerModel.current.uid]).disabled(!viewerModel.canActOnCurrent)
                } else {
                    let uid = viewerModel.mutations.libraryItem.uid
                    let _ = model.pendingFavoriteRevision
                    let favorite = model.pendingGrid?.pendingSnapshot.favoriteIntents[uid] ?? favorites.contains(uid)
                    let title: LocalizedStringKey = favorite ? "toolbar.remove_favorite" : "toolbar.favorite"
                    Button {
                        mutateFavorites([uid])
                    } label: {
                        Label(title, systemImage: favorite ? "heart.fill" : "heart")
                            .labelStyle(.iconOnly)
                    }
                    .help(title)
                    .accessibilityLabel(title)
                    .disabled(!viewerModel.canActOnCurrent)
                }

                if viewerMutationAction == .moveToTrash {
                    let uid = viewerModel.mutations.libraryItem.uid
                    AlbumAddButton(
                        coordinator: albumActions,
                        photoUIDs: [uid],
                        request: $albumAddRequest,
                        onAlbumsChanged: { Task { await loadAlbums() } },
                        onCompleted: { _ in viewerModel.loadAlbumMemberships(for: uid) }
                    )
                    .labelStyle(.iconOnly)
                    // A photo that is moving to the Trash cannot join an album.
                    .disabled(isTrashMutating || !viewerModel.canActOnCurrent)
                }

                Menu {
                    if viewerModel.hasLiveText {
                        Button {
                            viewerModel.liveTextHighlighted.toggle()
                        } label: {
                            Label(
                                viewerModel.liveTextHighlighted
                                    ? L10n.string("viewer.live_text_hide") : L10n.string("viewer.live_text_show"),
                                systemImage: "text.viewfinder"
                            )
                        }
                        Divider()
                    }
                    switch viewerMutationAction {
                    case .restore:
                        Button {
                            viewerModel.requestTrashChange(restorePhotos)
                        } label: {
                            Label(L10n.string("contextmenu.restore"), systemImage: "arrow.uturn.backward")
                        }
                        .disabled(viewerModel.mutations.trashItem == nil)
                    case .saveToLibrary:
                        Button {
                            saveToLibrary([viewerModel.current.uid])
                        } label: {
                            Label(
                                L10n.string("library.save_to_library"),
                                systemImage: PhotoContextMenuAction.saveToLibrary.systemImage)
                        }
                        .disabled(isSavingToLibrary)
                    case .moveToTrash:
                        Button(role: .destructive) {
                            requestViewerTrash(viewerModel)
                        } label: {
                            Label(L10n.string("action.delete"), systemImage: "trash")
                        }
                        .disabled(!viewerModel.mutations.canRequestMoveToTrash)
                    }
                } label: {
                    Label(L10n.string("albums.more_actions"), systemImage: "ellipsis")
                        .labelStyle(.iconOnly)
                }
                .help(L10n.string("albums.more_actions"))
                .accessibilityLabel(L10n.string("albums.more_actions"))
                .disabled(isTrashMutating || !viewerModel.canOpenActionsMenu(for: viewerMutationAction))
            }
        } else {
            // Click / ⌘-click / ⇧-click / drag-marquee select directly, while an album's native menu can
            // also make selection mode explicit. The toolbar is stable - the download (or restore) + trash actions
            // are always present and just enable when something is selected. The scene's hidden title-bar style
            // requires the route title to occupy the native navigation placement explicitly; a non-control Text
            // remains plain while reserving the expected leading toolbar width. The activity/offline indicator is
            // an unframed content overlay, not a toolbar item.
            // Apple toolbars have semantic regions: library commands use primaryAction, common view controls
            // occupy the principal center, and selection actions use secondaryAction alongside the system-owned
            // search field. Fixed spacers only separate independent primary commands.
            if case .album = selection {
                ToolbarItem(placement: .primaryAction) { albumActionsToolbarMenu }
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            if selection.personID != nil && !selectedUIDs.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    PersonPhotoActions(
                        model: people, selection: selectedUIDs, stillShown: stillShowsPersonPhotos,
                        completed: endSelection)
                }
            }
            if selection == .duplicates, let duplicates, duplicatesRoute.offersMergeAll(of: duplicates) {
                ToolbarItem(placement: .primaryAction) {
                    ExactDuplicatesMergeAllButton(
                        model: duplicates,
                        item: { timelineModel.allLibraryItem(matching: $0) },
                        libraryRevision: timelineModel.wholeLibraryContentRevision,
                        confirms: $confirmsDuplicateMergeAll)
                }
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            ToolbarItem(placement: .primaryAction) { uploadToolbarMenu }
            // Duplicates has no grid and no selection, so the switch between its lists replaces their controls.
            if selection == .duplicates {
                if let duplicates, duplicatesRoute.hasSimilar(in: duplicates) {
                    ToolbarItem(placement: .principal) {
                        ExactDuplicatesListPicker(model: duplicates, route: $duplicatesRoute)
                    }
                }
            } else {
                librarySelectionAndViewToolbarContent
            }
        }

        if viewerModel == nil,
            let mapClusterPresentation,
            mapClusterPresentation.pager.pageCount > 1
        {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    loadMapClusterPage(mapClusterPageIndex - 1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(mapClusterPageIndex == 0)
                Text("\(mapClusterPageIndex + 1)/\(mapClusterPresentation.pager.pageCount)")
                    .monospacedDigit()
                Button {
                    loadMapClusterPage(mapClusterPageIndex + 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(mapClusterPageIndex + 1 >= mapClusterPresentation.pager.pageCount)
            }
        }
    }

    @ToolbarContentBuilder private var librarySelectionAndViewToolbarContent: some ToolbarContent {
        if selection != .trash, !selection.isReadOnly {
            ToolbarItemGroup(placement: .secondaryAction) {
                downloadActionItem
                AlbumAddButton(
                    coordinator: albumActions,
                    photoUIDs: Array(selectedUIDs),
                    request: $albumAddRequest,
                    onAlbumsChanged: { Task { await loadAlbums() } },
                    onCompleted: { _ in endSelection() }
                )
                .labelStyle(.iconOnly)
                Button {
                    requestSelectedRemovalOrTrash()
                } label: {
                    Label(L10n.string("action.delete"), systemImage: "trash").labelStyle(.iconOnly)
                }
                // Command-Delete is the system-wide delete key equivalent. It opens the same confirmation
                // as the button, so no selection leaves the library without the user confirming it.
                .keyboardShortcut(.delete, modifiers: .command)
                .accessibilityLabel(L10n.deleteSelectionLabel(count: selectedUIDs.count))
                .disabled(selectedUIDs.isEmpty || isTrashMutating)
                .help(L10n.string("action.delete"))
                Button {
                    mutateFavorites(selectedUIDs)
                } label: {
                    Label(
                        selectedAllFavorited ? "toolbar.remove_favorite" : "toolbar.favorite_selected",
                        systemImage: selectedAllFavorited ? "heart.fill" : "heart"
                    )
                    .labelStyle(.iconOnly)
                }
                .disabled(selectedUIDs.isEmpty)
                .help(selectedAllFavorited ? "toolbar.remove_favorite" : "toolbar.favorite_selected")
                .accessibilityLabel(selectedAllFavorited ? "toolbar.remove_favorite" : "toolbar.favorite_selected")
                if case .album(let albumID, _) = selection {
                    Button {
                        setSelectedAsAlbumCover(albumID: albumID)
                    } label: {
                        Label("toolbar.set_album_cover", systemImage: "rectangle.badge.checkmark").labelStyle(.iconOnly)
                    }
                    .disabled(selectedUIDs.count != 1 || isSettingAlbumCover)
                    .help("toolbar.set_album_cover")
                    .accessibilityLabel("toolbar.set_album_cover")
                }
            }
        } else if selection.isReadOnly {
            // Shared albums live on another account's volume: download and Save to Library only.
            ToolbarItemGroup(placement: .secondaryAction) {
                downloadActionItem
                saveToLibraryButton(uids: selectedUIDs)
            }
        } else {
            ToolbarItemGroup(placement: .secondaryAction) {
                downloadActionItem
                Button {
                    emptyPrompt = .checking
                } label: {
                    Label(L10n.string("trash.empty_button"), systemImage: "trash.slash").labelStyle(.iconOnly)
                }
                .disabled(timelineModel.gridItems.isEmpty || isEmptyingTrash || isTrashMutating || emptyPrompt != nil)
                .help(L10n.string("trash.empty_button"))
                .accessibilityLabel(L10n.string("trash.empty_button"))
            }
        }
        ToolbarItemGroup(placement: .principal) {
            Picker("", selection: temporalModeBinding) {
                Text(L10n.string("library.view_years")).tag(TimelineTemporalMode.years)
                Text(L10n.string("library.view_months")).tag(TimelineTemporalMode.months)
                Text(L10n.string("library.view_all_photos")).tag(TimelineTemporalMode.allPhotos)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 260)
            .opacity(selection == .all ? 1 : 0)
            .allowsHitTesting(selection == .all)
            .accessibilityHidden(selection != .all)
        }
        // Its own item, so the pair renders as one grouped capsule like Apple Photos.
        ToolbarItem(placement: .principal) {
            ControlGroup {
                Button {
                    activeGridProxy.zoomOut?()
                } label: {
                    Label("toolbar.smaller_thumbnails", systemImage: "minus").labelStyle(.iconOnly)
                }
                .help("toolbar.smaller_thumbnails")
                .disabled(level >= 5 || temporalMode != .allPhotos)
                .accessibilityLabel("toolbar.smaller_thumbnails")
                Button {
                    activeGridProxy.zoomIn?()
                } label: {
                    Label("toolbar.larger_thumbnails", systemImage: "plus").labelStyle(.iconOnly)
                }
                .help("toolbar.larger_thumbnails")
                .disabled(level <= 0 || temporalMode != .allPhotos)
                .accessibilityLabel("toolbar.larger_thumbnails")
            }
        }
        ToolbarItem(placement: .principal) { aspectSquareToggleButton }
        if selection == .all {
            ToolbarItem(placement: .principal) { libraryFilterMenu }
            ToolbarItem(placement: .principal) {
                OnThisDayCalendarButton(
                    model: onThisDay.model, isVisible: windowAppearsActive, isAreaShown: showsOnThisDayArea
                ) { toggleOnThisDay() }
                // From Years or Months the button opens the area and returns to the photo grid itself.
                .disabled(!onThisDayHostState.canOpenFromControl)
                .accessibilityIdentifier("library.onThisDay")
            }
        }
    }

    /// Toggles thumbnail content fitting without changing grid geometry.
    /// Dense overview levels always use square cropping.
    private var aspectSquareToggleButton: some View {
        Button {
            gridContentMode = AspectSquareToggleModel.toggled(gridContentMode)
            activeGridProxy.setContentMode?(gridContentMode)
        } label: {
            Image(nsImage: AspectSquareToggleModel.image(for: gridContentMode))
        }
        .help(AspectSquareToggleModel.accessibilityLabel(for: gridContentMode))
        .accessibilityLabel(AspectSquareToggleModel.accessibilityLabel(for: gridContentMode))
        .disabled(level >= 4 || temporalMode != .allPhotos)  // overview and curated modes are square-only
    }

    private var viewerMutationAction: ViewerMutationAction {
        ViewerMutationPolicy.action(for: ViewerCollectionContext(filter: selection))
    }

    /// Copies photos from a shared album into the own library. The shared originals stay unchanged.
    private func saveToLibraryButton(uids: Set<PhotoUID>) -> some View {
        Button {
            saveToLibrary(Array(uids))
        } label: {
            if isSavingToLibrary {
                ProgressSpinner()
            } else {
                Label(
                    L10n.string("library.save_to_library"),
                    systemImage: PhotoContextMenuAction.saveToLibrary.systemImage
                )
                .labelStyle(.iconOnly)
            }
        }
        .disabled(uids.isEmpty || isSavingToLibrary)
        .help(L10n.string("library.save_to_library"))
        .accessibilityLabel(L10n.string("library.save_to_library"))
    }

    /// Reuses the view's single title-and-message alert: the body modifier chain has no room for another alert.
    private func saveToLibrary(_ uids: [PhotoUID]) {
        guard !uids.isEmpty, !isSavingToLibrary else { return }
        isSavingToLibrary = true
        Task { @MainActor in
            defer { isSavingToLibrary = false }
            do {
                let result = try await backend.saveToLibrary(uids)
                exportFailureTitle = L10n.string("library.save_to_library")
                exportFailureMessage = result.message
                if !result.saved.isEmpty { refreshLibraryManually() }
            } catch {
                if let message = LibraryActionFailureMessage.message(
                    for: error, action: .saveToLibrary, text: libraryActionFailureText)
                {
                    DebugLog.log("save to library failed: \(error)")
                    exportFailureTitle = L10n.string("library.save_to_library_failed")
                    exportFailureMessage = message
                }
            }
        }
    }

    /// Center-title metadata for the viewer top bar. `placeName` is the reverse-geocoded POI/location
    /// headline (nil until resolved or when the photo has no GPS); the filename fallback is best-effort
    /// (only populated while the Info panel is open).
    private func viewerTitle(_ vm: PhotoViewerModel) -> ViewerTitle {
        ViewerTitleFormatter.make(
            captureDate: vm.current.captureTime,
            index: vm.index,
            total: vm.items.count,
            locationName: mapAndPlacesEnabled ? vm.placeName : nil,
            locationIsResolving: mapAndPlacesEnabled && vm.isPlaceNameResolving,
            filename: vm.metadata?.filename
        )
    }

    // MARK: - Sidebar

    private func toggleSidebar() {
        // The system moves the sidebar with its own timing; the animation only asks it to move and not to jump.
        withAnimation { columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly }
    }

    private func restoreInitialSidebarVisibilityIfNeeded() {
        guard !restoredInitialSidebarVisibility else { return }
        restoredInitialSidebarVisibility = true
        guard !initiallyShowsSidebar else { return }

        // This is called only after the first content frame or a settled empty/error state. By then AppKit has
        // committed the `.all` mount. Drive the same native transition as a real sidebar toggle so AppKit also
        // establishes its titlebar navigation region; the launch cover and its 250 ms settle barrier hide it.
        withAnimation { columnVisibility = .detailOnly }
    }

    // MARK: - Download / export

    private struct ExportRequest {
        let items: [PhotoItem]
        let zipSuggestedName: String?
    }

    private func downloadSelected() {
        let items = selectedItems
        guard !items.isEmpty, !isExporting else { return }
        Task { @MainActor in
            let request = await makeExportRequest(
                for: items, preferredSeriesNameSource: items.count == 1 ? items[0] : nil)
            startOrConfirmExport(request)
        }
    }

    private func downloadViewerSelection(_ viewerModel: PhotoViewerModel) {
        let items = viewerModel.exportItemsForDownload
        guard !items.isEmpty, !isExporting else { return }
        Task { @MainActor in
            let request = await makeExportRequest(for: items, preferredSeriesNameSource: viewerModel.baseCurrent)
            startOrConfirmExport(request)
        }
    }

    private func startOrConfirmExport(_ request: ExportRequest) {
        guard !request.items.isEmpty, !isExporting else { return }
        if request.items.count > largeExportThreshold {
            pendingExportItems = request.items
            pendingExportZipName = request.zipSuggestedName
            confirmLargeExport = true  // confirm large multi-downloads before zipping
        } else {
            startExport(request.items, zipSuggestedName: request.zipSuggestedName)
        }
    }

    /// Expands a selected Proton burst/series title photo into all known members before export. This keeps the
    /// grid toolbar and viewer toolbar on the same E2EE-safe export path; only the item list and suggested ZIP
    /// filename are prepared here.
    @MainActor private func makeExportRequest(
        for sourceItems: [PhotoItem],
        preferredSeriesNameSource: PhotoItem?
    ) async -> ExportRequest {
        let result = await BurstExportExpansion.expand(
            sourceItems: sourceItems,
            preferredSeriesNameSource: preferredSeriesNameSource,
            burstGroupReader: { try await backend.burstGroup(containing: $0) }
        )

        let expanded: [PhotoItem]
        let expandedSingleSeries: Bool
        switch result {
        case .success(let items, let singleSeries):
            expanded = items
            expandedSingleSeries = singleSeries
        case .burstLoading:
            // Only the viewer's decision reports a burst that is still loading; `expand`
            // awaits every group read. Nothing failed, so the export does not start.
            return ExportRequest(items: [], zipSuggestedName: nil)
        case .cancelled:
            // A cancelled read (for example during sign-out) is quiet, like a cancelled
            // transfer in `performExport`: both use `LibraryActionFailureMessage`.
            return ExportRequest(items: [], zipSuggestedName: nil)
        case .burstReadFailed(let failedSources):
            // Reading the burst group failed, so nothing is exported; presenting only the tapped
            // photo as a successful export would silently lose the rest of the series.
            DebugLog.log("burst group read failed during export: \(failedSources.count) source(s)")
            exportFailureTitle = String(localized: "export.failed_title")
            exportFailureMessage = String(localized: "export.burst_load_failed")
            return ExportRequest(items: [], zipSuggestedName: nil)
        }

        let zipName: String?
        if expandedSingleSeries, expanded.count > 1, let source = preferredSeriesNameSource ?? sourceItems.first {
            zipName = await suggestedSeriesZipName(for: source)
        } else {
            zipName = nil
        }
        return ExportRequest(items: expanded, zipSuggestedName: zipName)
    }

    @MainActor private func suggestedSeriesZipName(for item: PhotoItem) async -> String {
        let meta = try? await backend.metadata(for: item.uid)
        let fallback = Self.defaultName(item, ext: Self.defaultExtension(item, metadata: meta))
        let filename = meta?.filename?.isEmpty == false ? meta?.filename : fallback
        let stem = URL(fileURLWithPath: filename ?? fallback).deletingPathExtension().lastPathComponent
        let safeStem = stem.isEmpty ? "EncryptedMemories" : stem
        return "\(safeStem)-\(String(localized: "export.series_zip_suffix")).zip"
    }

    /// Single entry point for launching an export, so the toolbar ring's menu has one task to cancel.
    private func startExport(_ items: [PhotoItem], zipSuggestedName: String? = nil) {
        exportTask?.cancel()
        // A Live Photo leaves as its still and its motion video, so it exports as an archive of both.
        let files = OutboundMedia.files(for: items).map(\.item)
        exportTask = Task { await performExport(files, zipSuggestedName: zipSuggestedName) }
    }

    /// Cancels the running download (from the toolbar ring's menu). `performExport` discards any partial ZIP.
    private func cancelExport() { exportTask?.cancel() }

    /// Coordinates destination selection and UI state; transfer and file work remain off the main actor.
    @MainActor private func performExport(_ items: [PhotoItem], zipSuggestedName: String?) async {
        // Pending photos export from Apple Photos, every other photo from Proton.
        let backend = self.media
        // Captures self only to push 0…1 onto the @State ring; the closure itself runs on the main actor.
        let onProgress: @Sendable (Double) -> Void = { p in Task { @MainActor in self.exportFraction = p } }

        // Show progress only after the user has selected a destination.
        let single = items.count == 1
        let dest: URL
        if single {
            let item = items[0]
            let meta = try? await backend.metadata(for: item.uid)
            let original = meta?.filename ?? Self.defaultName(item, ext: Self.defaultExtension(item, metadata: meta))
            // Without location, a RAW photo leaves as a JPEG, so the save panel suggests that name.
            let name =
                PrivacyExportPolicy.isEnabled()
                ? LocationSanitizedCopy.outputFilename(forOriginalName: original) : original
            guard let chosen = chooseSingleDestination(suggestedName: name) else { return }
            dest = chosen
        } else {
            // Stream multi-item exports into one archive, staging one SDK download at a time.
            guard let chosen = chooseZipDestination(suggestedName: zipSuggestedName) else { return }
            dest = chosen
        }

        // Keep the Powerbox grant active for the complete asynchronous export.
        let hasScopedAccess = dest.startAccessingSecurityScopedResource()
        defer {
            if hasScopedAccess {
                dest.stopAccessingSecurityScopedResource()
            }
        }

        // The transfer starts after destination selection, so progress can now become visible.
        let activity = LibraryRuntimeState.shared.beginActivity(.userTransfer)
        defer { activity.end() }
        exportFraction = 0
        withAnimation(.smooth(duration: 0.35)) { isExporting = true }
        defer {
            withAnimation(.smooth(duration: 0.3)) { isExporting = false }
            exportTask = nil
        }

        do {
            if single {
                try await OriginalExportWriter.writeSingle(
                    item: items[0], to: dest, provider: backend, onProgress: onProgress)
            } else {
                try await OriginalExportWriter.writeArchive(
                    items: items, to: dest, provider: backend, onProgress: onProgress)
            }
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        } catch {
            if let message = LibraryActionFailureMessage.message(
                for: error, action: .export, text: libraryActionFailureText)
            {
                let title = LibraryActionFailureMessage.exportTitle(for: error)
                if title != .lowDiskTitle { DebugLog.log("export failed: \(error)") }
                exportFailureTitle = libraryActionFailureText(title)
                exportFailureMessage = message
            }
        }
    }

    private func libraryActionFailureText(_ text: LibraryActionFailureMessage.Text) -> String {
        switch text {
        case .albumCover: String(localized: "albums.cover_failed_generic")
        case .export: String(localized: "export.failed_generic")
        case .lowDisk: String(localized: "export.low_disk_message")
        case .exportTitle: String(localized: "export.failed_title")
        case .lowDiskTitle: String(localized: "export.low_disk_title")
        }
    }

    private func chooseZipDestination(suggestedName: String? = nil) -> URL? {
        memoryShare.cancel()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName ?? "Encrypted Memories Export.zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func chooseSingleDestination(suggestedName: String) -> URL? {
        memoryShare.cancel()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    nonisolated private static func defaultName(_ item: PhotoItem, ext: String) -> String {
        let e = ext.isEmpty ? "jpg" : ext
        return "\(item.uid.nodeID.prefix(8)).\(e)"
    }

    nonisolated private static func defaultExtension(_ item: PhotoItem, metadata: PhotoMetadata?) -> String {
        // Resolve the extension from the filename, MIME type, or timeline media type.
        // No response header exists before the download starts.
        OriginalFileNaming.resolvedExtension(
            filename: metadata?.filename, mimeType: metadata?.mimeType, header: nil,
            fallbackMediaType: item.mediaType, isVideo: item.isVideo
        )
    }
}

private extension View {
    /// Applies a view-building function; keeps long modifier chains within the type-checker's budget.
    func applying<Transformed: View>(_ transform: (Self) -> Transformed) -> Transformed {
        transform(self)
    }
}

/// The viewer that shows a group of duplicates. It holds the viewer weakly and compares it by identity, so a viewer
/// opened elsewhere never shows the merge tools, even when it reuses the memory of a closed one. The actions find the
/// group of the photo on screen, because the group can split while the viewer is open.
private struct DuplicateViewerGroup {
    weak var viewer: PhotoViewerModel?
    let context: ExactDuplicatesModel.ViewerGroup
}
