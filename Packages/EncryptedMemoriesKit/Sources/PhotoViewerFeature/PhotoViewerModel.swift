import AVFoundation
import AlbumCore
import AppKit
import Foundation
import MediaByteCache
import MediaCache
import MediaFeedCore
import PhotoViewerCore
import PhotosCore
import VisionKit

/// Drives the full-screen viewer with progressive quality: grid thumbnail, bounded preview, then original.
///
/// Video playback uses an explicit `VideoViewerState` machine instead of inferring "loading" from a tangle
/// of optionals. Streaming is the only video path: falling back to a decrypted local temp file is forbidden
/// by the local E2EE rule. One `AVPlayer` is retained for the streaming path, so the view never re-creates
/// the player on a redraw.
@MainActor
@Observable
public final class PhotoViewerModel {
    public var items: [PhotoItem] { pages.items }
    public private(set) var index: Int

    /// Best image available so far for the current item.
    public private(set) var image: NSImage?
    /// True once a bounded original representation is shown - drives the crossfade reveal from the interim image.
    public private(set) var isSharp = false
    /// On-device Live Text of the displayed sharp still. `nil` while the photo loads or has no text.
    public private(set) var liveTextAnalysis: ImageAnalysis?
    /// Highlights the recognized text. Every photo starts unhighlighted.
    public var liveTextHighlighted = false
    public var hasLiveText: Bool { liveTextAnalysis != nil }
    /// Owns the AVPlayer + the video state machine (streaming, watchdog, stall/buffer handling). The
    /// model decides *which* source to play; the controller decides *how it's going*.
    public let video: VideoPlaybackController
    /// The single AVPlayer used for video (streaming or downloaded). `nil` for images.
    public var player: AVPlayer? { video.player }
    /// Explicit video lifecycle - the view shows progress / error from this.
    public var videoState: VideoViewerState { video.state }
    /// Download progress (0…1) of the full original - used to show a progress indicator for big
    /// downloads instead of an indefinite spinner.
    public private(set) var originalProgress: Double = 0
    public private(set) var isLoadingOriginal = false
    public private(set) var originalLoadFailed = false

    // MARK: Live Photo motion clip
    /// The paired Live Photo motion clip's shared controller (single AVPlayer + play/stop state). The same
    /// controller drives the iOS viewer, so motion behavior - E2EE preload, instant playback, crossfade - is not
    /// forked per platform. See `LivePhotoMotionController`.
    public let motion = LivePhotoMotionController()
    /// The motion clip's player once fully preloaded, else nil (still loading / not a Live Photo / disabled).
    public var motionPlayer: AVPlayer? { motion.player }
    /// True while the motion clip is playing - the view crossfades the motion layer in/out on this.
    public var isMotionPlaying: Bool { motion.isPlaying }
    public var livePhotoReadiness: LivePhotoCompositeReadiness {
        LivePhotoCompositeReadiness.resolve(
            requiresMotion: LivePhotoMotionPolicy.shouldPrepare(item: current, hasStreamer: streamer != nil),
            isFullResolutionStillReady: isSharp,
            didFullResolutionStillFail: originalLoadFailed,
            motionState: motion.loadState,
            isMotionRequested: motion.isPlayRequested && LivePhotoMotionPolicy.acceptsPress(item: current)
        )
    }

    /// Whether the info panel is open, and the metadata for the current item (loaded lazily).
    public var showInfo = false
    public private(set) var metadataLoadState: PhotoMetadataLoadState = .idle
    public var metadata: PhotoMetadata? { metadataLoadState.metadata }
    public private(set) var albumTitles: [String] = []
    public private(set) var isLoadingAlbumMemberships = false
    public private(set) var albumMembershipFailure: ViewerAlbumMembershipFailure?
    public var canLoadAlbumMemberships: Bool { albumMembershipProvider != nil }
    private var metadataReconnect: ConnectionLossWait.PublishedFailure?

    var infoReconnect: ConnectionLossWait.PublishedFailure? {
        guard showInfo else { return nil }
        return ViewerInfoPublication.reconnectFailure(
            metadataLoadState: metadataLoadState, metadata: metadataReconnect, photo: current.uid,
            membership: albumMembershipFailure?.reconnect, libraryPhoto: mutations.libraryItem.uid)
    }

    /// Known GPS photos keep their two-line geometry while nearby metadata resolves. Photos without a proven
    /// location show their capture date immediately; normal navigation still promotes prefetched POI text.
    public private(set) var titleMetadataState: ViewerTitleMetadataState = .resolving
    public var placeName: String? { titleMetadataState.resolution?.placeName }
    public var isPlaceNameResolving: Bool {
        titleMetadataState.shouldReservePlaceNameLine(
            hasKnownLocation: hasKnownLocation(current.uid)
        )
    }

