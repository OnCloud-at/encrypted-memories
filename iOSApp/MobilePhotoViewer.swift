import AVFoundation
import AVKit
import AlbumCore
import AlbumsFeature
import Combine
import DesignSystemCore
import MLSearchCore
import MLSearchFeature
import MapUIKitAdapter
import MediaByteCache
import MediaCacheUIKitAdapter
import MediaFeedCore
import MediaLocationCore
import PhotoViewerCore
import PhotoViewerUIKitAdapter
import PhotosCore
import SwiftUI
import TimelineCore
import UIKit
import UploadCore
import VisionKit

/// Native full-screen photo/video viewer. Paging + chrome live here (pure presentation); the media decoding,
/// titles, video-playback and pinch-to-close semantics come from shared `PhotoViewerCore` and the shared
/// backend - no viewer business logic is reimplemented per platform.
struct MobilePhotoViewer: View {
    struct SimilarPhotoSource {
        let replaceMatches: (MobileViewerPresentation) -> Void
        let remove: (PhotoUID) -> Void
    }

    @AppStorage(AppSettingsKey.mapAndPlacesEnabled) private var mapAndPlacesEnabled =
        AppSettingsDefault.mapAndPlacesEnabled
    private var items: [PhotoItem] { pages.items }
    /// Changes whenever `items` changes, so the pager compares one number instead of the whole collection.
    @State private var itemsRevision = 0
    private let source: SimilarPhotoSource?
    @State private var matches: MobileViewerPresentation?
    @State private var showsMatches = false
    let context: ViewerCollectionContext
    let libraryModel: MobileLibraryModel
    let viewerRouter: MobileViewerRouter
    /// True for a library viewer: it follows a photo that the backup replaced, such as an edit in Apple Photos.
    let followsLibraryReplacements: Bool
    let memorySource: OnThisDayModel?
    /// A group of duplicates: the bottom bar keeps a copy and merges the group instead of the library actions.
    let duplicateGroup: ExactDuplicatesModel.ViewerGroup?
    @State private var pages: TimelineSnapshot

    @Environment(\.dismiss) private var dismiss
    @Environment(\.self) private var environment
    private let openPerson: (FacePersonID) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var index: Int
    /// The chrome state a tap chooses.
    @State private var chromeVisible = true
    @State private var chromeActivity = MobileViewerChromeActivity()
    /// The playback of the video page on screen.
    @State private var videoTransport: ViewerVideoTransport?
    @State private var videoStarts = VideoPlaybackStartPolicy()
    /// Whether the system put the media and the lower part side by side: the folded layout of a partly open device.
    @State private var arrangementSideBySide = false
    #if DEBUG
        @Environment(\.mobileViewerIsDividedForTesting) private var dividedArrangementForTesting
        @Environment(\.mobileViewerShareProbeForTesting) private var shareProbeForTesting
    #endif
    @State private var burstSelection = BurstSelectionModel()
    @State private var editedOriginal = EditedPhotoOriginalState()
    @State private var editedOriginalLookup = EditedPhotoOriginalLookup()
    @State private var revert = EditedPhotoRevertController()
    @State private var selection = MobileGridSelectionController()
    @State private var isRestoring = false
    @State private var showRestoreError = false
    @State private var showFavoriteError = false
    @State private var isSavingToLibrary = false
    @State private var saveToLibraryMessage: String?
    /// The page whose displayed still has recognized text, and whether that text is highlighted.
    @State private var liveTextUID: PhotoUID?
    @State private var liveTextHighlighted = false
    @State private var favoriteTask: Task<Void, Never>?
    @State private var favoriteRequestGeneration: UInt64 = 0
    @State private var restoreTask: Task<Void, Never>?
    @State private var restoreRequestGeneration: UInt64 = 0
    @State private var showInfo = false
    @State private var infoReshow: MobileViewerInfoReshow
    @State private var metadataLoadState: PhotoMetadataLoadState = .idle
    @State private var metadataRequestGeneration: UInt64 = 0
    @State private var activeInfoRun: MetadataTaskID?
    @State private var metadataReconnect: ConnectionLossWait.PublishedFailure?
    @State private var albumAddRequest: AlbumAddRequest?
    @State private var albumTitles: [String] = []
    @State private var isLoadingAlbumMemberships = false
    @State private var albumMembershipFailure: ViewerAlbumMembershipFailure?
    /// The title/info metadata request already resolves the authoritative link MIME type. Feed that
    /// result into the page router too, so a video mislabeled by incomplete timeline metadata switches to
    /// native playback instead of leaving the image page spinning forever.
    @State private var resolvedMediaKinds: [PhotoUID: MediaKind] = [:]
    @State private var titleMetadataState: ViewerTitleMetadataState = .resolving
    @State private var titleMetadataCoordinator: ViewerTitleMetadataCoordinator
    /// Ties the loaded series to its library page so an index change can never show the previous page's series.
    @State private var burstBaseUID: PhotoUID?
    /// Share and Delete can ask for a new burst read while the same page is open.
    @State private var burstReread: Task<Void, Never>?
    /// The presented "Select Favorites" mode of the current series.
    @State private var seriesModel: MobileSeriesFavoritesModel?
    /// Bounded, shared image loader for the pages (thumbnail to screen-bounded preview, off-main and cached).
    /// the shared `PhotoViewerUIKitAdapter` store, wired to the feed's RAM tier via a closure so the
    /// adapter never depends on a concrete feed type.
    @State private var imageStore: UIKitViewerImageStore
    /// Read access to the cached thumbnail of the shown Duplicates copy, which can lie outside the library.
    @State private var visibleThumbnail: VisibleThumbnailSession?

    init(
        items: [PhotoItem],
        startIndex: Int,
        context: ViewerCollectionContext,
        libraryModel: MobileLibraryModel,
        viewerRouter: MobileViewerRouter,
        showsInfoInitially: Bool = false,
        followsLibraryReplacements: Bool = false, source: SimilarPhotoSource? = nil,
        memorySource: OnThisDayModel? = nil,
        duplicateGroup: ExactDuplicatesModel.ViewerGroup? = nil,
        openPerson: @escaping (FacePersonID) -> Void
    ) {
        _showInfo = State(initialValue: showsInfoInitially)
        _infoReshow = State(
            initialValue: MobileViewerInfoReshow(
                isPhone: UIDevice.current.userInterfaceIdiom == .phone, showInfo: showsInfoInitially))
        self.source = source
        self.context = context
        self.libraryModel = libraryModel
        self.viewerRouter = viewerRouter
        self.followsLibraryReplacements = followsLibraryReplacements
        self.memorySource = memorySource
        self.duplicateGroup = duplicateGroup
        self.openPerson = openPerson
        let pages = TimelineSnapshot(trustingOrderOf: items)
        _pages = State(initialValue: pages)
        let start = min(max(startIndex, 0), max(items.count - 1, 0))
        _index = State(initialValue: items.isEmpty ? 0 : pages.index(of: items[start].uid) ?? 0)
        _titleMetadataCoordinator = State(
            initialValue: ViewerTitleMetadataCoordinator(
                metadataProvider: libraryModel.backend == nil ? nil : libraryModel.viewerMedia,
                placeNameResolver: NativePlaceNameResolver.shared
            ))
        let feed = libraryModel.thumbnailFeed
        let visibleThumbnail = duplicateGroup == nil ? nil : feed.map { VisibleThumbnailSession(feed: $0.feedCore) }
        if items.indices.contains(startIndex) { visibleThumbnail?.select(items[startIndex].uid) }
        _visibleThumbnail = State(initialValue: visibleThumbnail)
        // Seed/reuse the E2EE originals cache via the shared helper, injected as a closure so the viewer
        // adapter stays decoupled from the cache layer. When the preview of a photo fails, the viewer streams the original;
        // when that fails, or when the library no longer holds the photo, it reads this provider, which answers from
        // the cache first and stores an original that it had to download. A streamed original is not stored. Share and
        // export do not use this provider: they read the originals from the network.
        // Pending photos that are not in Proton yet open from Apple Photos; everything else from Proton.
        let media = libraryModel.viewerMedia
        let originalFetch: (@Sendable (PhotoUID) async throws -> Data)?
        if let backend = libraryModel.backend, let originals = libraryModel.originalsCache {
            let provider = EncryptedOriginalProvider(media: backend, cache: originals, policy: .persisting)
            originalFetch = { uid in
                if uid.isLocalPending { return try await media.originalData(for: uid) { _ in } }
                return try await provider.originalData(for: uid)
            }
        } else {
            originalFetch = nil
        }
        _imageStore = State(
            initialValue: UIKitViewerImageStore(
                thumbnailProvider: { feed?.memoryImage(for: $0) },
                cachedThumbnailProvider: { uid in
                    if let visibleThumbnail { return await visibleThumbnail.cachedImage(for: uid) }
                    return await feed?.cachedImage(for: uid)
                },
                media: media,
                previewOverride: libraryModel.viewerPreviews.preview,
                originalDataOverride: originalFetch))
    }

    var body: some View {
        ZStack {
            // Keep the start selection, unmount its pager and cancel its media work while covered.
            if showsMatches { Color.black.ignoresSafeArea() } else { viewer }
        }
        .onChange(of: libraryModel.pendingPresentation.revision) { _, _ in followLibraryReplacements() }
        .fullScreenCover(
            isPresented: $showsMatches, onDismiss: { matches = nil },
            content: {
                if let matches {
                    MobilePhotoViewer(
                        items: matches.items, startIndex: matches.index, context: matches.context,
                        libraryModel: libraryModel, viewerRouter: viewerRouter,
                        source: SimilarPhotoSource(replaceMatches: { self.matches = $0 }, remove: removeFromPages),
                        openPerson: openPerson
                    )
                    .id(matches.id)
                }
            })
    }