    private let feed: ThumbnailFeed
    public let allowsVisibleDuplicateThumbnails: Bool
    private let visibleThumbnail: VisibleThumbnailSession?
    private var pages: TimelineSnapshot
    private let media: FullMediaProvider
    private let originalByteStreamer: (any OriginalByteStreamProvider)?
    private let streamer: VideoStreamProvider?
    private let metadataProvider: PhotoMetadataProvider?
    private let albumMembershipProvider: (any PhotoAlbumMembershipProviding)?
    private let titleMetadataCoordinator: ViewerTitleMetadataCoordinator
    private let hasKnownLocation: @MainActor (PhotoUID) -> Bool
    private let burstProvider: BurstGroupProvider?
    private let previewCache: ThumbnailCache?
    private let previewProvider: EncryptedOriginalProvider
    private let originalProvider: EncryptedOriginalProvider?
    /// Stable leases for every cache owned by this viewer. They fail closed when account configuration changes.
    private let previewSessionLease: CacheWriterGeneration.SessionToken?
    private let sessionCache: ThumbnailCache?
    private let sessionLease: CacheWriterGeneration.SessionToken?
    package private(set) var loadTask: Task<Void, Never>?
    private var waitingMotionTask: Task<Void, Never>?
    /// The number of page loads that started and that ended, so a test joins every load, also one that a newer load
    /// replaced.
    package private(set) var startedLoadCount = 0
    package private(set) var finishedLoadCount = 0
    private var metadataTask: Task<Void, Never>?
    package private(set) var albumMembershipTask: Task<Void, Never>?
    private var placeTask: Task<Void, Never>?
    package private(set) var burstTask: Task<Void, Never>?
    var pageDwell = Duration.milliseconds(160)
    private var loadedSharpPixelSize = 0
    private var requestedSharpPixelSize = 0
    private var originalLoadGeneration: UInt64 = 0
    private var burstSelection = BurstSelectionModel()
    private let editedOriginalProvider: (any EditedPhotoOriginalProviding)?
    /// The waits before the silent retries of a video failure; the failure shows only after the last retry fails too.
    private let silentRetryDelays: (VideoPlaybackError) -> [Duration]
    /// Waits out one silent retry delay; a cancelled viewer ends the wait early.
    private let silentRetryWait: (Duration) async -> Void
    private let navigationPause: @Sendable (Duration) async -> Void
    private let editedOriginalLookup: EditedPhotoOriginalLookup
    /// Reverts an edited photo to its original; nil when the account cannot upload.
    private let editedPhotoReverter: (any EditedPhotoReverting)?
    /// The viewer's mutation for its context: only the own library ("Move to Trash") offers the revert.
    private let mutationAction: ViewerMutationAction?
    private let isLibraryPage: (PhotoUID) -> Bool
    /// Host work after a revert, for example the removal of the edited photo from the timeline.
    private let onReverted: (@MainActor @Sendable (PhotoItem) async -> Void)?
    /// Host reaction to a revert that fails after this viewer closed: the host shows the failure, because no viewer is left.
    private let onRevertFailedAfterClose: (@MainActor () -> Void)?
    /// The confirmation, the run and the failure of "Revert to Original".
    public let revert = EditedPhotoRevertController()
    /// The originals of edited photos that this viewer found, and whether the page shows one.
    public private(set) var editedOriginal = EditedPhotoOriginalState()

    public var burstItems: [PhotoItem] { burstSelection.items }
    public var burstIndex: Int? { burstSelection.selectedIndex }
    public var isLoadingBurst: Bool { burstSelection.isLoading }

    public init(
        items: [PhotoItem], index: Int, feed: ThumbnailFeed, media: FullMediaProvider,
        streamer: VideoStreamProvider? = nil, metadataProvider: PhotoMetadataProvider? = nil,
        albumMembershipProvider: (any PhotoAlbumMembershipProviding)? = nil,
        placeNameResolver: (any PlaceNameResolving)? = nil,
        hasKnownLocation: @escaping @MainActor (PhotoUID) -> Bool = { _ in false },
        burstProvider: BurstGroupProvider? = nil,
        previewCache: ThumbnailCache? = nil, originalsCache: ThumbnailCache? = nil,
        allowsVisibleDuplicateThumbnails: Bool = false,
        editedOriginalProvider: (any EditedPhotoOriginalProviding)? = nil,
        editedPhotoReverter: (any EditedPhotoReverting)? = nil,
        mutationAction: ViewerMutationAction? = nil, isLibraryPage: @escaping (PhotoUID) -> Bool = { _ in false },
        onReverted: (@MainActor @Sendable (PhotoItem) async -> Void)? = nil,
        onRevertFailedAfterClose: (@MainActor () -> Void)? = nil,
        editedOriginalLookup: EditedPhotoOriginalLookup = EditedPhotoOriginalLookup(),
        silentRetryDelays: @escaping (VideoPlaybackError) -> [Duration] = { $0.silentRetryDelays },
        silentRetryWait: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        navigationPause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.silentRetryDelays = silentRetryDelays
        self.silentRetryWait = silentRetryWait
        self.navigationPause = navigationPause
        let pages = TimelineSnapshot(trustingOrderOf: items)
        let selectedIndex = items.indices.contains(index) ? pages.index(of: items[index].uid) ?? 0 : 0
        self.pages = pages
        self.index = selectedIndex
        self.burstSelection = BurstSelectionModel(
            isLoading: pages.items.indices.contains(selectedIndex) && pages.items[selectedIndex].isBurstCandidate)
        self.feed = feed
        self.allowsVisibleDuplicateThumbnails = allowsVisibleDuplicateThumbnails
        self.visibleThumbnail = allowsVisibleDuplicateThumbnails ? VisibleThumbnailSession(feed: feed.feedCore) : nil
        self.media = media
        self.originalByteStreamer = media as? any OriginalByteStreamProvider
        self.streamer = streamer
        self.metadataProvider = metadataProvider
        self.albumMembershipProvider = albumMembershipProvider
        self.titleMetadataCoordinator = ViewerTitleMetadataCoordinator(
            metadataProvider: metadataProvider,
            placeNameResolver: placeNameResolver,
            infoRereadPause: { await silentRetryWait($0) }
        )
        self.hasKnownLocation = hasKnownLocation
        self.burstProvider = burstProvider
        self.editedOriginalProvider = editedOriginalProvider
        self.editedOriginalLookup = editedOriginalLookup
        self.editedPhotoReverter = editedPhotoReverter
        self.mutationAction = mutationAction
        self.isLibraryPage = isLibraryPage
        self.onReverted = onReverted
        self.onRevertFailedAfterClose = onRevertFailedAfterClose
        self.previewCache = previewCache
        self.previewProvider = EncryptedOriginalProvider(media: media, cache: previewCache, policy: .persisting)
        originalProvider = originalsCache.map {
            EncryptedOriginalProvider(media: media, cache: $0, policy: .persisting)
        }
        self.previewSessionLease = previewCache?.captureSessionLease()
        self.sessionCache = originalsCache ?? previewCache
        self.sessionLease = (originalsCache ?? previewCache)?.captureSessionLease()
        Self.prepareFullImageCache(cache: self.sessionCache, lease: self.sessionLease)
        self.video = VideoPlaybackController { event in
            PhotoDiagnostics.shared.emit(event.name, event.fields, throttleSeconds: event.throttleSeconds)
        }
    }