    private var viewer: some View {
        // Native bars inside the cover: the system owns the bar axis, edge, overflow and Liquid Glass, so the
        // viewer receives the iPhone Duo vertical layout and the iPad top-bar placement without app geometry.
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                // UIKit pager (UIPageViewController) instead of SwiftUI's page TabView, because rotation
                // must preserve the current page during the size transition.
                // The SwiftUI pager keeps its width-bound content offset and page size through a device rotation,
                // so the photo rotated displaced in a corner and snapped to centre only afterwards (a rebuild via
                // `.id` was a hard cut instead). UIPageViewController participates in the size transition and keeps
                // the current page centred through the whole rotation - the Photos-app behavior.
                MobileViewerPager(
                    pages: pages, revision: itemsRevision,
                    bottomInset: isDivided ? 0 : chromeLayoutProfile.stackedLowerPartHeight,
                    index: index, select: selectPage
                ) { photo, isCurrent in
                    // The page of an edited photo shows its original while the person asks for it.
                    let item = editedOriginal.displayed(photo)
                    MobileViewerPage(
                        item: item,
                        isCurrent: isCurrent,
                        resolvedMediaKind: resolvedMediaKinds[item.uid],
                        libraryModel: libraryModel,
                        imageStore: imageStore,
                        videoStarts: videoStarts,
                        liveTextHighlighted: isCurrent && liveTextHighlighted,
                        onLiveTextAvailable: { uid, available in
                            if available {
                                liveTextUID = uid
                            } else if liveTextUID == uid {
                                liveTextUID = nil
                                liveTextHighlighted = false
                            }
                        },
                        chromeVisible: chromeVisible,
                        onToggleChrome: { setChrome(visible: !chromeVisible) },
                        onShowChrome: { setChrome(visible: true) },
                        onTransportChange: { transport, isShown in
                            withAnimation(chromeAnimation) {
                                videoTransport = .current(videoTransport, after: transport, isShown: isShown)
                            }
                        },
                        onCloseRequested: {
                            if source != nil { viewerRouter.presentation = nil } else { dismiss() }
                        }
                    )
                    .id(item.uid)
                }
                .ignoresSafeArea(edges: mediaSafeAreaEdges)
            }
            // The Live Photo status sits on the media inside the safe area, below the navigation bar.
            .overlay(alignment: .topLeading) {
                if let item = currentBaseItem, LivePhotoMotionPolicy.acceptsPress(item: item) {
                    viewerBadge(.live)
                }
            }
            // The original of an edited photo is marked in the same place; such a photo is never a Live Photo.
            .overlay(alignment: .topLeading) {
                if let base = currentBaseItem, editedOriginal.isShowingOriginal(of: base.uid) {
                    viewerBadge(.original)
                }
            }
            // A series shows its photo count in the same place; a burst is never a Live Photo.
            .overlay(alignment: .topLeading) {
                if let seriesItems = currentSeriesItems {
                    viewerSeriesButton(count: seriesItems.count)
                }
            }
            // The filmstrip lies over the media, above the native bottom bar. In the folded layout the system puts the
            // filmstrip and the details on the other part of the display.
            .viewerArrangement(isSideBySide: $arrangementSideBySide) {
                viewerBottomAccessory.mobileControlVisibility(chromeVisible)
            } notice: {
                UndoNoticeOverlay(
                    notice: Binding(get: { libraryModel.undoNotice }, set: { libraryModel.undoNotice = $0 }),
                    bottomPadding: noticeBottomPadding)
            }
            .background { Color.black.ignoresSafeArea() }
            // The principal item draws both lines. A blank title string would render as quotation marks while
            // a known location resolves, so the reserved line is hidden by opacity instead, as on the Mac.
            .navigationTitle(viewerTitle.reservesLocationLine ? viewerTitle.line2 : viewerTitle.line1)
            .toolbarTitleDisplayMode(.inline)
            .toolbar { viewerToolbar }
            // The media background is always black; the bars keep light glyphs and titles over it.
            .toolbarColorScheme(.dark, for: .navigationBar, .bottomBar)
            // One tap fades both bars, the filmstrip and the home indicator together. The status bar stays: hiding it moves
            // the safe area, and the bar at the top with it.
            .background { MobileViewerBarFade(isVisible: chromeVisible, activity: chromeActivity) }
            .background {
                if chromeVisible, let videoTransport {
                    MobileViewerIdleHide(
                        transport: videoTransport, activity: chromeActivity, showsInfo: showInfo
                    ) { setChrome(visible: false) }
                }
            }
            .background { keyboardCommands }
        }
        // The app shell passes the brand tint into this cover. Bar glyphs over the photo keep the system's light
        // appearance, like the Photos app; the information inspector outside the stack keeps the brand tint.
        .tint(nil)
        .persistentSystemOverlays(chromeVisible ? .automatic : .hidden)
        .task {
            // Register the viewer's transient display cache with the shared memory governor (identity-keyed:
            // a newly opened viewer replaces the previous registration; the weak capture makes a dismissed
            // viewer's handler a no-op). Under `.minimal` the store purges every page except the visible one.
            UIKitMemoryPressureCoordinator.shared.attach(imageStore) {
                [weak imageStore] tier in
                imageStore?.applyMemoryPressure(scale: tier.budgetScale, purge: tier.requiresImmediatePurge)
            }
        }
        .task(id: currentBaseItem?.uid) {
            burstReread?.cancel()
            guard let currentBaseItem else { return }
            await loadBurst(for: currentBaseItem)
        }
        .task(id: metadataTaskID) {
            await resolveCurrentTitleMetadata()
        }
        .onChange(of: horizontalSizeClass) { _, _ in followWidthChange() }
        .onChange(of: showInfo) { _, isShown in
            followInfoChange(to: isShown)
            // A read that failed while the Info was closed gets its one silent repeat when the Info opens.
            if isShown, let uid = currentBaseItem?.uid,
                titleMetadataCoordinator.shouldReadAgainWhenInfoOpens(uid, metadataLoadState: metadataLoadState)
            {
                metadataLoadState = .loading
                metadataRequestGeneration &+= 1
            }
        }
        .onChange(of: mapAndPlacesEnabled) { _, _ in
            titleMetadataCoordinator.cancelAll()
            metadataRequestGeneration &+= 1
        }
        .onChange(of: memorySource?.hiddenMemories.hiddenUIDs, initial: true) { _, _ in removeHiddenMemories() }
        .onChange(of: memorySource?.hiddenMemories.isUnknown) { _, _ in removeHiddenMemories() }
        // A native inspector: a trailing column beside the media in regular iPad windows, the familiar sheet in
        // compact widths. The immersive viewer, its pager and its gestures stay mounted in both cases.
        .inspector(isPresented: $showInfo) {
            if let item = currentBaseItem {
                MobileViewerInfoSheet(
                    item: item,
                    metadataLoadState: metadataLoadState,
                    albumTitles: albumTitles,
                    canLoadAlbumMemberships: libraryModel.facade?.albums != nil,
                    isLoadingAlbumMemberships: isLoadingAlbumMemberships,
                    albumMembershipFailure: albumMembershipFailure,
                    placeName: mapAndPlacesEnabled ? titleMetadataState.resolution?.placeName : nil,
                    onRetry: { retryCurrentMetadata() },
                    onClose: { showInfo = false },
                    extraInfo: AnyView(
                        PeoplePhotoSection(
                            item: editedOriginal.displayed(item), search: libraryModel.smartSearch,
                            thumbnail: libraryModel.peopleThumbnail, picker: PersonContactPicker.present,
                            open: openPerson))
                ) {
                    if showInfo,
                        context.allowsSimilarPhotos(
                            inGroup: duplicateGroup != nil,
                            showingOriginal: editedOriginal.isShowingOriginal(of: item.uid)),
                        let feed = libraryModel.thumbnailFeed, let timeline = libraryModel.timeline,
                        let search = libraryModel.similarPhotoSearch
                    {
                        ViewerSimilarPhotosSection(
                            uid: item.uid, feed: feed.feedCore, library: timeline.wholeLibraryGridTimeline,
                            search: search, onOpen: openSimilarPhoto
                        )
                        .disabled(selection.isBusy)
                    }
                }
                .retryOnConnectionReturn(
                    after: infoReconnect, current: { infoReconnect }, retry: retryCurrentMetadata
                )
                .inspectorColumnWidth(min: 300, ideal: 360, max: 480)
                // A compact inspector is itself a sheet. Let it leave before presenting the viewer.
                .onDisappear(perform: presentMatches)
            }
        }
        .fullScreenCover(item: $seriesModel) { model in
            MobileSeriesFavoritesScreen(model: model, libraryModel: libraryModel)
        }
        .mobileSharePresentation(selection: selection)
        .mobileSelectionAlerts(
            selection: selection,
            shown: { { mutations?.moveToTrashItem?.uid == $0 } },
            onConfirmTrash: confirmMoveToTrash
        )
        .alert(String(localized: "viewer.restore_failed_title"), isPresented: $showRestoreError) {
            Button(L10n.string("action.ok"), role: .cancel) {}
        } message: {
            Text(String(localized: "viewer.restore_failed_message"))
        }
        .alert(String(localized: "viewer.favorite_failed_title"), isPresented: $showFavoriteError) {
            Button(L10n.string("action.ok"), role: .cancel) {}
        } message: {
            Text(String(localized: "viewer.favorite_failed_message"))
        }
        // Only the buttons end the confirmation: the controller, not the binding, decides what a tap does, so a
        // dismissal that SwiftUI reports before the button action can never cancel the confirmed revert.
        .alert(
            L10n.string("viewer.revert_original_title"),
            isPresented: Binding(get: { revert.isConfirming }, set: { _ in })
        ) {
            Button(L10n.string("viewer.revert_original_confirm"), role: .destructive) { confirmRevertToOriginal() }
            Button(L10n.string("action.cancel"), role: .cancel) { revert.cancel() }
        } message: {
            Text(L10n.string("viewer.revert_original_message"))
        }
        .revertToOriginalFailedAlert(isPresented: revert.showsFailure) { revert.dismissFailure() }
        .alert(
            saveToLibraryMessage ?? "",
            isPresented: Binding(
                get: { saveToLibraryMessage != nil },
                set: { if !$0 { saveToLibraryMessage = nil } }
            )
        ) {
            Button(L10n.string("action.ok"), role: .cancel) { saveToLibraryMessage = nil }
        }
        .albumActionFailureAlert(libraryModel.albumActions)
        .onChange(of: currentBaseItem?.uid) { _, uid in
            cancelViewerMutationPresentation()
            liveTextHighlighted = false
            visibleThumbnail?.select(uid)
            editedOriginal.pageChanged(to: uid)
            revert.pageChanged()
            lookUpEditedOriginal()
        }
        // The library may still load when the viewer opens; the photo on screen then asks as soon as it is ready.
        .onChange(of: editedOriginalProvider != nil) { _, available in
            if available, let provider = editedOriginalProvider { editedOriginalLookup.providerAvailable(provider) }
        }
        // A full-screen cover over the viewer, such as the series selection, ends the access of the shown copy.
        .onAppear { visibleThumbnail?.reopen(currentBaseItem?.uid) }
        .onAppear { lookUpEditedOriginal() }
        .onDisappear {
            burstReread?.cancel()
            cancelViewerMutationPresentation()
            titleMetadataCoordinator.cancelAll()
            visibleThumbnail?.end()
            editedOriginalLookup.cancel()
            // The viewer closed: a revert that ends later must not close or dismiss anything.
            // A failure goes to the host.
            revert.detach()
        }
        .animation(
            MobileViewerMotionPolicy.animation(.smooth(duration: 0.24), reduceMotion: reduceMotion),
            value: burstSelection.hasFilmstrip
        )
    }

    private var chromeAnimation: Animation? {
        MobileViewerMotionPolicy.chrome(reduceMotion: reduceMotion)
    }

    private func setChrome(visible: Bool) {
        withAnimation(chromeAnimation) { chromeVisible = visible }
    }

    /// The route filmstrip over the bottom of the media, and above it the time line of a video. It stays mounted while
    /// the chrome is hidden. The strip keeps its bounded UIKit collection view; it is not a bar item, so the system never
    /// moves it to a vertical bar.
    private var viewerBottomAccessory: some View {
        let profile = chromeLayoutProfile
        return VStack(spacing: 0) {
            if let videoTransport {
                MobileVideoTimeline(transport: videoTransport, isVisible: chromeVisible)
                    .padding(.horizontal, MobileViewerBottomLayout.horizontalPadding)
                    .transition(.opacity)
            }
            MobileViewerFilmstrip(
                items: items,
                selectedIndex: index,
                feed: libraryModel.thumbnailFeed,
                itemSide: profile.filmstripItemSide,
                allowsVisibleDuplicateThumbnails: duplicateGroup != nil,
                onSelect: selectPage
            )
            .frame(height: profile.filmstripHeight)
            .padding(.horizontal, MobileViewerBottomLayout.horizontalPadding)
            .padding(.top, profile.rowSpacing)
            .padding(.bottom, profile.bottomPadding)
            // The details fill the rest of the lower part and scroll when many albums or a large text size need
            // more room, so nothing reaches the fold.
            if let details = profile.details, let item = currentBaseItem {
                ScrollView {
                    MobileViewerDetailsSummary(
                        details: details,
                        item: item,
                        placeName: ViewerInfoLocation(
                            metadata: metadataLoadState.metadata,
                            placeName: titleMetadataState.resolution?.placeName,
                            mapAndPlacesEnabled: mapAndPlacesEnabled
                        ).placeName,
                        albumTitles: albumTitles
                    )
                    .padding(.horizontal, details.horizontalPadding)
                    .padding(.vertical, details.verticalPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .environment(\.colorScheme, .dark)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var isDivided: Bool {
        #if DEBUG
            if let dividedArrangementForTesting { return dividedArrangementForTesting }
        #endif
        return arrangementSideBySide
    }

    private var mediaSafeAreaEdges: Edge.Set {
        guard !isDivided else { return [] }
        // Only media extends under the vertical bar; a regular Info column keeps its own space.
        #if canImport(SwiftUI, _version: 8.0.85)
            if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone,
                let edge = environment.toolbarVerticalEdge, !(showInfo && horizontalSizeClass == .regular)
            {
                return [.vertical, edge == .leading ? .leading : .trailing]
            }
        #endif
        return .vertical
    }

    /// A notice stays above the filmstrip and the time line. In the folded layout the lower part fills its region.
    private var noticeBottomPadding: CGFloat {
        guard chromeVisible, !isDivided else { return 20 }
        let timelineHeight = videoTransport == nil ? 0 : MobileVideoTimeline.height
        return chromeLayoutProfile.stackedLowerPartHeight + timelineHeight + 12
    }

    private var isCompactLandscape: Bool { verticalSizeClass == .compact }
    /// A low or a wide window has room for every control in one row at the top. Only the filmstrip then lies over the
    /// bottom of the media.
    private var usesOneBar: Bool { isCompactLandscape || horizontalSizeClass == .regular }
    private var chromeLayoutProfile: ViewerChromeLayoutProfile {
        MobileViewerBottomLayout.profile(compactLandscape: isCompactLandscape, sideBySide: isDivided)
    }

    /// Native bar content. Close leads the navigation bar and the more-actions menu trails it; the per-photo
    /// actions are items with a symbol and a title, so the system can show either representation. They sit in the
    /// bottom bar, or beside the title when the window uses one bar. iPhone Duo moves both bars to the vertical edge.
    /// Photos and videos share this one toolbar, so paging never inserts or removes items.
    @ToolbarContentBuilder private var viewerToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) { viewerTitleView }
        viewerCloseItem
        let placement: ToolbarItemPlacement = usesOneBar ? .topBarTrailing : .bottomBar
        ToolbarItem(placement: placement) { viewerShareButton }
            .mobileVisibilityPriority(.high)
        if !usesOneBar { ToolbarSpacer(.flexible, placement: placement) }
        ToolbarItemGroup(placement: placement) {
            // Shared photos cannot carry the account's favorite tag; the context is fixed for the presentation.
            if context.allowsFavorites { viewerFavoriteButton }
            viewerAlbumButton
            viewerInfoButton
        }
        // Favorite, Album, and Info are the first to leave a compressed bar; the overflow menu keeps their titles.
        .mobileVisibilityPriority(.low)
        ToolbarSpacer(usesOneBar ? .fixed : .flexible, placement: placement)
        ToolbarItem(placement: placement) {
            if let duplicateGroup { duplicateMergeButton(duplicateGroup) } else { viewerMutationButton }
        }
        .mobileVisibilityPriority(.high)
        if usesOneBar { ToolbarSpacer(.fixed, placement: placement) }
        viewerMoreActions
    }

    /// Finds the current group at the tap, since it can split while the viewer is open.
    private func duplicateMergeButton(_ group: ExactDuplicatesModel.ViewerGroup) -> some View {
        let title = group.model.mergeTitle
        let uid = currentBaseItem?.uid
        return Button {
            guard let uid else { return }
            dismiss()
            Task { await group.model.merge(containing: uid) }
        } label: {
            Label(title, systemImage: group.model.mergeSymbol)
        }
        .disabled(!(uid.map { group.canMerge(containing: $0) } ?? false))
        .accessibilityLabel(title)
        .accessibilityIdentifier("duplicates.viewer.merge")
    }

    /// Close is the primary navigation control: it stays at the top of a vertical bar and never overflows.
    private var viewerCloseItem: some ToolbarContent {
        let title = source != nil ? L10n.string("toolbar.back") : String(localized: "viewer.close_a11y")
        return ToolbarItem(placement: .cancellationAction) {
            Button {
                dismiss()
            } label: {
                Label(title, systemImage: "chevron.left")
            }
            .accessibilityLabel(title)
            #if DEBUG
                // The system captures the menu when it opens. The fixture signals the lookup on the visible bar.
                .accessibilityIdentifier(
                    "viewer.originalAvailable",
                    isEnabled: MobileUITestLaunch.isRequested
                        && currentBaseItem.map { editedOriginal.canShowOriginal(of: $0.uid) } == true)
            #endif
        }
        .mobileVisibilityPriority(.high)
    }

    /// Starts an iOS 26 iPhone width change for `MobileViewerInfoReshow` and ends it after its settle time. The system
    /// can close Info about half a second after the width change; iOS 27 keeps Info in the new form itself.
    private func followWidthChange() {
        if #available(iOS 27.0, *) { return }
        guard let generation = infoReshow.widthClassDidChange() else { return }
        keepUsersInfo(after: generation)
        let widthChange = infoReshow.widthChanges
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard let wanted = infoReshow.widthChangeDidSettle(widthChange, showInfo: showInfo) else { return }
            showInfo = wanted
        }
    }

    private func followInfoChange(to isShown: Bool) {
        if #available(iOS 27.0, *) { return }
        guard let generation = infoReshow.showInfoDidChange(to: isShown) else { return }
        keepUsersInfo(after: generation)
    }

    /// Puts Info back to the user's state shortly after the latest event of a width change.
    private func keepUsersInfo(after generation: Int) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard let wanted = infoReshow.correction(checking: generation, showInfo: showInfo) else { return }
            showInfo = wanted
        }
    }

    /// The system overflow menu owns the ellipsis on iOS 27 (HIG: reserve the ellipsis for overflow). iOS 26 has
    /// no system overflow, so it keeps the app-owned ellipsis menu with the same actions.
    @ToolbarContentBuilder private var viewerMoreActions: some ToolbarContent {
        if #available(iOS 27.0, *) {
            ToolbarOverflowMenu {
                viewerActionMenu
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    viewerActionMenu
                } label: {
                    if selection.isBusy || isRestoring {
                        ProgressSpinner()
                    } else {
                        Label(String(localized: "viewer.more_actions_a11y"), systemImage: "ellipsis")
                    }
                }
                .disabled(currentBaseItem == nil || selection.isBusy || isRestoring)
                .accessibilityLabel(String(localized: "viewer.more_actions_a11y"))
            }
            .mobileVisibilityPriority(.low)
        }
    }

    private var viewerTitleView: some View {
        let title = viewerTitle
        return VStack(spacing: 1) {
            Text(verbatim: title.line1)
                .font(.headline)
                .opacity(title.reservesLocationLine ? 0 : 1)
            if !title.line2.isEmpty {
                Text(verbatim: title.line2)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(verbatim: title.accessibilityPosition ?? ""))
    }

    /// Shows the place and capture time. The place line stays reserved while a known location resolves.
    private var viewerTitle: ViewerTitle {
        guard let current = currentBaseItem else { return ViewerTitle(line1: "", line2: "") }
        return ViewerTitleFormatter.make(
            captureDate: current.captureTime,
            index: index,
            total: items.count,
            locationName: mapAndPlacesEnabled ? titleMetadataState.resolution?.placeName : nil,
            locationIsResolving: mapAndPlacesEnabled
                && titleMetadataState.shouldReservePlaceNameLine(
                    hasKnownLocation: libraryModel.locationIndex.hasKnownLocation(current.uid)
                ),
            filename: metadataLoadState.metadata?.filename,
            layout: chromeLayoutProfile.showsDetails ? .position : .dateAndPlace
        )
    }

    /// A media status badge leaves with the chrome and never steals paging, press or dismiss gestures.
    private func viewerBadge(_ badge: MobileViewerBadge) -> some View {
        badge
            .padding(16)
            .allowsHitTesting(false)
            .mobileControlVisibility(chromeVisible)
    }

    /// The Photos-style series control: the photo count with a disclosure chevron, in system Liquid Glass. It
    /// leaves with the chrome. Opening it shows every photo of the series in the "Select Favorites" mode.
    private func viewerSeriesButton(count: Int) -> some View {
        Button(action: openSeriesSelection) {
            HStack(spacing: 4) {
                Image(systemName: "square.stack.3d.down.right")
                Text(String(localized: "viewer.series_button \(count)"))
                Image(systemName: "chevron.right")
                    .imageScale(.small)
            }
            .font(.footnote.weight(.semibold))
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .mobileControlVisibility(chromeVisible)
        .accessibilityLabel(String(localized: "viewer.series_button \(count)"))
        .accessibilityHint(String(localized: "viewer.series_button_hint"))
        .accessibilityIdentifier("viewer.seriesButton")
    }

    private var viewerShareButton: some View {
        Button(action: shareCurrentItem) {
            if selection.isBusy {
                ProgressView()
            } else {
                Label(String(localized: "viewer.share_action"), systemImage: "square.and.arrow.up")
            }
        }
        .disabled(currentBaseItem == nil || selection.isBusy || shareDecision == .burstLoading)
        .accessibilityLabel(String(localized: "viewer.share_action"))
    }

    private var viewerFavoriteButton: some View {
        let uid = mutations?.libraryItem.uid
        let favorite = uid.map { libraryModel.displayedFavoriteUIDs.contains($0) } ?? false
        let busy = uid.map { libraryModel.favoriteMutationsInFlight.contains($0) } ?? false
        let favoriteLabel = MobileFavoriteLabel(isFavorite: favorite)
        return Button {
            guard let uid else { return }
            toggleFavorite(uid)
        } label: {
            if busy {
                ProgressView()
            } else {
                favoriteLabel
            }
        }
        .disabled(uid == nil || busy)
        .accessibilityLabel(favoriteLabel.title)
    }

    /// The grid's Add to Album button for the open photo. Only library photos can join an album.
    @ViewBuilder private var viewerAlbumButton: some View {
        if viewerMutationAction == .moveToTrash, let coordinator = libraryModel.albumActions {
            AlbumAddButton(
                coordinator: coordinator,
                photoUIDs: mutations.map { [$0.libraryItem.uid] } ?? [],
                request: $albumAddRequest,
                arrowEdge: .bottom,
                onAlbumsChanged: { libraryModel.noteAlbumsChanged() },
                // The more-actions menu lists the photo's albums; read them again after adding.
                onCompleted: { _ in metadataRequestGeneration &+= 1 }
            )
            .disabled(selection.isBusy)
        }
    }

    private var viewerInfoButton: some View {
        Button {
            showInfo = true
        } label: {
            Label(String(localized: "viewer.info_action"), systemImage: "info.circle")
        }
        .disabled(currentBaseItem == nil)
        .accessibilityLabel(String(localized: "viewer.info_action"))
    }

    /// Move to Trash in the library, Restore in Recently Deleted, Save to Library in a shared album: one slot,
    /// the shared mutation policy.
    private var viewerMutationButton: some View {
        let action = viewerMutationAction
        let title = viewerMutationTitle(action)
        return Button(role: action == .moveToTrash ? .destructive : nil, action: requestViewerMutation) {
            if isRestoring || isSavingToLibrary || selection.isTrashing {
                ProgressView()
            } else {
                Label(title, systemImage: viewerMutationSystemImage(action))
            }
        }
        .disabled(viewerMutationDisabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier("viewer.mutation")
    }

    private func viewerMutationTitle(_ action: ViewerMutationAction) -> String {
        switch action {
        case .moveToTrash: L10n.string("action.delete")
        case .restore: String(localized: "viewer.restore_action")
        case .saveToLibrary: L10n.string("library.save_to_library")
        }
    }

    private func viewerMutationSystemImage(_ action: ViewerMutationAction) -> String {
        switch action {
        case .moveToTrash: "trash"
        case .restore: "arrow.uturn.backward"
        case .saveToLibrary: PhotoContextMenuAction.saveToLibrary.systemImage
        }
    }

    @ViewBuilder
    private var viewerActionMenu: some View {
        if !albumTitles.isEmpty {
            Section(L10n.string("infopanel.albums")) {
                ForEach(ViewerChipIdentity.forTitles(albumTitles), id: \.id) { chip in
                    Label(chip.title, systemImage: "rectangle.stack")
                }
            }
        }
        Button {
            shareCurrentItem()
        } label: {
            Label(String(localized: "viewer.share_action"), systemImage: "square.and.arrow.up")
        }
        .disabled(currentBaseItem == nil || selection.isBusy || shareDecision == .burstLoading)

        if let base = currentBaseItem, editedOriginal.canShowOriginal(of: base.uid) {
            let showing = editedOriginal.isShowingOriginal(of: base.uid)
            Button {
                editedOriginal.toggle(base.uid)
            } label: {
                Label(
                    showing ? L10n.string("viewer.show_edited") : L10n.string("viewer.show_original"),
                    systemImage: showing ? "wand.and.rays" : "wand.and.rays.inverse"
                )
            }
        }

        if offersRevertToOriginal {
            Button {
                revert.request()
            } label: {
                Label(L10n.string("viewer.revert_original"), systemImage: "arrow.counterclockwise")
            }
            .disabled(revert.phase != .idle)
        }

        if currentBaseItem?.uid != nil, liveTextUID == currentBaseItem?.uid {
            Button {
                liveTextHighlighted.toggle()
            } label: {
                Label(
                    liveTextHighlighted ? L10n.string("viewer.live_text_hide") : L10n.string("viewer.live_text_show"),
                    systemImage: ViewerLiveText.systemImage
                )
            }
        }

        Divider()

        let action = viewerMutationAction
        Button(role: action == .moveToTrash ? .destructive : nil, action: requestViewerMutation) {
            Label(viewerMutationTitle(action), systemImage: viewerMutationSystemImage(action))
        }
        .accessibilityIdentifier("viewer.mutation")
        .disabled(viewerMutationDisabled)
    }

    private var viewerMutationAction: ViewerMutationAction {
        ViewerMutationPolicy.action(for: context)
    }

    private var viewerMutationDisabled: Bool {
        currentBaseItem == nil || isRestoring || isSavingToLibrary || selection.isBusy
            || (viewerMutationAction == .moveToTrash && mutations?.canRequestMoveToTrash != true)
    }

    private struct MetadataTaskID: Equatable {
        let uid: PhotoUID?
        let generation: UInt64
    }

    private var metadataTaskID: MetadataTaskID {
        MetadataTaskID(uid: currentBaseItem?.uid, generation: metadataRequestGeneration)
    }

    private var infoReconnect: ConnectionLossWait.PublishedFailure? {
        guard showInfo, activeInfoRun == metadataTaskID, let uid = mutations?.libraryItem.uid else { return nil }
        return ViewerInfoPublication.reconnectFailure(
            metadataLoadState: metadataLoadState, metadata: metadataReconnect, photo: uid,
            membership: albumMembershipFailure?.reconnect, libraryPhoto: uid)
    }

    private func resolveCurrentTitleMetadata() async {
        titleMetadataCoordinator.prepare(items: items, around: index)
        metadataLoadState = .idle
        metadataReconnect = nil
        albumTitles = []
        albumMembershipFailure = nil
        guard let item = mutations?.libraryItem else { return }
        let uid = item.uid
        titleMetadataState = titleMetadataCoordinator.state(for: uid)
        metadataLoadState = .loading
        let albums = libraryModel.facade?.albums
        let source = libraryModel.backend
        let connection = ConnectionLossWait.shared.restorationToken(for: uid)
        isLoadingAlbumMemberships = albums != nil
        let coordinator = titleMetadataCoordinator
        // A retry, a privacy change or an album change keeps the photo but starts a new run.
        let run = metadataTaskID
        // Only the visible Info for this read can request a silent repeat.
        let infoIsOpen: @MainActor @Sendable () -> Bool = {
            showInfo && metadataTaskID == run && mutations?.libraryItem.uid == uid
        }
        activeInfoRun = run
        await ViewerInfoPublication.run(
            metadata: { await coordinator.resolveForInfo(item, infoIsOpen: infoIsOpen) },
            memberships: { await Self.albumTitles(of: uid, in: albums) },
            isCurrent: { metadataTaskID == run && mutations?.libraryItem.uid == uid },
            publishMetadata: { applyMetadataResolution($0, for: uid) },
            publishMemberships: {
                applyAlbumMembershipResult($0, uid: uid, provider: albums, source: source, connection: connection)
            }
        )
    }

    private func applyMetadataResolution(_ resolution: ViewerTitleMetadataResolution, for uid: PhotoUID) {
        titleMetadataState = .resolved(resolution)
        metadataLoadState = resolution.metadataLoadState
        metadataReconnect = ConnectionLossWait.PublishedFailure(uid: uid, after: resolution.reconnectAfter)
        guard let metadata = resolution.metadata else { return }
        let resolvedKind = VideoContentSniffer.kind(mimeType: metadata.mimeType)
        if resolvedKind != .unknown {
            resolvedMediaKinds[uid] = resolvedKind
        }
    }

    private func retryCurrentMetadata() {
        guard let uid = currentBaseItem?.uid else { return }
        titleMetadataCoordinator.invalidate(uid)
        metadataRequestGeneration &+= 1
    }

    private static func albumTitles(
        of uid: PhotoUID, in repository: AlbumsRepository?
    ) async -> Result<[String], Error>? {
        guard let repository else { return nil }
        do {
            return .success(try await repository.albumMembershipTitles(for: uid))
        } catch {
            return .failure(error)
        }
    }

    @MainActor
    private func applyAlbumMembershipResult(
        _ result: Result<[String], Error>?, uid: PhotoUID, provider: (any PhotoAlbumMembershipProviding)?,
        source: (any Sendable)?, connection: ConnectionLossWait.RestorationToken?
    ) {
        isLoadingAlbumMemberships = false
        switch result {
        case .success(let titles):
            albumTitles = titles
            albumMembershipFailure = nil
        case .failure(let error):
            albumTitles = []
            albumMembershipFailure = ViewerAlbumMembershipFailure(
                uid: uid, cause: provider?.membershipReadFailureCause(error, source: source), connection: connection)
        case nil:
            albumTitles = []
            albumMembershipFailure = nil
        }
    }

    /// What Share carries for the shown page, from the shared viewer rule: the original of an
    /// edited photo while it is shown, the whole loaded series, or nothing yet.
    private var shareDecision: BurstExportExpansion.Result? {
        guard let base = currentBaseItem else { return nil }
        return burstSelection.viewerExportDecision(
            current: editedOriginal.displayed(base), page: base, belongsToPage: burstBelongsToCurrentPage)
    }

    private func shareCurrentItem() {
        guard libraryModel.backend != nil, let page = currentBaseItem, let result = shareDecision else { return }
        guard case .burstReadFailed = result else {
            share(result, for: page)
            return
        }
        rereadBurst(for: page) {
            if let result = shareDecision { share(result, for: page) }
        }
    }

    private func rereadBurst(for page: PhotoItem, then finish: @escaping @MainActor () -> Void) {
        burstReread?.cancel()
        burstReread = Task { @MainActor in
            guard !Task.isCancelled, currentBaseItem?.uid == page.uid else { return }
            await loadBurst(for: page)
            guard !Task.isCancelled, currentBaseItem?.uid == page.uid else { return }
            finish()
        }
    }

    private func share(_ result: BurstExportExpansion.Result, for page: PhotoItem) {
        switch result {
        case .success(let items, let expandedSingleSeries):
            let failureMessage = MobileViewerShareFailureText.message(
                for: items, expandedSingleSeries: expandedSingleSeries, resolvedKinds: resolvedMediaKinds)
            #if DEBUG
                shareProbeForTesting?.record(
                    .shared(nodeIDs: items.map(\.uid.nodeID), failureMessage: failureMessage))
            #endif
            let canShare: (@MainActor () -> Bool)? = memorySource.map { source in
                { [weak source] in source?.visibleViewerItems(in: [page]).isEmpty == false }
            }
            selection.startShare(
                items: items, backend: libraryModel.viewerMedia,
                failureMessage: failureMessage, canShare: canShare)
        case .burstReadFailed:
            // Nothing leaves the app for a burst the viewer could not read completely.
            let message = String(localized: "viewer.share_burst_load_failed")
            #if DEBUG
                shareProbeForTesting?.record(.burstReadFailed(message: message))
            #endif
            selection.actionError = MobileSelectionError(message: message)
        case .burstLoading:
            // The filmstrip has not settled yet; the Share control is dimmed while this
            // window lasts, so a share that still arrives is refused without an alert.
            #if DEBUG
                shareProbeForTesting?.record(.burstUnsettled)
            #endif
        case .cancelled:
            break
        }
    }

    private var mutations: ViewerMutationPolicy? {
        currentBaseItem.map {
            ViewerMutationPolicy(page: $0, burst: burstSelection, belongsToPage: burstBelongsToCurrentPage)
        }
    }

    private func requestViewerMutation() {
        guard let mutations, let item = mutations.trashItem else { return }
        switch viewerMutationAction {
        case .moveToTrash:
            if mutations.needsBurstReread {
                rereadBurst(for: item) {
                    if self.mutations?.needsBurstReread == true {
                        selection.actionError = MobileSelectionError(message: L10n.string("trash.delete_failed"))
                    } else {
                        prepareViewerTrash()
                    }
                }
            } else {
                prepareViewerTrash()
            }
        case .restore:
            restore(item)
        case .saveToLibrary:
            saveToLibrary(item)
        }
    }

    private func prepareViewerTrash() {
        guard let mutations, let item = mutations.moveToTrashItem else { return }
        selection.selected = [item.uid]
        selection.requestTrash(in: libraryModel, items: [item], burstMessage: mutations.burstMessage)
    }

    /// Copies the shared photo into the own library. The result message confirms the copy or names the failure.
    private func saveToLibrary(_ item: PhotoItem) {
        guard !isSavingToLibrary else { return }
        isSavingToLibrary = true
        Task { @MainActor in
            let result = await libraryModel.saveToLibrary([item.uid])
            isSavingToLibrary = false
            saveToLibraryMessage = result?.message ?? L10n.string("library.save_to_library_failed")
        }
    }

    /// The command shows for an edited photo with a proven original, in the own library, when a backend reverts.
    private var offersRevertToOriginal: Bool {
        guard let base = currentBaseItem else { return false }
        return EditedPhotoRevertController.isAvailable(
            canRevert: editedOriginal.canRevert(base.uid),
            mutationAction: viewerMutationAction,
            hasReverter: libraryModel.editedPhotoReverter != nil)
    }

    /// The person confirmed. The controller starts the revert once, whatever the number of taps.
    private func confirmRevertToOriginal() {
        guard let base = currentBaseItem, let original = editedOriginal.original(of: base.uid),
            let reverter = libraryModel.editedPhotoReverter
        else { return revert.cancel() }
        let libraryModel = libraryModel
        revert.confirm(
            perform: {
                try await libraryModel.revertEditedPhoto(main: base, original: original, using: reverter)
                // The screen behind the viewer must hear of the revert although the viewer may be gone by then, so
                // this belongs here and not in `onSuccess`, which only closes the viewer.
                noteCompletedMutation(uid: base.uid)
            },
            onSuccess: { dismiss() },
            onFailureAfterClose: { [viewerRouter] in viewerRouter.noteRevertFailedAfterViewerClosed() })
    }

    private func noteCompletedMutation(uid: PhotoUID) {
        viewerRouter.noteCompletedMutation(uid: uid)
        source?.remove(uid)
    }

    private func confirmMoveToTrash(_ request: MobileLibraryModel.TrashRequest) {
        selection.performTrash(request, in: libraryModel) {
            uids in
            guard let uid = uids.first else { return }
            noteCompletedMutation(uid: uid)
            dismiss()
        }
    }

    private func restore(_ item: PhotoItem) {
        guard !isRestoring else { return }
        restoreRequestGeneration &+= 1
        let requestGeneration = restoreRequestGeneration
        let uid = item.uid
        isRestoring = true
        restoreTask = Task { @MainActor in
            do {
                try await libraryModel.restoreItems([item])
                // The remote restore is authoritative even if the viewer paged or disappeared while waiting.
                // Always reconcile the source route; the request generation gates presentation only.
                noteCompletedMutation(uid: uid)
                restoreTask = nil
                isRestoring = false
                guard requestGeneration == restoreRequestGeneration,
                    currentBaseItem?.uid == uid
                else { return }
                dismiss()
            } catch is CancellationError {
                restoreTask = nil
                isRestoring = false
            } catch {
                restoreTask = nil
                isRestoring = false
                guard requestGeneration == restoreRequestGeneration,
                    currentBaseItem?.uid == uid
                else { return }
                showRestoreError = true
            }
        }
    }

    private func toggleFavorite(_ uid: PhotoUID) {
        favoriteTask?.cancel()
        favoriteRequestGeneration &+= 1
        let requestGeneration = favoriteRequestGeneration
        favoriteTask = Task { @MainActor in
            let succeeded = await libraryModel.toggleFavorite(uid)
            guard !Task.isCancelled,
                requestGeneration == favoriteRequestGeneration,
                currentBaseItem?.uid == uid
            else { return }
            favoriteTask = nil
            if !succeeded {
                showFavoriteError = true
            }
        }
    }

    private func cancelViewerMutationPresentation() {
        favoriteRequestGeneration &+= 1
        favoriteTask?.cancel()
        favoriteTask = nil
        restoreRequestGeneration &+= 1
        showFavoriteError = false
        showRestoreError = false
    }

    private var currentBaseItem: PhotoItem? {
        items.indices.contains(index) ? items[index] : nil
    }

    @MainActor
    private func selectPage(_ uid: PhotoUID) {
        guard let selected = pages.index(of: uid), selected != index else { return }
        index = selected
    }

    private func openSimilarPhoto(_ photo: PhotoItem, in row: [PhotoItem]) {
        guard let next = selection.similarPhotos(row, startingAt: photo) else { return }
        showInfo = false
        matches = next
        if horizontalSizeClass != .compact { presentMatches() }
    }

    private func presentMatches() {
        guard let matches else { return }
        if let source { return source.replaceMatches(matches) }
        imageStore.keepCurrentImage()
        showsMatches = true
    }

    private func removeFromPages(_ uid: PhotoUID) {
        guard pages.index(of: uid) != nil else { return }
        guard let remaining = ViewerReplacementFollow.removing(uid, from: pages, current: index) else {
            dismiss()
            return
        }
        apply(remaining)
    }

    /// Swaps photos that the backup replaced for their replacement; see `ViewerReplacementFollow`.
    private func followLibraryReplacements() {
        guard followsLibraryReplacements else { return }
        let presentation = libraryModel.pendingPresentation
        guard
            let followed = ViewerReplacementFollow.follow(
                pages, current: index, replacements: presentation.replacements,
                timeline: presentation.snapshot)
        else { return }
        // A returning UID, such as the tile of a second edit, must not show the image of its last showing.
        imageStore.forget(followed.arrived)
        apply(followed)
        removeHiddenMemories()
    }

    private func apply(_ followed: ViewerReplacementFollow.Followed) {
        pages = followed.pages
        itemsRevision &+= 1
        index = followed.current
    }

    private func removeHiddenMemories() {
        guard let memorySource else { return }
        switch memorySource.viewerPageChange(in: items, current: index) {
        case .unchanged: break
        case .close: dismiss()
        case .replace(let visible, let current):
            pages = visible
            itemsRevision &+= 1
            index = current
        }
    }

    /// Hardware-keyboard parity with the macOS viewer: arrow keys page, Escape closes. The buttons render
    /// nothing; they only register shortcuts for the presented viewer.
    private var keyboardCommands: some View {
        Group {
            Button("") { stepPage(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { stepPage(1) }.keyboardShortcut(.rightArrow, modifiers: [])
            Button("") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("") { videoTransport?.togglePlayback() }.keyboardShortcut(.space, modifiers: [])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func stepPage(_ delta: Int) {
        let next = index + delta
        guard items.indices.contains(next) else { return }
        index = next
    }

    private var burstBelongsToCurrentPage: Bool {
        burstBaseUID == currentBaseItem?.uid
    }

    /// The viewer shows the main photo. Select Favorites opens the whole burst.
    private var currentSeriesItems: [PhotoItem]? {
        burstBelongsToCurrentPage && burstSelection.hasFilmstrip ? burstSelection.items : nil
    }

    private func openSeriesSelection() {
        guard let base = currentBaseItem, let seriesItems = currentSeriesItems, seriesModel == nil else { return }
        let request = MobileSeriesSelectionRequest(seriesMainUID: base.uid, items: seriesItems, focusedUID: base.uid)
        let seriesUIDs = seriesItems.map(\.uid)
        let inLibrary = viewerMutationAction == .moveToTrash
        Task { @MainActor in
            let canSaveFavorites =
                inLibrary
                ? await libraryModel.canSaveSeriesFavorites(seriesMainUID: base.uid, seriesUIDs: seriesUIDs)
                : false
            guard currentBaseItem?.uid == base.uid, seriesModel == nil else { return }
            let model = MobileSeriesFavoritesModel(
                request: request,
                canSaveFavorites: canSaveFavorites,
                saveFavorites: { favoriteUIDs, onProgress in
                    try await libraryModel.saveSeriesFavorites(
                        seriesMainUID: base.uid,
                        seriesUIDs: seriesUIDs,
                        favoriteUIDs: favoriteUIDs,
                        onProgress: onProgress
                    )
                },
                abandonSave: {
                    libraryModel.abandonSeriesFavorites(seriesMainUID: base.uid)
                },
                onFinished: { seriesModel = nil }
            )
            seriesModel = model
        }
    }

    /// Asks for the original of the settled page, once it stayed for the dwell; see `EditedPhotoOriginalLookup`.
    private func lookUpEditedOriginal() {
        editedOriginalLookup.settled(on: currentBaseItem, provider: editedOriginalProvider) { base, original, can in
            editedOriginal.record(original, of: base.uid, revertible: can)
        }
    }

    private var editedOriginalProvider: (any EditedPhotoOriginalProviding)? {
        libraryModel.backend as? any EditedPhotoOriginalProviding
    }

    @MainActor private func loadBurst(for item: PhotoItem) async {
        burstBaseUID = item.uid
        burstSelection.reset()
        burstSelection.seedKnownGroup(
            for: item,
            knownItems: item.burstMemberUIDs.compactMap(pages.item(for:))
        )
        guard burstSelection.beginLoadingIfCandidate(item) else { return }
        guard let provider = libraryModel.backend else {
            burstSelection.failLoading()
            return
        }
        do {
            let group = try await provider.burstGroup(containing: item.uid)
            guard !Task.isCancelled, currentBaseItem?.uid == item.uid else { return }
            withAnimation(
                MobileViewerMotionPolicy.animation(
                    .smooth(duration: 0.24), reduceMotion: reduceMotion
                )
            ) {
                burstSelection.applyLoadedGroup(group, containing: item)
            }
        } catch {
            guard !Task.isCancelled, currentBaseItem?.uid == item.uid else { return }
            burstSelection.failLoading()
        }
    }
}

/// Native horizontal photo pager: `UIPageViewController(.scroll)` hosting the SwiftUI pages. Chosen over
/// SwiftUI's `TabView(.page)` because it participates in the device-rotation size transition - the current
/// page stays centred and refits throughout the rotation animation instead of snapping afterwards. Selection
/// syncs by photo UID; `isCurrent` is re-injected into every live page on change, so
/// pages keep their bounded load/teardown behavior (current page only).
private struct MobileViewerPager<Page: View>: UIViewControllerRepresentable {
    let pages: TimelineSnapshot
    /// Changes when the collection changes. A page keeps its controller while its photo stays in the collection.
    let revision: Int
    /// The height of the filmstrip above the bottom bar. The card of a failed video stays clear of it.
    let bottomInset: CGFloat
    let index: Int
    let select: (PhotoUID) -> Void
    @ViewBuilder let page: (PhotoItem, Bool) -> Page

    func makeUIViewController(context: Context) -> Pager {
        let pvc = Pager(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 12]  // the small black gutter between pages, like Photos
        )
        pvc.dataSource = context.coordinator
        pvc.delegate = context.coordinator
        pvc.view.backgroundColor = .clear
        for scrollView in pvc.scrollViews {
            scrollView.leftEdgeEffect.isHidden = true
            scrollView.rightEdgeEffect.isHidden = true
        }
        pvc.setViewControllers([context.coordinator.pageController(at: index)], direction: .forward, animated: false)
        return pvc
    }

    func updateUIViewController(_ pvc: Pager, context: Context) {
        let collectionChanged = context.coordinator.parent.revision != revision
        context.coordinator.parent = self
        pvc.additionalSafeAreaInsets.bottom = bottomInset
        // Setting the visible page again makes the pager ask for fresh neighbours.
        // An external index change jumps to that page; user swipes return through the delegate. The pager names the next
        // page when the finger lifts, before the delegate hears of it, so its page cannot tell the two apart.
        if collectionChanged || context.coordinator.shownIndex != index {
            context.coordinator.showSelectedPage(in: pvc)
        }
        context.coordinator.refreshLivePages()
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    /// A size change drops a swipe that still runs out: the pager stays between two pages and tells no delegate.
    final class Pager: UIPageViewController {
        private var size = CGSize.zero
        var scrollViews: [UIScrollView] { view.subviews.compactMap { $0 as? UIScrollView } }

        override func viewWillLayoutSubviews() {
            super.viewWillLayoutSubviews()
            guard view.bounds.size != size else { return }
            size = view.bounds.size
            if scrollViews.contains(where: \.isDecelerating) { (delegate as? Coordinator)?.showSelectedPage(in: self) }
        }
    }

    /// A page keeps its photo identity through a change in the collection.
    final class HostedPage: UIHostingController<AnyView> {
        let pageID: PhotoUID
        init(id: PhotoUID, root: AnyView) {
            self.pageID = id
            super.init(rootView: root)
            view.backgroundColor = .clear  // never flash the hosting default background between pages
        }
        @available(*, unavailable)
        @MainActor required dynamic init?(coder: NSCoder) { fatalError("not supported") }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: MobileViewerPager
        /// Live pages by photo, kept to a window around the requested page. Evicted pages are still retained
        /// by UIPageViewController while on screen; we only lose SwiftUI-state reuse, and the viewer store's
        /// cache makes a re-created page's image instant.
        private var live: [PhotoUID: HostedPage] = [:]
        /// The index that the viewer and the pager last agreed on.
        var shownIndex: Int

        init(parent: MobileViewerPager) {
            self.parent = parent
            shownIndex = parent.index
        }

        func showSelectedPage(in pager: Pager) {
            // A page that is set while the pager still scrolls can leave another page on screen than the one it names.
            for scrollView in pager.scrollViews where scrollView.isDecelerating {
                scrollView.setContentOffset(scrollView.contentOffset, animated: false)
            }
            pager.setViewControllers(
                [pageController(at: parent.index)],
                direction: shownIndex < parent.index ? .forward : .reverse, animated: false)
            shownIndex = parent.index
        }

        func pageController(at i: Int) -> HostedPage {
            let item = parent.pages.items[i]
            live = live.filter { uid, _ in
                guard let position = parent.pages.index(of: uid) else { return false }
                return abs(position - i) <= 2
            }
            if let vc = live[item.uid] { return vc }
            let vc = HostedPage(id: item.uid, root: AnyView(parent.page(item, i == parent.index)))
            live[item.uid] = vc
            return vc
        }

        /// Re-inject `isCurrent` into every live page after a selection change, preserving the pages'
        /// current-only load/teardown gating.
        func refreshLivePages() {
            for (uid, vc) in live {
                guard let item = parent.pages.item(for: uid) else { continue }
                vc.rootView = AnyView(parent.page(item, uid == parent.pages.items[parent.index].uid))
            }
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let i = position(of: viewController), i > 0 else { return nil }
            return pageController(at: i - 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let i = position(of: viewController), i < parent.pages.count - 1 else { return nil }
            return pageController(at: i + 1)
        }

        func pageViewController(
            _ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController], transitionCompleted completed: Bool
        ) {
            guard completed, let page = pageViewController.viewControllers?.first as? HostedPage,
                let i = position(of: page)
            else { return }
            shownIndex = i
            parent.select(page.pageID)
        }

        private func position(of controller: UIViewController) -> Int? {
            guard let page = controller as? HostedPage else { return nil }
            return parent.pages.index(of: page.pageID)
        }
    }
}

/// A single viewer page - a zoomable image, or a native video player for video items.
private struct MobileViewerPage: View {
    let item: PhotoItem
    let isCurrent: Bool
    let resolvedMediaKind: MediaKind?
    let libraryModel: MobileLibraryModel
    let imageStore: UIKitViewerImageStore
    let videoStarts: VideoPlaybackStartPolicy
    let liveTextHighlighted: Bool
    let onLiveTextAvailable: (PhotoUID, Bool) -> Void
    let chromeVisible: Bool
    let onToggleChrome: () -> Void
    let onShowChrome: () -> Void
    let onTransportChange: (ViewerVideoTransport, Bool) -> Void
    let onCloseRequested: () -> Void

    var body: some View {
        if MobileViewerMediaRoute.isVideo(item: item, resolvedKind: resolvedMediaKind) {
            MobileVideoPage(
                item: item,
                isCurrent: isCurrent,
                libraryModel: libraryModel,
                videoStarts: videoStarts,
                chromeVisible: chromeVisible,
                onToggleChrome: onToggleChrome,
                onShowChrome: onShowChrome,
                onTransportChange: onTransportChange,
                onCloseRequested: onCloseRequested
            )
        } else {
            MobileImagePage(
                item: item,
                isCurrent: isCurrent,
                imageStore: imageStore,
                streamer: libraryModel.backend,
                liveTextHighlighted: liveTextHighlighted,
                onLiveTextAvailable: onLiveTextAvailable,
                chromeVisible: chromeVisible,
                onToggleChrome: onToggleChrome,
                onCloseRequested: onCloseRequested
            )
            .ignoresSafeArea()
        }
    }
}

/// Staged, bounded page loading (thumbnail to screen-bounded display image): the grid thumbnail shows instantly,
/// then, for the current page only, a mid-size preview or bounded original fallback is fetched and decoded
/// off-main to a screen-bounded size and swapped in. Swipe-preview neighbours never fetch/decode (no fan-out),
/// and swiping away cancels an in-flight load (the `.task(id:)` re-runs on the isCurrent flip). No full-resolution
/// decode just because a page appeared.
struct MobileImagePage: View {
    let item: PhotoItem
    let isCurrent: Bool
    let imageStore: UIKitViewerImageStore
    /// The shared streamer used to preload the current Live Photo's encrypted motion clip.
    let streamer: (any VideoStreamProvider)?
    var liveTextHighlighted = false
    var onLiveTextAvailable: (PhotoUID, Bool) -> Void = { _, _ in }
    var chromeVisible = true
    let onToggleChrome: () -> Void
    let onCloseRequested: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    /// The displayed photo rect (aspect-fit area, zoom/pan-transformed) in page coordinates, reported live by
    /// the zoomable scroll view. Anchors the motion overlay to the photo, not the viewer.
    @State private var photoFrame: CGRect?
    /// In-flight zoom-tier decode - replaced (cancelling the old fetch) when the zoom settles elsewhere.
    @State private var zoomDecodeTask: Task<Void, Never>?
    /// The decode cap of the image currently displayed (0 = grid thumbnail). Tier assignments are gated on
    /// `newCap >= displayedCap`, so a slower base-tier load cannot replace a sharper zoom decode that
    /// landed while it was still in flight.
    @State private var displayedCap = 0
    /// Real decoded pixels currently on screen. Request caps alone are not quality evidence: the opening
    /// transition can briefly report a thumbnail-sized viewport and produce a smaller preview than the grid image.
    @State private var displayedLongestPixelSide = 0
    /// Live Photos keep the loading presentation until original bytes have produced the bounded sharp still.
    /// Regular photos retain the existing preview-first behavior and fetch original bytes only for settled zoom.
    @State private var isFullResolutionStillReady = false
    @State private var didFullResolutionStillFail = false
    /// Shared Live Photo motion controller for the current page.
    @State private var motion = LivePhotoMotionController()
    /// On-device Live Text of the displayed still, for the current page only.
    @State private var liveTextAnalysis: ImageAnalysis?
    /// Actual page viewport, including iPad split-view and future resizable form factors. A global
    /// screen bound over-decodes small windows and becomes wrong after a live resize.
    @State private var viewportSize: CGSize = .zero

    /// Shared still-to-motion transition timing.
    private let transition = ViewerMediaTransitionStyle.standard
    var body: some View {
        ZStack {
            if let image {
                MobileZoomableImage(
                    image: image,
                    reduceMotion: reduceMotion,
                    onSingleTap: onToggleChrome,
                    onCloseRequested: onCloseRequested,
                    onMotionStart: LivePhotoMotionPolicy.acceptsPress(item: item)
                        ? {
                            motion.play(for: item, streamer: streamer) { isCurrent }
                        } : nil,
                    onMotionStop: LivePhotoMotionPolicy.acceptsPress(item: item) ? { motion.stop() } : nil,
                    onPhotoFrameChanged: { photoFrame = $0 },
                    onZoomSettled: { loadZoomedDecodeIfNeeded(zoom: $0) },
                    liveTextAnalysis: isCurrent ? liveTextAnalysis : nil,
                    liveTextHighlighted: isCurrent && liveTextHighlighted,
                    chromeVisible: chromeVisible
                )
            } else if livePhotoReadiness == .notApplicable {
                ProgressView().tint(.white)
            }

            // The paired motion clip, crossfaded in over the still while the press is held (once preloaded).
            // Framed to the displayed photo rect (zoom- and pan-transformed), so a zoomed-in Live Photo plays
            // its motion at the same zoom/position as the still - never an unzoomed clip floating on top.
            if item.isLivePhoto, let player = motion.player {
                if let pf = photoFrame {
                    MobileMotionPlayerLayer(player: player)
                        .frame(width: pf.width, height: pf.height)
                        .position(x: pf.midX, y: pf.midY)
                        .allowsHitTesting(false)
                        .opacity(motion.isPlaying ? 1 : 0)
                        .animation(
                            MobileViewerMotionPolicy.animation(
                                .easeInOut(duration: transition.opacityDuration), reduceMotion: reduceMotion
                            ),
                            value: motion.isPlaying
                        )
                        .zIndex(1)
                } else {
                    MobileMotionPlayerLayer(player: player)
                        .allowsHitTesting(false)
                        .opacity(motion.isPlaying ? 1 : 0)
                        .animation(
                            MobileViewerMotionPolicy.animation(
                                .easeInOut(duration: transition.opacityDuration), reduceMotion: reduceMotion
                            ),
                            value: motion.isPlaying
                        )
                        .zIndex(1)
                }
            }

            if isCurrent {
                switch livePhotoReadiness {
                case .loading:
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                        .padding(16)
                        .glassEffect(in: Circle())
                        .allowsHitTesting(false)
                        .zIndex(2)
                case .failed:
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 26))
                        .foregroundStyle(.white)
                        .padding(14)
                        .glassEffect(in: Circle())
                        .accessibilityLabel(L10n.string("viewer.playback_failed"))
                        .allowsHitTesting(false)
                        .zIndex(2)
                case .notApplicable, .ready:
                    EmptyView()
                }
            }
        }
        // Gentle scale under the still-to-motion crossfade.
        .scaleEffect(motion.isPlaying ? transition.liveMotionScale : 1)
        .animation(
            MobileViewerMotionPolicy.animation(
                .easeInOut(duration: transition.scaleDuration), reduceMotion: reduceMotion
            ),
            value: motion.isPlaying
        )
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            viewportSize = newSize
        }
        .task(
            id: ViewerImageLoadPolicy.LoadIdentity(
                uid: item.uid,
                isCurrent: isCurrent,
                maxPixelSize: displayLoadCap
            )
        ) {
            await load(maxPixelSize: displayLoadCap)
        }
        .task(id: MobileLivePhotoMotionTaskID(item: item, isCurrent: isCurrent)) {
            prepareOrStopMotion()
        }
        .task(id: ViewerLiveTextTaskID(uid: item.uid, image: image, isReady: isCurrent)) {
            await analyzeLiveText()
        }
        .onChange(of: isCurrent) { _, current in
            if !current { cancelZoomDecode() }
        }
        // The motion clip has its own layer outside the video surface hook; a loop also pauses while covered.
        .onProtectedCover { motion.setCovered($0) }
        .onDisappear {
            cancelZoomDecode()
            motion.teardown()
        }
    }

    /// Recognizes text in the displayed still of the current page. A sharper image replaces the analysis; the grid
    /// thumbnail shown while the display image loads is skipped.
    private func analyzeLiveText() async {
        guard isCurrent, let image, let cgImage = image.cgImage, displayedCap > 0 else {
            liveTextAnalysis = nil
            onLiveTextAvailable(item.uid, false)
            return
        }
        let analysis = await ViewerLiveText.analysis(of: cgImage, shownBy: image)
        guard !Task.isCancelled, isCurrent else { return }
        liveTextAnalysis = analysis
        onLiveTextAvailable(item.uid, analysis != nil)
    }

    /// Preloads only the current page. The task identity excludes viewport changes, so resizing cannot restart it.
    private func prepareOrStopMotion() {
        guard item.isLivePhoto, isCurrent else {
            motion.teardown()
            return
        }
        motion.prepare(for: item, streamer: streamer) { isCurrent }
    }

    private var livePhotoReadiness: LivePhotoCompositeReadiness {
        LivePhotoCompositeReadiness.resolve(
            requiresMotion: LivePhotoMotionPolicy.shouldPrepare(item: item, hasStreamer: streamer != nil),
            isFullResolutionStillReady: isFullResolutionStillReady,
            didFullResolutionStillFail: didFullResolutionStillFail,
            motionState: motion.loadState,
            isMotionRequested: motion.isPlayRequested && LivePhotoMotionPolicy.acceptsPress(item: item)
        )
    }

    private var displayLoadCap: Int {
        max(
            displayedCap,
            ViewerImageLoadPolicy.displayMaxPixelSize(viewportPoints: viewportSize, scale: displayScale)
        )
    }

    private func load(maxPixelSize cap: Int) async {
        // Install the immediate grid thumbnail when no image is mounted: from RAM, else from the feed's disk tier.
        if image == nil {
            var thumb = imageStore.thumbnail(for: item.uid)
            if thumb == nil { thumb = await imageStore.cachedThumbnail(for: item.uid) }
            if let thumb, !Task.isCancelled, image == nil {
                _ = installIfNotLowerQuality(thumb)
            }
        }
        // Load a screen-bounded preview for the current page only.
        guard isCurrent, !Task.isCancelled else { return }
        if let display = await imageStore.displayImage(for: item.uid, maxPixelSize: cap), !Task.isCancelled,
            cap >= displayedCap
        {
            _ = installIfNotLowerQuality(display, requestedCap: cap)
        }
        await loadFullResolutionLivePhotoStill(maxPixelSize: cap)
        // The full original remains deferred until a settled zoom requests more pixels. Live Photos load the
        // bounded still needed for their composite readiness; the paired motion preloads independently.
    }

    private func loadFullResolutionLivePhotoStill(maxPixelSize: Int) async {
        guard LivePhotoMotionPolicy.shouldPrepare(item: item, hasStreamer: streamer != nil),
            isCurrent, !Task.isCancelled
        else { return }
        didFullResolutionStillFail = false
        guard let sharp = await imageStore.originalImage(for: item.uid, maxPixelSize: maxPixelSize),
            !Task.isCancelled, isCurrent
        else {
            if !Task.isCancelled, isCurrent { didFullResolutionStillFail = true }
            return
        }
        _ = installIfNotLowerQuality(sharp, requestedCap: maxPixelSize)
        isFullResolutionStillReady = true
    }

    /// After zoom settles beyond fit, decode the original at the size this zoom needs and swap it in.
    /// The swap is seamless: only `UIImageView.image` changes (same aspect ratio), and the scroll
    /// view's zoomScale/contentOffset are untouched, so nothing moves - the pixels just get sharper. The store
    /// serves the bytes from the E2EE originals cache (already fetched by the base tier) and its
    /// `decodedCap` cache gate turns repeat settles at the same zoom into instant hits.
    private func loadZoomedDecodeIfNeeded(zoom: CGFloat) {
        guard zoom > 1.01, isCurrent, viewportSize.width > 0, viewportSize.height > 0 else { return }
        let cap = ViewerImageLoadPolicy.zoomedMaxPixelSize(
            viewportPoints: viewportSize, scale: displayScale, zoom: zoom)
        cancelZoomDecode()
        zoomDecodeTask = Task {
            guard let sharp = await imageStore.originalImage(for: item.uid, maxPixelSize: cap),
                !Task.isCancelled, isCurrent
            else { return }
            _ = installIfNotLowerQuality(sharp, requestedCap: cap)
        }
    }

    private func cancelZoomDecode() {
        zoomDecodeTask?.cancel()
        zoomDecodeTask = nil
    }

    @discardableResult
    private func installIfNotLowerQuality(
        _ candidate: UIKitViewerImageStore.DisplayImage,
        requestedCap: Int? = nil
    ) -> Bool {
        guard
            ViewerImageLoadPolicy.shouldReplaceDisplayedImage(
                currentLongestPixelSide: displayedLongestPixelSide,
                candidateLongestPixelSide: candidate.longestPixelSide
            )
        else {
            return false
        }
        image = candidate.image
        displayedLongestPixelSide = max(displayedLongestPixelSide, candidate.longestPixelSide)
        if let requestedCap {
            displayedCap = max(displayedCap, requestedCap)
        }
        return true
    }
}

extension UIPanGestureRecognizer {
    /// Only a vertical pan closes the viewer. A sideways one belongs to the pager.
    fileprivate var prefersDismissal: Bool {
        let velocity = velocity(in: view)
        return ViewerDragDismissPolicy.prefersDismissalAxis(velocity: CGSize(width: velocity.x, height: velocity.y))
    }

    fileprivate func reportDismissal(onChanged: (CGSize) -> Void, onEnded: (CGSize, CGFloat, Bool) -> Void) {
        let translation = translation(in: view)
        let value = CGSize(width: translation.x, height: translation.y)
        switch state {
        case .began, .changed: onChanged(value)
        case .ended, .cancelled, .failed: onEnded(value, velocity(in: view).y, state == .ended)
        default: break
        }
    }
}

/// The swipe that closes a video page without a player. A SwiftUI drag would take every direction from the pager.
private struct MobileViewerDismissPan: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onChanged: (CGSize) -> Void
    let onEnded: (CGSize, CGFloat, Bool) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) { pan.isEnabled = isEnabled }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        pan.reportDismissal(onChanged: onChanged, onEnded: onEnded)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            (recognizer as? UIPanGestureRecognizer)?.prefersDismissal ?? true
        }
    }
}

/// Native AVKit surface that keeps viewer gestures on UIKit's responder path. SwiftUI gestures attached outside
/// `VideoPlayer` do not reliably receive touches once AVKit's playback surface is active. AVKit documents its
/// content overlay for noninteractive decoration, so the recognizers live on the player controller's root view.
/// AVKit does not report when its own controls show or hide, so they are off, and the viewer's controls fade with its bars.
private struct MobileNativeVideoPlayer: UIViewControllerRepresentable {
    @Environment(\.protectedContentIsCovered) private var isCovered
    let player: AVPlayer
    let poster: UIImage?
    let reduceMotion: Bool
    let onSingleTap: () -> Void
    let onDragChanged: (CGSize) -> Void
    let onDragEnded: (CGSize, CGFloat, Bool) -> Void
    let onPinchChanged: (CGFloat, UnitPoint) -> Void
    let onPinchEnded: (CGFloat, Bool) -> Void

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        context.coordinator.playback.update(player, attached: controller.player, isCovered: isCovered) {
            controller.player = $0
        }
        controller.videoGravity = .resizeAspect
        controller.showsPlaybackControls = false
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.loadViewIfNeeded()
        context.coordinator.controller = controller
        context.coordinator.attachPoster(poster, to: controller)

        let gestureSurface = controller.view!

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
        singleTap.cancelsTouchesInView = false
        singleTap.delegate = context.coordinator
        gestureSurface.addGestureRecognizer(singleTap)