    private func sessionIsCurrent() -> Bool {
        let previewCurrent = Self.leaseIsCurrent(previewSessionLease, in: previewCache)
        let originalsCurrent = originalProvider?.leaseIsCurrent() ?? true
        let sessionCurrent = Self.leaseIsCurrent(sessionLease, in: sessionCache)
        return previewCurrent && originalsCurrent && sessionCurrent
    }

    /// A cache that the viewer does not hold imposes nothing. A held cache whose lease was not captured fails closed.
    private static func leaseIsCurrent(_ lease: CacheWriterGeneration.SessionToken?, in cache: ThumbnailCache?) -> Bool
    {
        guard let cache else { return true }
        guard let lease else { return false }
        return cache.isCurrentSessionLease(lease)
    }

    public func toggleInfo() {
        showInfo.toggle()
        if showInfo {
            loadMetadata()
        } else {
            // A silent repeat that waits for a closed Info has no reader.
            metadataTask?.cancel()
            albumMembershipTask?.cancel()
        }
    }

    public func retryMetadata() {
        guard showInfo else { return }
        titleMetadataCoordinator.invalidate(current.uid)
        resolvePlaceName(for: current)
        loadMetadata()
    }

    public func refreshPlaceNames() {
        placeTask?.cancel()
        titleMetadataCoordinator.cancelAll()
        resolvePlaceName(for: current)
    }

    public func loadAlbumMemberships(for uid: PhotoUID) {
        guard showInfo, mutations.libraryItem.uid == uid else { return }
        albumMembershipTask?.cancel()
        albumTitles = []
        albumMembershipFailure = nil
        isLoadingAlbumMemberships = albumMembershipProvider != nil
        guard let albumMembershipProvider else { return }
        let connection = ConnectionLossWait.shared.restorationToken(for: uid)
        let source = metadataProvider
        albumMembershipTask = Task { [weak self, albumMembershipProvider] in
            let titles: [String]
            let failure: ViewerAlbumMembershipFailure?
            do {
                titles = try await albumMembershipProvider.albumMembershipTitles(for: uid)
                failure = nil
            } catch {
                titles = []
                failure = ViewerAlbumMembershipFailure(
                    uid: uid, cause: albumMembershipProvider.membershipReadFailureCause(error, source: source),
                    connection: connection)
            }
            guard !Task.isCancelled, let self, self.showInfo, self.mutations.libraryItem.uid == uid else { return }
            self.albumTitles = titles
            self.albumMembershipFailure = failure
            self.isLoadingAlbumMemberships = false
        }
    }