        let dismissPan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDismissPan(_:))
        )
        dismissPan.maximumNumberOfTouches = 1
        dismissPan.cancelsTouchesInView = false
        dismissPan.delegate = context.coordinator
        gestureSurface.addGestureRecognizer(dismissPan)
        context.coordinator.dismissPan = dismissPan

        let dismissPinch = UIPinchGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDismissPinch(_:))
        )
        dismissPinch.cancelsTouchesInView = false
        dismissPinch.delegate = context.coordinator
        gestureSurface.addGestureRecognizer(dismissPinch)
        context.coordinator.dismissPinch = dismissPinch

        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        context.coordinator.parent = self
        context.coordinator.controller = controller
        let action = context.coordinator.playback.update(player, attached: controller.player, isCovered: isCovered) {
            controller.player = $0
        }
        switch action {
        case .attach: context.coordinator.attachPoster(poster, to: controller)
        case .refresh: context.coordinator.updatePoster(poster, in: controller)
        case .keep: break
        }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.teardownPoster()
        controller.player = nil
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: MobileNativeVideoPlayer
        weak var controller: AVPlayerViewController?
        weak var dismissPan: UIPanGestureRecognizer?
        weak var dismissPinch: UIPinchGestureRecognizer?
        let playback = ProtectedMediaPlayback()
        private weak var posterView: UIImageView?
        private var displayReadinessObservation: NSKeyValueObservation?

        init(parent: MobileNativeVideoPlayer) {
            self.parent = parent
        }

        func attachPoster(_ image: UIImage?, to controller: AVPlayerViewController) {
            teardownPoster()
            updatePoster(image, in: controller)
            displayReadinessObservation = controller.observe(
                \.isReadyForDisplay,
                options: [.initial, .new]
            ) { [weak self] _, change in
                guard change.newValue == true else { return }
                Task { @MainActor in self?.revealFirstFrame() }
            }
        }

        func updatePoster(_ image: UIImage?, in controller: AVPlayerViewController) {
            guard !controller.isReadyForDisplay, let image, let overlay = controller.contentOverlayView else {
                if image == nil { posterView?.removeFromSuperview() }
                return
            }
            let imageView: UIImageView
            if let posterView {
                imageView = posterView
            } else {
                imageView = UIImageView()
                imageView.translatesAutoresizingMaskIntoConstraints = false
                imageView.contentMode = .scaleAspectFit
                imageView.isUserInteractionEnabled = false
                overlay.addSubview(imageView)
                NSLayoutConstraint.activate([
                    imageView.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                    imageView.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                    imageView.topAnchor.constraint(equalTo: overlay.topAnchor),
                    imageView.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
                ])
                posterView = imageView
            }
            imageView.image = image
            imageView.alpha = 1
            imageView.isHidden = false
        }

        func teardownPoster() {
            displayReadinessObservation?.invalidate()
            displayReadinessObservation = nil
            posterView?.removeFromSuperview()
        }

        private func revealFirstFrame() {
            guard let posterView, !posterView.isHidden else { return }
            guard !parent.reduceMotion else {
                posterView.alpha = 0
                finishPosterReveal()
                return
            }
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                posterView.alpha = 0
            } completion: { _ in
                Task { @MainActor in self.finishPosterReveal() }
            }
        }

        private func finishPosterReveal() {
            posterView?.isHidden = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === dismissPan || gestureRecognizer === dismissPinch, isNativeVideoZoomed {
                return false
            }
            return gestureRecognizer !== dismissPan || dismissPan?.prefersDismissal == true
        }

        @objc func handleSingleTap() { parent.onSingleTap() }

        /// AVKit owns video zoom and pan. Its public `videoBounds` reports the displayed media rect, so custom
        /// viewer-dismiss gestures must stand down once AVKit has enlarged it beyond the aspect-fit rect.
        private var isNativeVideoZoomed: Bool {
            guard let controller, let item = parent.player.currentItem else { return false }
            let presentationSize = item.presentationSize
            guard presentationSize.width > 0, presentationSize.height > 0,
                controller.view.bounds.width > 0, controller.view.bounds.height > 0
            else { return false }
            let fit = ViewerZoomGeometry.aspectFitRect(
                mediaSize: presentationSize,
                in: controller.view.bounds
            )
            return ViewerZoomGeometry.isZoomed(currentRect: controller.videoBounds, fitRect: fit)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
            gesture.reportDismissal(onChanged: parent.onDragChanged, onEnded: parent.onDragEnded)
        }

        @objc func handleDismissPinch(_ gesture: UIPinchGestureRecognizer) {
            guard let view = gesture.view else { return }
            let location = gesture.location(in: view)
            let anchor = UnitPoint(
                x: view.bounds.width > 0 ? location.x / view.bounds.width : 0.5,
                y: view.bounds.height > 0 ? location.y / view.bounds.height : 0.5
            )
            switch gesture.state {
            case .began, .changed:
                parent.onPinchChanged(gesture.scale, anchor)
            case .ended, .cancelled, .failed:
                parent.onPinchEnded(gesture.scale, gesture.state == .ended)
            default:
                break
            }
        }
    }
}

/// Native video playback via AVKit over the shared `VideoStreamProvider` streaming asset. The grid thumbnail
/// remains in AVKit's noninteractive content overlay until `isReadyForDisplay` proves the first video frame can
/// replace it. Paging and dismiss continue through the same shared policies as photos.
private struct MobileVideoPage: View {
    let item: PhotoItem
    let isCurrent: Bool
    let libraryModel: MobileLibraryModel
    let videoStarts: VideoPlaybackStartPolicy
    let chromeVisible: Bool
    let onToggleChrome: () -> Void
    let onShowChrome: () -> Void
    /// Hands the playback of this page to the viewer while the page is current.
    let onTransportChange: (ViewerVideoTransport, Bool) -> Void
    let onCloseRequested: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var transport: ViewerVideoTransport?
    /// The streaming asset is the only strong owner of the range resource-loader, which AVFoundation holds
    /// weakly - it must live as long as the player, or every protonvideo:// range request goes unserved.
    @State private var streamingAsset: StreamingVideoAsset?
    /// The classified cause of the failure that the page shows; nil while nothing failed.
    @State private var failure: VideoPlaybackError?
    @State private var videoReconnect: ConnectionLossWait.PublishedFailure?
    @State private var reconnectAfter: ConnectionLossWait.RestorationToken?
    /// Changes when the person taps Try again, so the preparation task starts again.
    @State private var retryCount = 0
    /// True while the failure card is taller than the page and scrolls.
    @State private var failureCardScrolls = false
    @State private var poster: UIImage?
    @State private var pinch = ViewerPinchState()
    @State private var drag = ViewerDragState()
    @State private var viewportHeight: CGFloat = 0
    @State private var playbackGeneration: UInt64 = 0
    @State private var playbackSourceIdentity: ObjectIdentifier?
    @State private var playbackSourceRevision: UInt64?
    /// Video playback counts while the person plays the video in the active scene. Pause, the end of the video and
    /// the move to the background end it.
    @State private var playbackHold = LibraryRuntimeActivityHold(.videoPlayback)
    @Environment(\.scenePhase) private var scenePhase
    /// The scene state as state, so the preparation task reads the current value after its stream setup returns.
    @State private var sceneIsActive = true
    @State private var holdsVideoAudio = false