    /// Loads metadata for the current item (only while the panel is open). Cancels on navigation.
    private func loadMetadata() {
        loadAlbumMemberships(for: mutations.libraryItem.uid)
        metadataTask?.cancel()
        metadataReconnect = nil
        let item = current
        // A cached failure is final only after the Info repeated the read; until then the Info reads once more.
        if let resolution = titleMetadataCoordinator.state(for: item.uid).resolution,
            !(resolution.metadataLoadFailed && titleMetadataCoordinator.canRereadForInfo(item.uid))
        {
            publishInfoMetadata(resolution, for: item.uid)
            return
        }
        metadataLoadState = .loading
        let infoIsOpen: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.showInfo && self.isDisplaying(item)
        }
        metadataTask = Task { [weak self, titleMetadataCoordinator] in
            guard infoIsOpen() else { return }
            let resolution = await titleMetadataCoordinator.resolveForInfo(item, infoIsOpen: infoIsOpen)
            guard !Task.isCancelled, infoIsOpen(), let self else { return }
            self.publishInfoMetadata(resolution, for: item.uid)
            // The title reads the same coordinator state: a repeat that succeeded gives it the place name too.
            self.titleMetadataState = .resolved(resolution)
        }
    }

    private func publishInfoMetadata(_ resolution: ViewerTitleMetadataResolution, for uid: PhotoUID) {
        metadataLoadState = resolution.metadataLoadState
        metadataReconnect = ConnectionLossWait.PublishedFailure(uid: uid, after: resolution.reconnectAfter)
    }

    /// Resolves the current headline and prefetches a bounded neighbor window. The coordinator owns the one
    /// cross-platform metadata/geocode cache, so platform views do not race independent POI requests.
    private func resolvePlaceName(for item: PhotoItem) {
        placeTask?.cancel()
        titleMetadataCoordinator.prepare(items: items, around: index)
        titleMetadataState = titleMetadataCoordinator.state(for: item.uid)
        placeTask = Task { [weak self, titleMetadataCoordinator] in
            let resolution = await titleMetadataCoordinator.resolve(item)
            guard !Task.isCancelled, let self, self.isDisplaying(item) else { return }
            self.titleMetadataState = .resolved(resolution)
            if self.showInfo, let metadata = resolution.metadata {
                self.metadataLoadState = .loaded(metadata)
            }
        }
    }

    public var baseCurrent: PhotoItem { items[index] }
    public var current: PhotoItem {
        burstSelection.current(fallback: editedOriginal.displayed(baseCurrent))
    }
    public var mutations: ViewerMutationPolicy {
        ViewerMutationPolicy(
            page: baseCurrent, burst: burstSelection, selected: burstSelection.current(fallback: baseCurrent)
        ) {
            pages.index(of: $0) != nil || isLibraryPage($0)
        }
    }
    public func requestTrashChange(_ send: ([PhotoItem], _ closeViewer: Bool) -> Void) {
        let target = mutations
        if let item = mutationAction == .restore ? target.trashItem : target.moveToTrashItem { send([item], true) }
    }

    public func rereadBurstForTrash(then finish: @escaping @MainActor (PhotoViewerModel) -> Void) {
        guard mutations.needsBurstReread else { return }
        let shown = current.uid
        loadBurstGroupIfNeeded(for: baseCurrent) { viewer in
            if viewer.current.uid == shown { finish(viewer) }
        }
    }
    /// The page is an edited photo whose original this viewer found.
    public var canShowOriginal: Bool { editedOriginal.canShowOriginal(of: baseCurrent.uid) }
    public var isShowingOriginal: Bool { editedOriginal.isShowingOriginal(of: baseCurrent.uid) }

    /// The page is an edited photo whose original this viewer found, in the own library, with a backend that reverts,
    /// and no confirmation, run or failure is open.
    public var canRevertToOriginal: Bool {
        revert.canStart(
            canShowOriginal: canShowOriginal, mutationAction: mutationAction,
            hasReverter: editedPhotoReverter != nil)
    }

    /// Opens the confirmation of "Revert to Original". Nothing is written until the person confirms.
    public func requestRevertToOriginal() {
        guard canRevertToOriginal else { return }
        revert.request()
    }

    /// The person confirmed. `onSuccess` runs after the revert and its host work, while the viewer still exists.
    public func confirmRevertToOriginal(onSuccess: @escaping @MainActor () -> Void) {
        guard let original = editedOriginal.original(of: baseCurrent.uid), let editedPhotoReverter else {
            return revert.cancel()
        }
        revert.confirm(
            main: baseCurrent, original: original, reverter: editedPhotoReverter, onReverted: onReverted,
            onSuccess: onSuccess, onFailureAfterClose: onRevertFailedAfterClose)
    }

    /// Switches the page between the edited version and its original.
    public func toggleOriginal() {
        guard canShowOriginal else { return }
        editedOriginal.toggle(baseCurrent.uid)
        loadDisplayedItem(current)
    }
    public var canGoNext: Bool { index < items.count - 1 }
    public var canGoPrevious: Bool { index > 0 }
    public var canNavigateNext: Bool {
        burstSelection.canMoveNext || canGoNext
    }
    public var canNavigatePrevious: Bool {
        burstSelection.canMovePrevious || canGoPrevious
    }
    public var thumbnailFeed: ThumbnailFeed { feed }
    public var hasBurstFilmstrip: Bool { burstSelection.hasFilmstrip }
    /// What Download hands to the export. `loadCurrent` replaces the burst state on every page
    /// change, so the state always belongs to the shown page.
    public var exportItemsForDownload: [PhotoItem] {
        switch burstSelection.viewerExportDecision(current: current, page: baseCurrent, belongsToPage: true) {
        case .success(let items, _):
            items
        case .burstReadFailed(let failedSources):
            // The export reads the whole group again from the series' main photo: it exports
            // every photo or shows the existing burst failure, never part of the series.
            failedSources
        case .burstLoading, .cancelled:
            []
        }
    }
    public var canDownloadCurrentSelection: Bool {
        !exportItemsForDownload.isEmpty
    }
    public var gridReturnCandidates: [PhotoItem] {
        burstSelection.gridReturnCandidates(current: current, base: baseCurrent)
    }
    private func isDisplaying(_ item: PhotoItem) -> Bool { current.uid == item.uid }
    private func isBaseCurrent(_ item: PhotoItem) -> Bool { baseCurrent.uid == item.uid }

    private var stoppedOn: PhotoUID?

    public func start() {
        loadCurrent(keepingSeries: stoppedOn == baseCurrent.uid)
        stoppedOn = nil
    }

    /// Called when the viewer closes: cancels any in-flight load and tears the player down so closing
    /// stops playback/audio immediately and cancels unnecessary streaming/download work.
    public func stop() {
        showInfo = false
        stoppedOn = baseCurrent.uid
        visibleThumbnail?.end()
        originalLoadGeneration &+= 1
        cancelPageLoads()
        burstTask?.cancel()
        metadataTask?.cancel()
        albumMembershipTask?.cancel()
        placeTask?.cancel()
        editedOriginalLookup.cancel()
        // The viewer closed: a revert that ends later closes nothing. A failure goes to the host.
        // The host work of the revert still runs.
        revert.detach()
        titleMetadataCoordinator.cancelAll()
        isLoadingOriginal = false
        video.teardown()
        motion.teardown()
    }

    // MARK: - Live Photo motion playback

    /// Plays the paired motion clip with sound. The Live badge hover and force-click actions call this method.
    /// The E2EE-safe preload/playback logic lives in the shared `LivePhotoMotionController`.
    public func playMotion() {
        let item = current
        motion.play(for: item, streamer: streamer) { [weak self] in self?.isDisplaying(item) ?? false }
    }

    /// Stops the motion clip and crossfades back to the still (hover-out, or auto at end-of-clip).
    public func stopMotion() { motion.stop() }

    public func next() {
        guard canGoNext else { return }
        index += 1
        loadCurrent()
    }

    public func previous() {
        guard canGoPrevious else { return }
        index -= 1
        loadCurrent()
    }

    /// Selects a library page by its full account-scoped identity. Native filmstrips can therefore keep
    /// selection stable without duplicating route-order lookup or falling back to a raw array offset.
    @discardableResult
    public func selectPage(uid: PhotoUID) -> Bool {
        guard let resolved = pages.index(of: uid) else { return false }
        guard resolved != index else { return true }
        index = resolved
        loadCurrent()
        return true
    }

    /// The visibility of replacement photos within the collection that opened this viewer.
    @ObservationIgnored public var canShowReplacement: ((PhotoItem) -> Bool)?

    /// Swaps photos that the backup replaced in `timeline` for their replacement. The open page reloads only when
    /// its own photo was replaced; see `ViewerReplacementFollow`.
    public func followReplacements(_ replacements: [PhotoUID: PhotoUID], in timeline: TimelineSnapshot) {
        guard
            let followed = ViewerReplacementFollow.follow(
                pages, current: index, replacements: replacements, timeline: timeline,
                canShowReplacement: { canShowReplacement?($0) ?? true })
        else { return }
        replacePages(followed.pages, current: followed.current)
    }

    /// Apply a nonempty page list, keeping the loaded image when the current photo is unchanged.
    public func replacePages(_ pages: TimelineSnapshot, current: Int) {
        let replacesCurrent = pages.items[current].uid != baseCurrent.uid
        self.pages = pages
        index = current
        guard replacesCurrent else { return }
        if stoppedOn != nil {
            burstSelection.reset()
            image = nil
        } else {
            loadCurrent()
        }
    }

    /// Only a confirmed series can make another frame an action target.
    public var canActOnCurrent: Bool {
        current.uid == baseCurrent.uid || (!isLoadingBurst && !burstSelection.loadFailed)
    }

    public func canOpenActionsMenu(for action: ViewerMutationAction) -> Bool {
        action == .moveToTrash ? mutations.canRequestMoveToTrash : canActOnCurrent
    }

    /// The photo that a search for similar ones starts from: the shown frame when `library` holds it, or the page.
    public func searchedPhoto(in library: TimelineSnapshot) -> PhotoUID {
        return library.index(of: current.uid) == nil ? baseCurrent.uid : current.uid
    }

    /// Contextual keyboard/button navigation. A visible burst/series filmstrip is a nested selection, so
    /// left/right first move through series members; at the series edges they fall through to the adjacent
    /// library item, matching keyboard accessibility expectations for an active sub-selection.
    public func nextInContext() {
        if let selected = burstSelection.selectNext() {
            loadDisplayedItem(selected)
            return
        }
        next()
    }

    public func previousInContext() {
        if let selected = burstSelection.selectPrevious() {
            loadDisplayedItem(selected)
            return
        }
        previous()
    }

    public func selectBurstIndex(_ newIndex: Int) {
        guard let selected = burstSelection.selectIndex(newIndex) else { return }
        loadDisplayedItem(selected)
    }

    /// In-memory cache of already-loaded full-resolution images and previews (shared across viewer instances) so
    /// reopening / re-navigating to a photo is instant and never re-shows the spinner.
    private static let fullImageCacheCountLimit = 8
    private static let fullImageCacheByteLimit = 512 * 1024 * 1024
    private final class CachedSharpImage: NSObject {
        let image: NSImage
        /// The largest request that the image satisfies, or 0 for a preview.
        let pixelSize: Int

        init(image: NSImage, pixelSize: Int) {
            self.image = image
            self.pixelSize = pixelSize
        }
    }
    private static let fullImageCache: NSCache<NSString, CachedSharpImage> = {
        let c = NSCache<NSString, CachedSharpImage>()
        c.countLimit = fullImageCacheCountLimit
        c.totalCostLimit = fullImageCacheByteLimit
        return c
    }()
    private struct FullImageCacheScope: Equatable {
        let cacheID: ObjectIdentifier
        let lease: CacheWriterGeneration.SessionToken
    }
    private static var fullImageCacheScope: FullImageCacheScope?

    private static func prepareFullImageCache(
        cache: ThumbnailCache?,
        lease: CacheWriterGeneration.SessionToken?
    ) {
        guard let cache, let lease else {
            fullImageCache.removeAllObjects()
            fullImageCacheScope = nil
            return
        }
        let scope = FullImageCacheScope(cacheID: ObjectIdentifier(cache), lease: lease)
        if fullImageCacheScope != scope {
            fullImageCache.removeAllObjects()
            fullImageCacheScope = scope
        }
    }

    /// A pending photo can change in Apple Photos before it uploads, so it always reloads from the device.
    private static func cacheFullImage(_ image: NSImage, pixelSize: Int, for uid: PhotoUID) {
        guard !uid.isLocalPending else { return }
        fullImageCache.setObject(
            CachedSharpImage(image: image, pixelSize: pixelSize),
            forKey: uid.cacheKey,
            cost: decodedImageCost(image)
        )
    }

    /// Governor-driven memory-pressure response for the shared full-resolution viewer cache - the
    /// single most jetsam-prone RAM consumer. `scale` lowers the cost limit; `purge` drops every held
    /// decode now (a revisit re-decodes from disk/network - never a crash). Static + thread-safe
    /// NSCache, callable from the governor without touching a viewer instance.
    public static func applyMemoryPressure(scale: Double, purge: Bool) {
        let clamped = min(1, max(0, scale))
        fullImageCache.totalCostLimit = max(1, Int(Double(fullImageCacheByteLimit) * clamped))
        if purge { fullImageCache.removeAllObjects() }
    }

    private static func decodedImageCost(_ image: NSImage) -> Int {
        let representationCost =
            image.representations.map { rep -> Int in
                if let bitmap = rep as? NSBitmapImageRep, bitmap.bytesPerRow > 0, bitmap.pixelsHigh > 0 {
                    return bitmap.bytesPerRow * bitmap.pixelsHigh
                }
                guard rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return 0 }
                return rep.pixelsWide * rep.pixelsHigh * 4
            }.max() ?? 0
        let fallbackCost = Int(max(1, image.size.width) * max(1, image.size.height) * 4)
        return max(1, representationCost, fallbackCost)
    }

    /// Wraps the Core `CGImage` decode as AppKit image. The heavy ImageIO decode still runs off the main actor.
    private nonisolated static func decodeFullImage(_ data: Data, maxPixelSize: Int? = nil) -> NSImage? {
        guard
            let cg = PhotoPerformanceSignposts.viewer.interval(
                "viewer.decode",
                {
                    ViewerFullImageDecoder.decodeCGImage(data, maxPixelSize: maxPixelSize)
                })
        else {
            return maxPixelSize == nil ? NSImage(data: data) : nil
        }
        return appKitImage(cg)
    }

    private nonisolated static func decodePreviewImage(_ data: Data) -> NSImage? {
        guard
            let cg = ViewerFullImageDecoder.decodeCGImage(
                data,
                maxPixelSize: ViewerImageLoadPolicy.maxDisplayPixelSize
            )
        else { return nil }
        return appKitImage(cg)
    }

    private nonisolated static func appKitImage(_ cg: CGImage) -> NSImage {
        NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// Recognizes text in the displayed still once the sharp image is shown. The view restarts it whenever the
    /// displayed image changes; a result for a photo that is no longer shown is dropped.
    public func refreshLiveText() async {
        guard isSharp, player == nil, let image,
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else {
            liveTextAnalysis = nil
            return
        }
        let uid = current.uid
        let analysis = await ViewerLiveText.analysis(of: cgImage, shownBy: image)
        guard !Task.isCancelled, current.uid == uid, self.image === image else { return }
        liveTextAnalysis = analysis
        if analysis == nil { liveTextHighlighted = false }
    }

    private func loadCurrent(keepingSeries: Bool = false) {
        burstTask?.cancel()
        if !keepingSeries { burstSelection.reset() }
        let item = baseCurrent
        editedOriginal.pageChanged(to: item.uid)
        revert.pageChanged()
        editedOriginalLookup.settled(on: item, provider: editedOriginalProvider) { [weak self] base, original in
            self?.editedOriginal.record(original, of: base.uid)
        }
        if !keepingSeries {
            burstSelection.seedKnownGroup(
                for: item, knownItems: item.burstMemberUIDs.compactMap(pages.item(for:)))
        }
        loadDisplayedItem(current)
        if !keepingSeries || isLoadingBurst { loadBurstGroupIfNeeded(for: item) }
    }

    private func loadDisplayedItem(_ item: PhotoItem, autoplay: Bool = true) {
        visibleThumbnail?.select(item.uid)
        originalLoadGeneration &+= 1
        cancelPageLoads()
        liveTextAnalysis = nil
        liveTextHighlighted = false
        video.reset()
        motion.teardown()
        originalProgress = 0
        isLoadingOriginal = false
        originalLoadFailed = false
        loadedSharpPixelSize = 0
        requestedSharpPixelSize = 0
        if showInfo { loadMetadata() }  // keep the open panel in sync when navigating
        resolvePlaceName(for: item)  // top-bar POI headline (debounced; skips photos flicked past)
        guard sessionIsCurrent() else {
            image = nil
            isSharp = false
            return
        }
        // Instant: if we already have the sharp original cached, show it - no spinner, no network.
        let cached = Self.fullImageCache.object(forKey: item.uid.cacheKey)
        if item.isLoopingLivePhoto { prepareMotion(for: item) }
        let hasSharpStill = (cached?.pixelSize ?? 0) > 0
        if let cached, hasSharpStill {
            image = cached.image
            isSharp = true
            loadedSharpPixelSize = cached.pixelSize
            requestedSharpPixelSize = cached.pixelSize
            guard hasPendingMotion(for: item) else { return }
        } else {
            // Show a preview or thumbnail while navigating. Only the photo we land on loads its original.
            if let cached {
                image = cached.image
            } else if let visibleThumbnail {
                image = visibleThumbnail.memoryImage(for: item.uid)
            } else {
                image = feed.memoryImage(for: item.uid)
            }
            isSharp = false
        }

        let generation = originalLoadGeneration
        startedLoadCount += 1
        loadTask = Task {
            defer { self.finishedLoadCount += 1 }
            if pageDwell > .zero { await self.navigationPause(pageDwell) }
            guard !Task.isCancelled, self.isDisplaying(item), self.sessionIsCurrent() else { return }

            self.waitingMotionTask = nil
            if self.hasPendingMotion(for: item) {
                self.prepareMotion(for: item)
            }
            guard !hasSharpStill, generation == self.originalLoadGeneration else { return }
            if self.image == nil {
                // A Duplicates copy reads only its cached thumbnail here, so the preview below never waits for it.
                let thumb: NSImage?
                if let visibleThumbnail = self.visibleThumbnail {
                    thumb = await visibleThumbnail.cachedImage(for: item.uid)
                } else {
                    thumb = await self.feed.image(for: item.uid)
                }
                guard !Task.isCancelled, self.isDisplaying(item), self.sessionIsCurrent() else { return }
                if let thumb { self.image = thumb }
            }
            // Larger preview for a crisper interim image (disk-cached for offline browsing).
            var hasDisplayPreview = cached != nil
            if !hasDisplayPreview, let preview = await self.loadPreviewImage(item.uid), !Task.isCancelled,
                self.isDisplaying(item), self.sessionIsCurrent()
            {
                self.image = preview
                Self.cacheFullImage(preview, pixelSize: 0, for: item.uid)
                hasDisplayPreview = true
            }
            guard !Task.isCancelled, self.isDisplaying(item), self.sessionIsCurrent() else { return }

            await self.resolveMedia(for: item, needsDisplayFallback: !hasDisplayPreview, autoplay: autoplay)
        }
    }

    private func cancelPageLoads() {
        loadTask?.cancel()
        loadTask = nil
        waitingMotionTask?.cancel()
        waitingMotionTask = nil
    }

    private func hasPendingMotion(for item: PhotoItem) -> Bool {
        motion.loadState == .idle && !item.isLoopingLivePhoto
            && LivePhotoMotionPolicy.shouldPrepare(item: item, hasStreamer: streamer != nil)
    }

    private func prepareMotion(for item: PhotoItem) {
        motion.prepare(for: item, streamer: streamer) { [weak self] in self?.isDisplaying(item) ?? false }
    }

    private func loadBurstGroupIfNeeded(
        for item: PhotoItem, then finish: (@MainActor (PhotoViewerModel) -> Void)? = nil
    ) {
        guard burstSelection.beginLoadingIfCandidate(item) else { return }
        guard let burstProvider else {
            burstSelection.failLoading()
            finish?(self)
            return
        }
        burstTask = Task { [weak self, burstProvider] in
            let group = try? await burstProvider.burstGroup(containing: item.uid)
            guard !Task.isCancelled, let self, self.isBaseCurrent(item) else { return }
            if let group {
                self.burstSelection.applyLoadedGroup(group, containing: item)
            } else {
                self.burstSelection.failLoading()
            }
            finish?(self)
        }
    }

    /// The preview, from disk when it is there, so the viewer stays browseable offline.
    private func loadPreviewImage(_ uid: PhotoUID) async -> NSImage? {
        guard sessionIsCurrent(),
            let preview = try? await previewProvider.preview(for: uid, decode: { Self.decodePreviewImage($0) }),
            sessionIsCurrent()
        else { return nil }
        return preview
    }

    // MARK: - Media resolution (image vs video)

    /// Selects the media path after resolving the item's actual type. The SDK does not always expose a useful
    /// MIME type, so the streaming probe performs a lightweight metadata check and rejects images before key
    /// setup. Videos then use byte-range streaming while images continue through the original-data path.
    private func resolveMedia(for item: PhotoItem, needsDisplayFallback: Bool, autoplay: Bool) async {
        let reconnectAfter = ConnectionLossWait.shared.restorationToken(for: item.uid)
        var silentRetries = 0
        while let delay = await resolveMediaOnce(
            for: item, needsDisplayFallback: needsDisplayFallback, silentRetries: silentRetries,
            reconnectAfter: reconnectAfter, autoplay: autoplay)
        {
            // The failure goes away by itself, for example a rate limit: wait behind the loading indicator and ask
            // again. A new load of the viewer cancels this task, and so does the next item.
            video.setResolving()
            await silentRetryWait(delay)
            guard !Task.isCancelled, isDisplaying(item), sessionIsCurrent() else { return }
            silentRetries += 1
        }
    }

    /// One attempt to resolve the media. Returns the wait before another attempt when the video failure should be
    /// retried silently, otherwise nil.
    private func resolveMediaOnce(
        for item: PhotoItem, needsDisplayFallback: Bool, silentRetries: Int,
        reconnectAfter: ConnectionLossWait.RestorationToken?, autoplay: Bool
    ) async -> Duration? {
        guard sessionIsCurrent() else { return nil }
        guard let streamer else {
            if item.isVideo {
                video.fail(.streamURLUnavailable, uid: item.uid)
            } else {
                await loadBoundedStillIfNeeded(for: item, needsDisplayFallback: needsDisplayFallback)
            }
            return nil
        }
        video.setResolving()
        logViewer(item, strategy: "resolving", kind: nil)
        let preparationActivity = LibraryRuntimeState.shared.beginActivity(.videoPlayback)
        defer { preparationActivity.end() }
        do {
            let stream = try await streamer.makeStreamingAsset(for: item.uid)
            guard !Task.isCancelled, self.isDisplaying(item), self.sessionIsCurrent() else {
                stream.close()
                return nil
            }
            isLoadingOriginal = false
            logViewer(item, strategy: "range", kind: .video)
            video.playStreaming(
                asset: stream.asset, retaining: stream, uid: item.uid, reconnectAfter: reconnectAfter,
                autoplay: autoplay)
        } catch is VideoStreamError {
            // A non-video server MIME uses the image path.
            guard !Task.isCancelled, self.isDisplaying(item), self.sessionIsCurrent() else { return nil }
            video.reset()
            logViewer(item, strategy: "image", kind: .image)
            await loadBoundedStillIfNeeded(for: item, needsDisplayFallback: needsDisplayFallback)
        } catch {
            // A real video (or unknown) whose stream setup failed stays failed rather than writing a
            // decrypted full-video temp file.
            guard !Task.isCancelled, self.isDisplaying(item), self.sessionIsCurrent() else { return nil }
            video.reset()
            if item.isVideo {
                let failure = VideoPlaybackError.classify(error)
                if let delay = VideoPreparationRetry.nextDelay(
                    after: error, retries: silentRetries, delays: silentRetryDelays)
                {
                    return delay
                }
                let reconnect = VideoPlaybackReconnect(
                    failure: .init(uid: item.uid, after: reconnectAfter, error: error, source: streamer),
                    autoplay: autoplay)
                video.fail(failure, uid: item.uid, reconnect: reconnect)
            } else {
                await loadBoundedStillIfNeeded(for: item, needsDisplayFallback: needsDisplayFallback)
            }
        }
        return nil
    }

    /// Loads the bounded still of a Live Photo or of an item that needs the display fallback; any other item keeps
    /// its preview.
    private func loadBoundedStillIfNeeded(for item: PhotoItem, needsDisplayFallback: Bool) async {
        guard item.isLivePhoto || needsDisplayFallback else { return }
        await loadOriginalBytes(
            for: item,
            maxPixelSize: ViewerImageLoadPolicy.maxDisplayPixelSize,
            useOfflineOriginalCache: needsDisplayFallback
        )
    }

    /// Loads an original representation on demand. A byte-stream provider feeds the incremental decoder in bounded
    /// chunks. The whole-file `Data` path serves hosts without that capability and the Offline Library cache.
    private func loadOriginalBytes(
        for item: PhotoItem,
        maxPixelSize: Int? = nil,
        useOfflineOriginalCache: Bool = false
    ) async {
        guard sessionIsCurrent() else { return }
        originalLoadGeneration &+= 1
        let generation = originalLoadGeneration
        let targetPixelSize = maxPixelSize ?? .max
        requestedSharpPixelSize = max(requestedSharpPixelSize, targetPixelSize)
        isLoadingOriginal = true
        originalLoadFailed = false
        let progressAdmission = ViewerProgressAdmission()
        defer { progressAdmission.close() }
        let ref = Weak(self)
        let reportProgress: @Sendable (Double) -> Void = { p in
            guard let sample = progressAdmission.admit(p) else { return }
            Task { @MainActor in
                guard progressAdmission.isCurrent(sample) else { return }
                ref.value?.updateDownloadProgress(sample.fraction, for: item, generation: generation)
            }
        }
        do {
            let full: NSImage?
            var persist: EncryptedOriginalProvider.Write?
            if useOfflineOriginalCache, !item.uid.isLocalPending, let originalProvider {
                let result = try await originalProvider.originalBytes(for: item.uid, onProgress: reportProgress) {
                    Self.decodeFullImage($0, maxPixelSize: maxPixelSize)
                }
                full = result.decoded
                persist = result.persist
            } else if let originalByteStreamer {
                let cg = try await ViewerFullImageDecoder.decodeStreamedCGImage(
                    from: originalByteStreamer,
                    uid: item.uid,
                    maxPixelSize: maxPixelSize,
                    onProgress: reportProgress
                )
                full = cg.map(Self.appKitImage)
            } else {
                let original = try await media.originalData(for: item.uid, onProgress: reportProgress)
                full = await Task.detached(priority: .userInitiated) {
                    Self.decodeFullImage(original, maxPixelSize: maxPixelSize)
                }.value
            }
            guard !Task.isCancelled, originalLoadGeneration == generation,
                self.isDisplaying(item), self.sessionIsCurrent()
            else { return }
            isLoadingOriginal = false
            if let full {
                image = full
                isSharp = true
                loadedSharpPixelSize = max(
                    loadedSharpPixelSize,
                    ViewerImageLoadPolicy.satisfiedPixelSize(decoded: full.size, maxPixelSize: targetPixelSize))
                requestedSharpPixelSize = loadedSharpPixelSize
                originalLoadFailed = false
                video.reset()
                Self.cacheFullImage(full, pixelSize: loadedSharpPixelSize, for: item.uid)
                await persist?()
            } else {
                requestedSharpPixelSize = loadedSharpPixelSize
                originalLoadFailed = true
                // A host with a streamer got here, so a later fetch or decode can still succeed: keep Retry.
                video.fail(.unknown(detail: "originalDecodeFailed"), uid: item.uid)
                logViewer(item, strategy: "streamRequired", kind: .video)
            }
        } catch is CancellationError {
            guard originalLoadGeneration == generation else { return }
            isLoadingOriginal = false
            requestedSharpPixelSize = loadedSharpPixelSize
        } catch {
            guard originalLoadGeneration == generation else { return }
            isLoadingOriginal = false
            requestedSharpPixelSize = loadedSharpPixelSize
            originalLoadFailed = true
            // Keep showing the best interim image (thumbnail/preview).
        }
    }

    /// Requests a bounded sharp representation after the user zooms. Page appearance never calls this method.
    public func requestOriginal(maxPixelSize: Int? = ViewerImageLoadPolicy.maxZoomedPixelSize) {
        let item = current
        let requested = maxPixelSize ?? .max
        guard !item.isVideo, sessionIsCurrent(), loadedSharpPixelSize < requested,
            requestedSharpPixelSize < requested
        else { return }
        requestedSharpPixelSize = requested
        // Invalidate the smaller in-flight load before cancellation reaches its progress and completion callbacks.
        originalLoadGeneration &+= 1
        if waitingMotionTask == nil, hasPendingMotion(for: item) {
            // Let the page's original pause finish for motion while the zoom replaces its still-image load.
            waitingMotionTask = loadTask
        } else {
            loadTask?.cancel()
        }
        loadTask = Task { [weak self] in
            await self?.loadOriginalBytes(
                for: item,
                maxPixelSize: maxPixelSize,
                useOfflineOriginalCache: true
            )
        }
    }

    /// Re-runs resolution for the current item (the "Retry" button in the failure overlay).
    public func retry(autoplay: Bool = true) {
        guard current.isVideo || videoState.error != nil else { return }
        loadDisplayedItem(current, autoplay: autoplay)
    }

    /// Pushes real download progress into the state (used by the `@Sendable` progress callback via a
    /// weak box, so the callback never captures the non-Sendable view model directly).
    private func updateDownloadProgress(_ p: Double, for item: PhotoItem, generation: UInt64) {
        guard originalLoadGeneration == generation, current.uid == item.uid else { return }
        originalProgress = p
    }

    private func logViewer(_ item: PhotoItem, strategy: String, kind: MediaKind?) {
        PhotoDiagnostics.shared.emit(
            "VideoViewer",
            videoViewerLogFields(
                mime: item.mediaType,
                detectedKind: kind,
                state: videoState,
                strategy: strategy,
                localURLExists: false,
                assetPlayable: player?.currentItem?.status == .readyToPlay,
                playerItemStatus: player?.currentItem?.status.rawValue ?? 0,
                error: nil
            ))
    }
}