    private var sourceIdentity: ObjectIdentifier? {
        guard let facade = libraryModel.facade else { return nil }
        return ObjectIdentifier(facade)
    }

    var body: some View {
        ZStack {
            if let failure {
                PlaybackFailedView(failure, needsNetwork: !item.uid.isLocalPending) {
                    videoStarts.didRequestPlay(item.uid)
                    reloadPlayback()
                }
                .retryOnConnectionReturn(
                    after: isCurrent ? videoReconnect : nil,
                    current: { [source = sourceIdentity, revision = libraryModel.scopePresentationRevision] in
                        guard isCurrent, sourceIdentity == source,
                            libraryModel.scopePresentationRevision == revision
                        else { return nil }
                        return videoReconnect
                    },
                    retry: reloadPlayback)
            } else {
                if let transport {
                    MobileNativeVideoPlayer(
                        player: transport.player,
                        poster: poster,
                        reduceMotion: reduceMotion,
                        onSingleTap: onToggleChrome,
                        onDragChanged: handleDragChanged,
                        onDragEnded: handleDragEnded,
                        onPinchChanged: handlePinchChanged,
                        onPinchEnded: handlePinchEnded
                    )
                    MobileVideoPlaybackButtons(transport: transport)
                        .mobileControlVisibility(chromeVisible)
                        // The pager hosts the page, so the animation of the viewer does not reach it.
                        .animation(MobileViewerMotionPolicy.chrome(reduceMotion: reduceMotion), value: chromeVisible)
                } else if let poster {
                    Image(uiImage: poster)
                        .resizable()
                        .scaledToFit()
                        .allowsHitTesting(false)
                }
                MobileVideoLoadingIndicator(isLoading: transport?.isLoading ?? true)
            }
        }
        .scaleEffect(pinch.displayScale * drag.scale, anchor: drag.isActive ? .center : pinch.anchor)
        .offset(drag.offset)
        .onPreferenceChange(PlaybackFailedView.ScrollsKey.self) { failureCardScrolls = $0 }
        // AVKit's surface carries the dismiss pan once the player is mounted. Before that, and when the video
        // cannot play, the same swipe down on the page closes the viewer. A failure card that scrolls keeps every pan
        // for its scrolling; the Close button still closes the viewer.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            MobileViewerDismissPan(
                isEnabled: transport == nil && !failureCardScrolls, onChanged: handleDragChanged,
                onEnded: handleDragEnded)
        )
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            viewportHeight = $0
        }
        // The media fills the page; only the failure card stays clear of the controls.
        .ignoresSafeArea(edges: failure == nil ? .all : [])
        .task(
            id: LoadToken(
                uid: item.uid,
                current: isCurrent,
                sourceRevision: libraryModel.scopePresentationRevision,
                sourceIdentity: sourceIdentity,
                retryCount: retryCount
            )
        ) { await prepare() }
        .onChange(of: isCurrent) { _, current in
            guard let transport else { return }
            current ? autoplayIfAllowed(transport) : transport.pause()
            onTransportChange(transport, current)
        }
        .onChange(of: transport?.duration) { _, _ in
            guard let item = transport?.player.currentItem else { return }
            VideoPlaybackTuning.reportDuration(of: item, to: streamingAsset)
        }
        .onChange(of: transport?.failure) { _, failure in
            guard let failure, transport?.failure == failure else { return }
            failPlayback(failure)
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)) { note in
            guard let item = transport?.player.currentItem, note.object as? AVPlayerItem === item else { return }
            failPlayback(
                (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
                    .map(VideoPlaybackError.classify) ?? .playerItemFailed(detail: "failedToPlayToEnd"))
        }
        .onChange(of: transport?.isPlaying) { _, _ in
            if transport?.isPlaying == true { videoStarts.didRequestPlay(item.uid) }
            updatePlaybackHold()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            sceneIsActive = phase == .active
            updatePlaybackHold()
        }
        // Without a player, while the video loads or after it failed, no tap brings the bars back, and Close is in them.
        .onChange(of: isCurrent && transport == nil, initial: true) { _, hasNoTap in
            if hasNoTap { onShowChrome() }
        }
        .onDisappear {
            teardown()
        }
    }

    private func autoplayIfAllowed(_ transport: ViewerVideoTransport) {
        if videoStarts.shouldAutoplay(item.uid) { transport.play() }
    }

    private func updatePlaybackHold() {
        playbackHold.update(isInUse: transport?.isPlaying == true, sceneIsActive: sceneIsActive)
    }

    private struct LoadToken: Equatable {
        let uid: PhotoUID
        let current: Bool
        let sourceRevision: UInt64
        let sourceIdentity: ObjectIdentifier?
        let retryCount: Int
    }

    private func handleDragChanged(_ translation: CGSize) {
        if !drag.isActive {
            guard ViewerDragDismissPolicy.engages(translation: translation, isZoomedIn: false) else { return }
            drag.isActive = true
        }
        let progress = ViewerDragDismissPolicy.progress(
            translationY: translation.height, viewportHeight: viewportHeight)
        drag.offset = translation
        drag.scale = ViewerDragDismissPolicy.displayScale(progress: progress)
    }

    private func handleDragEnded(_ translation: CGSize, velocityY: CGFloat, completed: Bool) {
        guard drag.isActive else { return }
        drag.isActive = false
        if completed,
            ViewerDragDismissPolicy.shouldDismiss(
                translationY: translation.height,
                velocityY: velocityY,
                viewportHeight: viewportHeight
            )
        {
            onCloseRequested()
        } else {
            withAnimation(
                MobileViewerMotionPolicy.animation(
                    .spring(
                        duration: ViewerDragDismissPolicy.springBackDuration,
                        bounce: 1 - Double(ViewerDragDismissPolicy.springBackDamping)
                    ),
                    reduceMotion: reduceMotion
                )
            ) {
                drag.offset = .zero
                drag.scale = 1
            }
        }
    }

    private func handlePinchChanged(_ gestureScale: CGFloat, anchor: UnitPoint) {
        if !pinch.isActive {
            guard ViewerPinchDismissPolicy.engages(gestureScale: gestureScale, isZoomedIn: false) else { return }
            pinch.isActive = true
            pinch.anchor = anchor
        }
        pinch.displayScale = ViewerPinchDismissPolicy.displayScale(gestureScale: gestureScale)
    }

    private func handlePinchEnded(_ gestureScale: CGFloat, completed: Bool) {
        guard pinch.isActive else { return }
        pinch.isActive = false
        if completed, ViewerPinchDismissPolicy.shouldDismiss(releaseScale: gestureScale) {
            onCloseRequested()
        } else {
            withAnimation(
                MobileViewerMotionPolicy.animation(
                    .spring(
                        duration: ViewerPinchDismissPolicy.springBackDuration,
                        bounce: 1 - Double(ViewerPinchDismissPolicy.springBackDamping)
                    ),
                    reduceMotion: reduceMotion
                )
            ) {
                pinch.displayScale = 1
            }
        }
    }

    private func prepare() async {
        // Reuse the grid thumbnail as the poster. Only the current page creates a player or network loader.
        if poster == nil {
            poster = libraryModel.thumbnailFeed?.memoryImage(for: item.uid)
        }
        let requestedSourceIdentity = sourceIdentity
        let requestedSourceRevision = libraryModel.scopePresentationRevision
        if transport != nil,
            playbackSourceIdentity != requestedSourceIdentity
                || playbackSourceRevision != requestedSourceRevision
        {
            teardown()
        }
        guard isCurrent, transport == nil, let backend = libraryModel.backend else { return }
        playbackGeneration &+= 1
        let generation = playbackGeneration
        failure = nil
        videoReconnect = nil
        let reconnectAfter = ConnectionLossWait.shared.restorationToken(for: item.uid)
        let preparation = LibraryRuntimeState.shared.beginActivity(.videoPlayback)
        defer { preparation.end() }
        do {
            let streaming = try await VideoPreparationRetry.run {
                guard !Task.isCancelled, isCurrent, generation == playbackGeneration,
                    requestedSourceIdentity == sourceIdentity,
                    requestedSourceRevision == libraryModel.scopePresentationRevision
                else { throw CancellationError() }
                return item.uid.isLocalPending
                    ? try await libraryModel.viewerMedia.makeStreamingAsset(for: item.uid)
                    : try await backend.makeStreamingAsset(for: item.uid)
            }
            guard !Task.isCancelled, isCurrent,
                generation == playbackGeneration,
                requestedSourceIdentity == sourceIdentity,
                requestedSourceRevision == libraryModel.scopePresentationRevision
            else {
                streaming.close()
                return
            }
            let playerItem = AVPlayerItem(asset: streaming.asset)
            let newPlayer = AVPlayer(playerItem: playerItem)
            VideoPlaybackTuning.configure(player: newPlayer, item: playerItem, isStreaming: true)
            streamingAsset = streaming  // retain the resource loader for the player's lifetime
            self.reconnectAfter = reconnectAfter
            playbackSourceIdentity = requestedSourceIdentity
            playbackSourceRevision = requestedSourceRevision
            let newTransport = ViewerVideoTransport(player: newPlayer) {
                [videoStarts, uid = item.uid, holdsAudio = $holdsVideoAudio] in
                videoStarts.didRequestPlay(uid)
                guard !holdsAudio.wrappedValue else { return }
                VideoAudioSession.begin()
                holdsAudio.wrappedValue = true
            }
            autoplayIfAllowed(newTransport)
            transport = newTransport
            onTransportChange(newTransport, true)
            // Before the preparation ends, so automatic work cannot start in between.
            updatePlaybackHold()
        } catch {
            guard !Task.isCancelled, isCurrent,
                generation == playbackGeneration,
                requestedSourceIdentity == sourceIdentity,
                requestedSourceRevision == libraryModel.scopePresentationRevision
            else { return }
            videoReconnect = ConnectionLossWait.PublishedFailure(
                uid: item.uid, after: reconnectAfter, error: error, source: backend)
            failure = VideoPlaybackError.classify(error)
        }
    }

    private func teardown() {
        playbackGeneration &+= 1
        playbackSourceIdentity = nil
        playbackSourceRevision = nil
        videoReconnect = nil
        reconnectAfter = nil
        if let transport {
            onTransportChange(transport, false)
            transport.pause()
            transport.player.replaceCurrentItem(with: nil)
        }
        transport = nil
        streamingAsset?.close()
        streamingAsset = nil
        playbackHold.end()
        if holdsVideoAudio {
            VideoAudioSession.end()
            holdsVideoAudio = false
        }
    }

    private func reloadPlayback() {
        videoReconnect = nil
        retryCount += 1
    }

    private func failPlayback(_ error: VideoPlaybackError) {
        let result = videoStarts.interrupted(
            error, uid: item.uid, after: reconnectAfter, hasStartedPlayback: transport?.hasStartedPlayback == true)
        teardown()
        videoReconnect = result.reconnect
        failure = result.error
    }
}

/// Live pinch-to-close state for the SwiftUI (video) page.
private struct ViewerPinchState {
    var isActive = false
    var displayScale: CGFloat = 1
    var anchor: UnitPoint = .center
}

/// Live one-finger drag-to-close state for the SwiftUI (video) page.
private struct ViewerDragState {
    var isActive = false
    var offset: CGSize = .zero
    var scale: CGFloat = 1
}

/// UIScrollView-backed zoomable image: pinch + double-tap to zoom, single-tap toggles chrome. At minimum zoom
/// the scroll view does not pan, so the enclosing page view controller keeps its swipe - and a pinch-IN at minimum
/// zoom hands the image to the shared pinch-to-close interaction (`ViewerPinchDismissPolicy`): it sticks to
/// the fingers, springs back below the threshold, closes past it.
private final class MobileViewerZoomScrollView: UIScrollView {
    var onViewportWillChange: (() -> Void)?
    var onLayout: (() -> Void)?

    override var frame: CGRect {
        willSet {
            if newValue.size != frame.size { onViewportWillChange?() }
        }
    }

    override var bounds: CGRect {
        willSet {
            if newValue.size != bounds.size { onViewportWillChange?() }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

// Internal so the production UIKit adapter can keep its layout and zoom lifecycle behind the SwiftUI call site.
struct MobileZoomableImage: UIViewRepresentable {
    let image: UIImage
    let reduceMotion: Bool
    let onSingleTap: () -> Void
    let onCloseRequested: () -> Void
    /// Live Photo long-press: press-and-hold plays the paired motion clip, release stops it. Nil for a non-Live
    /// photo, in which case no long-press recognizer is installed.
    var onMotionStart: (() -> Void)? = nil
    var onMotionStop: (() -> Void)? = nil
    /// Reports the displayed photo rect (the aspect-fit image area, zoom- and pan-transformed) in the page's
    /// coordinate space whenever layout/zoom/pan changes it. Drives the photo-anchored Live badge and the
    /// motion overlay's geometry, so both stay glued to the photo instead of the viewer.
    var onPhotoFrameChanged: ((CGRect) -> Void)? = nil
    /// Fired when a zoom gesture or animation settles, with the final zoom scale. The page uses it to swap in a
    /// sharper decode sized for that zoom (never during the gesture, so the interaction stays fluid).
    var onZoomSettled: ((CGFloat) -> Void)? = nil
    /// On-device Live Text for the displayed still. `nil` removes text interaction from the photo.
    var liveTextAnalysis: ImageAnalysis? = nil
    /// Highlights the recognized text and makes it selectable. A Live Photo needs this, because its long press
    /// plays the motion; a still also selects text with a long press directly on the text.
    var liveTextHighlighted = false
    var chromeVisible = true

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = MobileViewerZoomScrollView()
        scrollView.delegate = context.coordinator
        scrollView.maximumZoomScale = 4
        scrollView.minimumZoomScale = 1
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.leftEdgeEffect.isHidden = true
        scrollView.rightEdgeEffect.isHidden = true
        scrollView.topEdgeEffect.style = .soft
        scrollView.topEdgeEffect.isHidden = !chromeVisible
        scrollView.backgroundColor = .clear
        scrollView.contentInsetAdjustmentBehavior = .never

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.frame = .zero
        imageView.autoresizingMask = []
        scrollView.addSubview(imageView)
        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView
        scrollView.onViewportWillChange = { [weak coordinator = context.coordinator] in
            coordinator?.captureVisibleAnchorBeforeViewportChange()
        }
        scrollView.onLayout = { [weak coordinator = context.coordinator] in
            coordinator?.updateZoomContentGeometry()
        }

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        // Pinch-to-close rides alongside the scroll view's own zoom pinch and takes over only when the
        // image is unzoomed and the fingers move inward (shared policy). It never blocks zooming.
        let dismissPinch = UIPinchGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.handleDismissPinch(_:)))
        dismissPinch.delegate = context.coordinator
        scrollView.addGestureRecognizer(dismissPinch)

        // One-finger drag-to-close begins only on a clearly vertical drag while unzoomed (shared policy +
        // `gestureRecognizerShouldBegin`), so a horizontal drag falls through to the page view controller's swipe and a
        // zoomed image still pans normally. It tracks the finger and closes / springs back on release.
        let dismissPan = UIPanGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.handleDismissPan(_:)))
        dismissPan.delegate = context.coordinator
        dismissPan.maximumNumberOfTouches = 1
        scrollView.addGestureRecognizer(dismissPan)
        context.coordinator.dismissPan = dismissPan

        // Live Photo long-press: a stationary press-and-hold plays the paired motion clip; release/cancel stops
        // it. Installed only for Live Photos (callbacks non-nil). Rides alongside the other recognizers, so any
        // drag cancels it back to the still and pans/zooms as usual.
        if onMotionStart != nil {
            let longPress = UILongPressGestureRecognizer(
                target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
            longPress.minimumPressDuration = LivePhotoHoldPolicy.minimumPressDuration
            longPress.delegate = context.coordinator
            scrollView.addGestureRecognizer(longPress)
            context.coordinator.motionPress = longPress
        }

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        if scrollView.topEdgeEffect.isHidden == chromeVisible {
            // iOS 27 keeps the shade of the bar at the top when only the content of the bar fades.
            let duration = MobileViewerMotionPolicy.duration(
                MobileViewerMotionPolicy.chromeDuration, reduceMotion: reduceMotion)
            UIView.animate(withDuration: duration) {
                scrollView.topEdgeEffect.isHidden = !chromeVisible
                scrollView.layoutIfNeeded()
            }
        }
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onCloseRequested = onCloseRequested
        context.coordinator.onMotionStart = onMotionStart
        context.coordinator.onMotionStop = onMotionStop
        context.coordinator.onPhotoFrameChanged = onPhotoFrameChanged
        context.coordinator.onZoomSettled = onZoomSettled
        context.coordinator.reduceMotion = reduceMotion
        context.coordinator.updateLiveText(analysis: liveTextAnalysis, highlighted: liveTextHighlighted)
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            // Geometry must be current before SwiftUI presents the replacement image. Reporting the new
            // frame stays deferred because the callback writes page @State during this representable update.
            context.coordinator.updateZoomContentGeometry(reportChanges: false)
        }
        // Initial/refresh report, async: we're inside a SwiftUI view update, and the callback writes @State.
        DispatchQueue.main.async { [weak coordinator = context.coordinator] in
            coordinator?.reportPhotoFrame()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSingleTap: onSingleTap,
            onCloseRequested: onCloseRequested,
            onMotionStart: onMotionStart,
            onMotionStop: onMotionStop,
            reduceMotion: reduceMotion
        )
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate,
        ImageAnalysisInteractionDelegate
    {
        var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        var onSingleTap: () -> Void
        var onCloseRequested: () -> Void
        var onMotionStart: (() -> Void)?
        var onMotionStop: (() -> Void)?
        var onPhotoFrameChanged: ((CGRect) -> Void)?
        var onZoomSettled: ((CGFloat) -> Void)?
        var reduceMotion: Bool
        /// Last reported photo rect - reports are de-duplicated so a steady frame never spams @State updates.
        private var lastReportedPhotoFrame: CGRect = .null

        private var dismissPinchActive = false
        private var pinchStartCentroid: CGPoint = .zero
        weak var dismissPan: UIPanGestureRecognizer?
        weak var motionPress: UILongPressGestureRecognizer?
        private var liveTextInteraction: ImageAnalysisInteraction?
        private var dismissPanActive = false
        private var motionHold = LivePhotoHoldPolicy()
        private var updatingZoomGeometry = false
        private var lastZoomViewport: CGSize = .zero
        private var lastZoomMediaSize: CGSize = .zero
        private var pendingVisibleAnchor: CGPoint?

        init(
            onSingleTap: @escaping () -> Void,
            onCloseRequested: @escaping () -> Void,
            onMotionStart: (() -> Void)?,
            onMotionStop: (() -> Void)?,
            reduceMotion: Bool
        ) {
            self.onSingleTap = onSingleTap
            self.onCloseRequested = onCloseRequested
            self.onMotionStart = onMotionStart
            self.onMotionStop = onMotionStop
            self.reduceMotion = reduceMotion
        }

        /// UIKit supplies recognizer states; the shared policy owns playback transitions.
        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            let event: LivePhotoHoldPolicy.Event
            switch gesture.state {
            case .began: event = .began
            case .changed: event = .changed
            case .ended: event = .ended
            case .cancelled: event = .cancelled
            case .failed: event = .failed
            default: event = .possible
            }
            let action = motionHold.consume(event)
            action?.deliver(start: onMotionStart, stop: onMotionStop)
        }

        /// Keeps UIKit's zoom document equal to the actual fitted media, rather than the whole viewport.
        /// This leaves native rubber-band behavior intact while making its settled edges the photo edges.
        func captureVisibleAnchorBeforeViewportChange() {
            guard !updatingZoomGeometry, pendingVisibleAnchor == nil,
                let scrollView, lastZoomViewport != .zero,
                scrollView.zoomScale > scrollView.minimumZoomScale + 0.01,
                scrollView.contentSize != .zero
            else { return }
            let settledOrigin = ViewerZoomGeometry.settledOrigin(
                proposedOrigin: scrollView.contentOffset,
                contentSize: scrollView.contentSize,
                viewportSize: lastZoomViewport
            )
            pendingVisibleAnchor = ViewerZoomGeometry.normalizedVisibleAnchor(
                contentOrigin: settledOrigin,
                contentSize: scrollView.contentSize,
                viewportSize: lastZoomViewport
            )
        }

        func updateZoomContentGeometry(reportChanges: Bool = true) {
            guard !updatingZoomGeometry, let scrollView, let imageView, let image = imageView.image else { return }
            let viewport = scrollView.bounds.size
            guard viewport.width > 0, viewport.height > 0 else { return }
            if viewport == lastZoomViewport, image.size == lastZoomMediaSize {
                if reportChanges { reportPhotoFrame() }
                return
            }
            let fitSize = ViewerZoomGeometry.aspectFitSize(mediaSize: image.size, viewportSize: viewport)
            guard fitSize != .zero else { return }

            updatingZoomGeometry = true
            let zoom = max(scrollView.minimumZoomScale, scrollView.zoomScale)
            let oldContentSize = scrollView.contentSize
            let oldOffset = scrollView.contentOffset
            let oldViewport = lastZoomViewport == .zero ? viewport : lastZoomViewport
            let settledOldOrigin = ViewerZoomGeometry.settledOrigin(
                proposedOrigin: oldOffset,
                contentSize: oldContentSize,
                viewportSize: oldViewport
            )
            let visibleAnchor =
                pendingVisibleAnchor
                ?? ViewerZoomGeometry.normalizedVisibleAnchor(
                    contentOrigin: settledOldOrigin,
                    contentSize: oldContentSize,
                    viewportSize: oldViewport
                )
            pendingVisibleAnchor = nil
            // Reset the native zoom transform before changing bounds and center. Restoring it below makes
            // UIScrollView recompute its scaled content size for the new fitted media geometry.
            if zoom > scrollView.minimumZoomScale + 0.001 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
            }
            // UIKit applies the zoom as a transform. `bounds` and `center` remain valid while transformed;
            // changing `frame` during rotation or a sharp-image upgrade is undefined.
            imageView.bounds = CGRect(origin: .zero, size: fitSize)
            imageView.center = CGPoint(x: fitSize.width / 2, y: fitSize.height / 2)
            scrollView.contentSize = fitSize
            scrollView.contentInset = .zero
            // iOS 26 is the package minimum. Center the smaller axis without adding pannable letterbox.
            scrollView.contentAlignmentPoint = CGPoint(x: 0.5, y: 0.5)
            if abs(zoom - scrollView.zoomScale) > 0.001 {
                scrollView.setZoomScale(zoom, animated: false)
            }
            if zoom > scrollView.minimumZoomScale + 0.01, oldContentSize != .zero {
                let scaledContentSize = scrollView.contentSize
                let settled = ViewerZoomGeometry.rebasedOrigin(
                    anchor: visibleAnchor,
                    contentSize: scaledContentSize,
                    viewportSize: viewport
                )
                scrollView.contentOffset = settled
            }
            lastZoomViewport = viewport
            lastZoomMediaSize = image.size
            updatingZoomGeometry = false
            liveTextInteraction?.setContentsRectNeedsUpdate()
            if reportChanges { reportPhotoFrame() }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        /// The displayed photo rect: the aspect-FIT area of the image inside the (zoom-scaled) image view,
        /// converted to the scroll view's superview space - the same space the page's SwiftUI overlays use.
        func displayedPhotoFrame() -> CGRect? {
            guard let scrollView, let imageView, let img = imageView.image,
                img.size.width > 0, img.size.height > 0
            else { return nil }
            return imageView.convert(imageView.bounds, to: scrollView.superview)
        }

        func reportPhotoFrame() {
            guard let frame = displayedPhotoFrame() else { return }
            // Sub-point changes are invisible; skip them so pan/zoom doesn't flood SwiftUI with state writes.
            if abs(frame.minX - lastReportedPhotoFrame.minX) < 0.5,
                abs(frame.minY - lastReportedPhotoFrame.minY) < 0.5,
                abs(frame.width - lastReportedPhotoFrame.width) < 0.5,
                abs(frame.height - lastReportedPhotoFrame.height) < 0.5
            {
                return
            }
            lastReportedPhotoFrame = frame
            onPhotoFrameChanged?(frame)
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            if !updatingZoomGeometry { reportPhotoFrame() }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if !updatingZoomGeometry { reportPhotoFrame() }
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            reportPhotoFrame()
            onZoomSettled?(scale)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        /// Gate the dismiss pan so it begins only on a clearly vertical drag while the image is unzoomed - a
        /// horizontal drag then falls through to the page view controller's paging swipe, and a zoomed image keeps its
        /// scroll-view pan. Every other recognizer begins normally.
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            // A press on recognized text selects it, as in Photos; a press anywhere else plays the Live Photo.
            if gestureRecognizer === motionPress {
                return !liveTextOwns(gestureRecognizer) && !isOnText(gestureRecognizer)
            }
            guard gestureRecognizer === dismissPan, let scrollView else { return true }
            let isZoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
            guard !isZoomedIn else { return false }
            return dismissPan?.prefersDismissal == true
        }

        @objc func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
            guard let scrollView, let container = scrollView.superview else { return }
            let translation = gesture.translation(in: container)
            switch gesture.state {
            case .began, .changed:
                if !dismissPanActive {
                    let isZoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
                    guard
                        ViewerDragDismissPolicy.engages(
                            translation: CGSize(width: translation.x, height: translation.y), isZoomedIn: isZoomedIn)
                    else { return }
                    dismissPanActive = true
                }
                let progress = ViewerDragDismissPolicy.progress(
                    translationY: translation.y, viewportHeight: container.bounds.height)
                let scale = ViewerDragDismissPolicy.displayScale(progress: progress)
                scrollView.transform = CGAffineTransform(translationX: translation.x, y: translation.y)
                    .scaledBy(x: scale, y: scale)
            case .ended, .cancelled, .failed:
                guard dismissPanActive else { return }
                dismissPanActive = false
                let velocity = gesture.velocity(in: container)
                if gesture.state == .ended,
                    ViewerDragDismissPolicy.shouldDismiss(
                        translationY: translation.y, velocityY: velocity.y, viewportHeight: container.bounds.height)
                {
                    onCloseRequested()
                } else {
                    guard !reduceMotion else {
                        scrollView.transform = .identity
                        return
                    }
                    UIView.animate(
                        withDuration: ViewerDragDismissPolicy.springBackDuration,
                        delay: 0,
                        usingSpringWithDamping: ViewerDragDismissPolicy.springBackDamping,
                        initialSpringVelocity: 0,
                        options: [.allowUserInteraction, .beginFromCurrentState]
                    ) {
                        scrollView.transform = .identity
                    }
                }
            default:
                break
            }
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            // A tap that clears a text selection or opens a highlighted item belongs to Live Text, not to the chrome.
            if let interaction = liveTextInteraction, interaction.hasActiveTextSelection || liveTextOwns(gesture) {
                return
            }
            onSingleTap()
        }

        // MARK: Live Text

        func updateLiveText(analysis: ImageAnalysis?, highlighted: Bool) {
            guard let imageView else { return }
            guard let analysis else {
                liveTextInteraction?.selectableItemsHighlighted = false
                liveTextInteraction?.analysis = nil
                imageView.isUserInteractionEnabled = false
                return
            }
            let interaction: ImageAnalysisInteraction
            if let existing = liveTextInteraction {
                interaction = existing
            } else {
                interaction = ImageAnalysisInteraction(self)
                interaction.preferredInteractionTypes = .automaticTextOnly
                // The viewer toolbar owns the Show Text action; the system button would scale with the zoom.
                interaction.isSupplementaryInterfaceHidden = true
                imageView.addInteraction(interaction)
                liveTextInteraction = interaction
            }
            if interaction.analysis !== analysis { interaction.analysis = analysis }
            if interaction.selectableItemsHighlighted != highlighted {
                interaction.selectableItemsHighlighted = highlighted
            }
            imageView.isUserInteractionEnabled = true
        }

        /// True when `gesture` is on highlighted text, a highlighted code, or another highlighted item.
        private func liveTextOwns(_ gesture: UIGestureRecognizer) -> Bool {
            guard let interaction = liveTextInteraction, let imageView, interaction.analysis != nil,
                interaction.selectableItemsHighlighted
            else { return false }
            return interaction.hasInteractiveItem(at: gesture.location(in: imageView))
        }

        /// True when `gesture` starts on recognized text, highlighted or not. The analysis knows every text
        /// region up front, so a Live Photo's press on text can leave the selection to Live Text.
        private func isOnText(_ gesture: UIGestureRecognizer) -> Bool {
            guard let interaction = liveTextInteraction, let imageView, interaction.analysis != nil else {
                return false
            }
            return interaction.analysisHasText(at: gesture.location(in: imageView))
        }

        func interaction(
            _ interaction: ImageAnalysisInteraction,
            shouldBeginAt point: CGPoint,
            for interactionType: ImageAnalysisInteraction.InteractionTypes
        ) -> Bool {
            if interaction.selectableItemsHighlighted { return true }
            // Unhighlighted, only a press on text starts a selection, on stills and Live Photos alike. Taps and
            // double taps keep their viewer meaning, and a press beside the text plays the Live Photo.
            guard interactionType.contains(.textSelection) else { return false }
            return interaction.analysisHasText(at: point)
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView = gesture.view as? UIScrollView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: !reduceMotion)
            } else {
                let point = gesture.location(in: imageView)
                let side = scrollView.bounds.size
                let zoomRect = CGRect(
                    x: point.x - side.width / 6, y: point.y - side.height / 6,
                    width: side.width / 3, height: side.height / 3)
                scrollView.zoom(to: zoomRect, animated: !reduceMotion)
            }
            // Programmatic zooms don't reliably deliver `scrollViewDidEndZooming` - settle explicitly once the
            // zoom animation is over, so a double-tap zoom also gets its sharper decode.
            DispatchQueue.main.asyncAfter(
                deadline: .now() + MobileViewerMotionPolicy.duration(0.4, reduceMotion: reduceMotion)
            ) { [weak self, weak scrollView] in
                guard let self, let scrollView else { return }
                self.reportPhotoFrame()
                self.onZoomSettled?(scrollView.zoomScale)
            }
        }

        @objc func handleDismissPinch(_ gesture: UIPinchGestureRecognizer) {
            guard let scrollView, let container = scrollView.superview else { return }
            switch gesture.state {
            case .began, .changed:
                if !dismissPinchActive {
                    let isZoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
                    guard ViewerPinchDismissPolicy.engages(gestureScale: gesture.scale, isZoomedIn: isZoomedIn)
                    else { return }
                    dismissPinchActive = true
                    pinchStartCentroid = gesture.location(in: container)
                    // Take the gesture over from the scroll view's bounce-zoom for its remainder.
                    scrollView.pinchGestureRecognizer?.isEnabled = false
                    scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
                }
                let scale = ViewerPinchDismissPolicy.displayScale(gestureScale: gesture.scale)
                let centroid = gesture.location(in: container)
                let center = scrollView.center
                // Keep the image point that was under the fingers under the fingers: scale about the view
                // center, then translate so the engaged centroid tracks the live centroid.
                let tx = centroid.x - center.x - scale * (pinchStartCentroid.x - center.x)
                let ty = centroid.y - center.y - scale * (pinchStartCentroid.y - center.y)
                scrollView.transform = CGAffineTransform(translationX: tx, y: ty).scaledBy(x: scale, y: scale)
            case .ended, .cancelled, .failed:
                guard dismissPinchActive else { return }
                dismissPinchActive = false
                scrollView.pinchGestureRecognizer?.isEnabled = true
                if gesture.state == .ended, ViewerPinchDismissPolicy.shouldDismiss(releaseScale: gesture.scale) {
                    onCloseRequested()
                } else {
                    guard !reduceMotion else {
                        scrollView.transform = .identity
                        return
                    }
                    UIView.animate(
                        withDuration: ViewerPinchDismissPolicy.springBackDuration,
                        delay: 0,
                        usingSpringWithDamping: ViewerPinchDismissPolicy.springBackDamping,
                        initialSpringVelocity: 0,
                        options: [.allowUserInteraction, .beginFromCurrentState]
                    ) {
                        scrollView.transform = .identity
                    }
                }
            default:
                break
            }
        }
    }
}

/// Hosts the Live Photo motion clip's `AVPlayerLayer` over the still - aspect-fit, transparent, non-interactive
/// (the still underneath keeps the zoom/tap gestures). Mirrors the macOS `MotionPlayerLayerView`.
private struct MobileMotionPlayerLayer: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .clear
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }

    final class PlayerLayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// A small status badge on the media: "LIVE" signals the press-and-hold-to-play interaction of a Live Photo,
/// "ORIGINAL" marks the shown original of an edited photo.
private struct MobileViewerBadge: View {
    let title: String
    let systemImage: String
    let accessibilityLabel: String

    static var live: MobileViewerBadge {
        MobileViewerBadge(
            title: L10n.string("viewer.live_badge"), systemImage: "livephoto",
            accessibilityLabel: L10n.string("viewer.live_photo_a11y"))
    }
    static var original: MobileViewerBadge {
        MobileViewerBadge(
            title: L10n.string("viewer.original_badge"), systemImage: "wand.and.rays.inverse",
            accessibilityLabel: L10n.string("viewer.original_badge_a11y"))
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
            Text(title)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassEffect(in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }
}
