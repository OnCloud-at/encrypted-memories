import AlbumCore
import AlbumsFeature
import DesignSystemCore
import Foundation
import LibrarySourceRuntime
import MLSearchAppleAdapter
import MLSearchCore
import MLSearchFeature
import MapUIKitAdapter
import MediaByteCache
import MediaCacheCore
import MediaCacheUIKitAdapter
import MediaFeedCore
import MediaLocationCore
import Observation
import PhotoLibraryBackupAdapter
import PhotosCore
import ProtonAuth
import ProtonDriveBackend
import SwiftUI
import TimelineCore
import UIKit
import UploadCore
import UploadFeature

@MainActor private struct MobileAccountOwners {
    let previousTeardown: Task<Void, Never>?
    let facade: ProtonClientFacade?
    let load: Task<Void, Never>?
    let transition: Task<Void, Never>?
    let prefetch: Task<Void, Never>?
    let favorites: Task<Void, Never>?
    let cacheClear: Task<Void, Never>?
    let series: Task<Void, Never>?
    let retry: Task<Void, Never>?
    let scopeRecovery: Task<Void, Never>?
    let photoBackup: PhotoLibraryBackupController?
    let pending: RetiredPendingGrid
    /// Closes of retired pending grid pairs that still run, also those of a load that a newer load cancelled.
    let pendingCloses: [Task<Void, Never>]
    let albumSync: AlbumSyncController?
    let feed: UIKitThumbnailFeed?
    let refresh: LibraryRefreshCoalescer
    let uploadRefresh: TimelineUploadRefreshCoordinator
    let changeMonitor: LibraryChangeMonitor
    let locationSession: LocationCrawlSession
    let crawl: LocationCrawl
    let crawlStarter: Task<Void, Never>?
    let locationIndex: PhotoLocationIndex
    let viewedMediaCaches: [ThumbnailCache]
    let smartSearch: AppleSmartSearchSession
    let sourceAnalysis: LibrarySourceAnalysisSession
    let assets: MLAssetUniverse
    let thumbnailUpdates: LibraryThumbnailUpdateCoordinator
    var smartSearchShutdown: Task<Void, Never>?
    var sourceAnalysisShutdown: Task<Void, Never>?
    var thumbnailShutdown: Task<Void, Never>?

    mutating func stopSearch(stopSourceAnalysis: () -> Task<Void, Never>?) {
        smartSearchShutdown = smartSearch.stop()
        sourceAnalysisShutdown = stopSourceAnalysis()
    }

    func makeCoordinator(
        signingOut: Bool, purge: AccountOwnerGraphFactory.Shutdown?
    ) throws -> AccountTeardownCoordinator {
        let caches: AccountOwnerGraphFactory.Shutdown? =
            signingOut
            ? { @MainActor @Sendable in
                await Task.detached(priority: .utility) {
                    viewedMediaCaches.forEach { $0.clearForSignOut() }
                    VideoByteRangeCache.shared.clearAll()
                }.value
            } : nil
        let logs: AccountOwnerGraphFactory.Shutdown? =
            signingOut ? { @MainActor @Sendable in await DebugLog.flush() } : nil
        let closePendingSession: AccountOwnerGraphFactory.Shutdown? = pending.session.map { session in
            { @MainActor @Sendable in await session.close() }
        }
        // The purge deletes the account directory; the pending store must be closed first.
        let closePendingStore: AccountOwnerGraphFactory.Shutdown? = pending.store.map { store in
            { @MainActor @Sendable in store.close() }
        }
        return try AccountOwnerGraphFactory.makeCoordinator(
            profile: signingOut ? .mobileSignOut : .mobileRetry,
            platformTasks: {
                await previousTeardown?.value
                // Capture is the single retry policy: both owners are nil for a plain retry.
                await retry?.value
                await scopeRecovery?.value
                await transition?.value
                await load?.value
                for close in pendingCloses { await close.value }
                await prefetch?.value
                await favorites?.value
                await cacheClear?.value
                await thumbnailShutdown?.value
                await refresh.cancel()
                await uploadRefresh.cancel()
                await changeMonitor.reset()
                await feed?.stopPrefetch()
            },
            smartSearch: {
                await smartSearchShutdown?.value
                await sourceAnalysisShutdown?.value
            },
            locationCrawl: {
                await crawlStarter?.value
                await crawl.cancel()
                if signingOut {
                    locationIndex.replaceAll([])
                    locationIndex.updateScanProgress(PhotoLocationScanProgress())
                }
            }, folderBackup: nil,
            closePendingSession: closePendingSession,
            photoBackup: { await photoBackup?.shutdown() }, closePendingStore: closePendingStore,
            albumSync: { await albumSync?.shutdown() }, facade: { await facade?.shutdown() },
            caches: caches, logs: logs, purge: purge)
    }
}

/// Captures the account/load generation that owns one user-initiated library mutation. Backend calls may ignore
/// cooperative cancellation, so every continuation must validate this lease before it publishes local state.
struct MobileLibraryMutationLease: Equatable, Sendable {
    let loadToken: Int
    let sessionUID: String

    func isCurrent(loadToken: Int, sessionUID: String?) -> Bool {
        self.loadToken == loadToken && self.sessionUID == sessionUID
    }
}

struct MobileScopeRecoveryIdentity: Equatable, Sendable {
    let failedSession: ProtonSession
    let failedLoadGeneration: Int
    let requestID: UInt64

    func matches(
        session: ProtonSession?,
        loadGeneration: Int,
        activeIdentity: MobileScopeRecoveryIdentity?
    ) -> Bool {
        session == failedSession
            && loadGeneration == failedLoadGeneration &+ 1
            && activeIdentity == self
    }
}

private struct MobileLibraryRefreshResult: Sendable {
    let outcome: LibraryChangeRefreshOutcome
    let failureReason: TimelineRefreshFailureReason?
    /// True when the refresh succeeded and the loaded content equals the content that was already shown. Only the
    /// upload-refresh work reads it; the change monitor consumes `outcome` and ignores it.
    var contentUnchanged = false
}

/// Owns the single terminal-recovery task. Scheduling is synchronous on the main actor, so retry, sign-out, and
/// session replacement can observe and join the task before any recovery suspension occurs.
@MainActor
final class MobileScopeRecoveryCoordinator {
    private(set) var activeIdentity: MobileScopeRecoveryIdentity?
    private(set) var task: Task<Void, Never>?

    var isActive: Bool { task != nil }

    @discardableResult
    func schedule(
        identity: MobileScopeRecoveryIdentity,
        prepare: @MainActor @Sendable () -> Void,
        operation: @MainActor @Sendable @escaping () async -> Void
    ) -> Bool {
        guard task == nil, activeIdentity == nil else { return false }
        activeIdentity = identity
        prepare()
        let scheduled = Task { @MainActor [weak self] in
            await operation()
            self?.finish(identity: identity)
        }
        task = scheduled
        return true
    }

    @discardableResult
    func joinIfActive() async -> Bool {
        guard let task else { return false }
        await task.value
        return true
    }

    /// Invalidates the identity before cancellation. A late completion from this task cannot clear a newer task.
    func cancel() -> Task<Void, Never>? {
        let activeTask = task
        activeIdentity = nil
        task = nil
        activeTask?.cancel()
        return activeTask
    }

    private func finish(identity: MobileScopeRecoveryIdentity) {
        guard activeIdentity == identity else { return }
        activeIdentity = nil
        task = nil
    }
}

/// Runs the ordered asynchronous half of terminal scope recovery. The identity gate is checked after every
/// suspension, so an old session cannot purge or rebuild a replacement session.
@MainActor
struct MobileScopeRecoveryDriver {
    let isCurrent: @MainActor @Sendable () -> Bool
    /// Runs first, before any owner stops: from here a stop anywhere in the recovery leaves the purge pending.
    let recoveryStarted: @MainActor @Sendable () -> Void
    let joinRetry: @MainActor @Sendable () async -> Void
    let retireOwners: @MainActor @Sendable () async -> Void
    /// Returns whether the purge left nothing of the lost scope behind.
    let purgeLostScope: @MainActor @Sendable () async -> Bool
    /// Runs instead of `rebuild` when the purge was partial: the recovery is not done, and Retry runs the purge again.
    let purgeFailed: @MainActor @Sendable () -> Void
    let rebuild: @MainActor @Sendable () -> Void

    func run() async {
        guard !Task.isCancelled, isCurrent() else { return }
        recoveryStarted()
        await joinRetry()
        guard !Task.isCancelled, isCurrent() else { return }
        await retireOwners()
        guard !Task.isCancelled, isCurrent() else { return }
        let purged = await purgeLostScope()
        guard !Task.isCancelled, isCurrent() else { return }
        guard purged else {
            purgeFailed()
            return
        }
        rebuild()
    }
}

/// Owns the signed-in iOS/iPadOS account and composes the shared backend and thumbnail feed. The shared
/// `TimelineViewModel` of each account runtime loads, refreshes, trashes and restores the library; this model wires it
/// to the account (backup, pending grid, locations, Smart Search) and keeps the iOS presentation.
/// `@Observable` invalidates views per property, so non-grid tabs do not observe timeline snapshots.
@MainActor
@Observable
final class MobileLibraryModel {
    private enum TeardownFailure: Error {
        case purgeFailed
    }

    /// The one backend policy of the iOS app: the backend, the scope recovery and On This Day use the same caches and
    /// the same library directory.
    static let backendPolicy = ProtonDriveBackendPolicy.standard(
        libraryDatabasePolicy: ProtonDriveBackendPolicy.mobileLibraryDatabasePolicy)

    /// The shared timeline model of the current account runtime. It loads, refreshes, trashes and restores the whole
    /// library; this model wires it to the account and keeps the iOS presentation.
    private(set) var timeline: TimelineViewModel?
    /// The timeline model of the runtime that a retry replaces. It keeps the photos of the earlier runtime visible
    /// until the next runtime has its own model.
    private var retainedTimeline: TimelineViewModel?
    private var shownTimeline: TimelineViewModel? { timeline ?? retainedTimeline }
    /// The account that On This Day of every window belongs to; nil while signed out.
    var onThisDayAccount: OnThisDayAccount? {
        // The account directory of the backend policy that also holds the account's library.
        session.map {
            OnThisDayAccount.sealed(
                uid: $0.uid, keyPassword: $0.keyPassword,
                libraryBaseDirectory: Self.backendPolicy.libraryDatabaseBaseDirectory)
        }
    }
    /// The hidden memories of the signed-in account for Settings, built once per account.
    @ObservationIgnored let onThisDayHiddenMemories = OnThisDayHiddenMemoriesSlot()
    /// The library model that On This Day of every window follows.
    var onThisDayTimeline: TimelineViewModel? { shownTimeline }
    /// Every replaced timeline model moves this past every revision it showed, so `timelineRevision` and `gridRevision`
    /// keep growing and one value never names two contents.
    private var revisionBase: UInt64 = 0
    /// The highest `gridRevision` that was read, the bound for the next timeline model's revisions.
    @ObservationIgnored private var highestGridRevision: UInt64 = 0
    /// The load state while no timeline model runs: before the backend exists, while a retry builds the next one,
    /// and when opening the account failed.
    private var hostLoadState: LibraryLoadState = .initial

    /// Shared onboarding and loading policy. See `LibraryLoadState`. A lost Drive scope recovers without showing the
    /// failure of the load that found it.
    var loadState: LibraryLoadState {
        guard let timeline, timeline.initialLoadFailureReason != .scopeAccessLost else { return hostLoadState }
        return timeline.initialLibraryLoadState
    }

    var isCompletelyEmpty: Bool {
        loadState.isCompletelyEmpty
            && LibraryEmptyPolicy.isCompletelyEmpty(
                knownItemCount: snapshot.count, authority: primaryInventoryAuthority
            )
    }
    /// Immutable whole-library snapshot of the timeline model. Its index provides O(1) and O(k) lookups for viewer,
    /// share, and trash actions without scanning the library. Reading the content revision registers the
    /// observation that the snapshot itself does not carry.
    var snapshot: TimelineSnapshot {
        guard let shownTimeline else { return TimelineSnapshot() }
        _ = shownTimeline.wholeLibraryContentRevision
        return shownTimeline.wholeLibraryTimeline
    }
    /// Changes only when a new canonical snapshot is published. Secondary grids use it to refresh their one
    /// indexed projection without recomputing it for unrelated SwiftUI state changes.
    var timelineRevision: UInt64 { revisionBase &+ (shownTimeline?.wholeLibraryContentRevision ?? 0) }
    var isProvisionalPresentation: Bool { shownTimeline?.isProvisionalPresentation ?? false }
    /// The ordered items, for the grid and callers that pass the whole list (e.g. the viewer pager). Reads
    /// register a dependency on the snapshot, so a timeline change invalidates only views that read items.
    var items: [PhotoItem] { snapshot.items }
    /// Timeline sections for the shared section-based `TimelineSearch` filter.
    var sections: [TimelineSection] { shownTimeline?.currentSections ?? [] }
    /// Server favorites, writes in flight, and read state. Loading is independent of the timeline so a slow
    /// favorite endpoint never delays first thumbnails.
    private(set) var favoriteState = FavoriteState()
    /// Authoritative server favorite identities used by shared search semantics.
    var favoriteUIDs: Set<PhotoUID> { favoriteState.favorites }
    /// Favorites cannot be filtered honestly until the independent authoritative endpoint has settled.
    var favoriteFilterAvailability: FavoriteState.Availability { favoriteState.availability }
    /// Viewer and grid favorite buttons share one in-flight set. A repeated tap for the same identity cannot
    /// issue a second write while the first partial-success contract is still settling.
    var favoriteMutationsInFlight: Set<PhotoUID> { favoriteState.inFlight }
    private(set) var thumbnailFeed: UIKitThumbnailFeed?
    /// Keep the launch activity pill until known missing thumbnails finish, as well as later new-asset batches.
    var isBackgroundLoading: Bool { isThumbnailPrefetchLoading || isNewAssetThumbnailLoading }
    var showsRefreshActivity: Bool { timeline?.showsRefreshActivity == true }
    private var isThumbnailPrefetchLoading = false
    private var isNewAssetThumbnailLoading = false
    /// Automatic suggestion scans must wait for the library's startup and thumbnail work.
    var allowsAutomaticSuggestionRefresh: Bool {
        initialLibraryLoadSettled && loadState.hasSettled && !isBackgroundLoading && !isRefreshingLibrary
    }
    /// A complete local inventory can restore its matching suggestions before server validation or thumbnails.
    /// Source recovery still retires the account-owned scheduler before admitting replacement content.
    var allowsSuggestionCacheRestore: Bool {
        favoriteFilterAvailability == .available && allowsFirstPaintSuggestions
    }
    /// The last saved rows carry no result set, so they need neither the favorites nor a finished refresh. They
    /// show while the library on screen is known and its account scope is open.
    var allowsFirstPaintSuggestions: Bool {
        loadState.knownCount != nil && !isRecoveringScope && !isSigningOut
    }
    /// Indicates that explicit sign-out is closing account owners and deleting account data.
    /// Transient session replacement does not set this flag.
    private(set) var isSigningOut = false
    /// Indicates that explicit sign-out closed every account owner but could not finish the local-data purge.
    /// The durable purge marker remains armed, so retry or the next process launch must finish cleanup.
    private(set) var signOutCleanupFailed = false
    /// Invalidates every presentation that can retain providers or rows from a lost Drive scope. Recovery keeps
    /// this state active until the replacement backend exists.
    private(set) var isRecoveringScope = false
    private(set) var scopePresentationRevision: UInt64 = 0
    private let thumbnailUpdateCoordinator = LibraryThumbnailUpdateCoordinator()

    /// The shared backend, exposed so the Albums / Map / Viewer tabs can reuse it without re-building anything.
    private(set) var backend: (any PhotosBackend)?
    private(set) var facade: ProtonClientFacade? {
        didSet {
            guard facade !== oldValue else { return }
            replaceDuplicates(using: facade?.exactDuplicates)
            // The Collections tab scans for duplicates only when it appears. A merge that the end of the app left open
            // is checked now, so a group whose copies both left the library comes back without that visit. A new
            // account or a sign-out ends the check of the earlier one; its merges stay open in its journal.
            duplicatesLifetime.checkPendingMerges(of: facade?.exactDuplicates)
        }
    }
    /// The Duplicates screen of this account. Nil while the account cannot merge duplicates.
    private(set) var duplicates: ExactDuplicatesModel?
    @ObservationIgnored let duplicatesLifetime = ExactDuplicatesAccountLifetime()
    /// Merge All goes on in the background, with the progress on a system card (#1991).
    @ObservationIgnored private var mergeTask: ContinuedProcessingTask?

    private func submitMerge() {
        guard let duplicates else { return }
        let id = duplicates.mergeID
        mergeTask = ContinuedProcessingTask(
            kind: .duplicatesMerge, identifierPrefix: ContinuedProcessingTask.duplicatesMergePrefix,
            title: ExactDuplicatesContinuedMerge.title, subtitle: ExactDuplicatesContinuedMerge.preparingSubtitle
        ) { [weak duplicates] in
            guard let duplicates, duplicates.mergeID == id, duplicates.isMergingAll else { return nil }
            return { completion, report in
                ExactDuplicatesContinuedMerge(model: duplicates, completion: completion, report: report)
            }
        }
        mergeTask?.submission.submitIfAllowed(owesWork: true)
    }

    /// The merger of the Duplicates screen, which Empty Recently Deleted asks before it deletes anything.
    @ObservationIgnored private(set) var duplicateFinder: (any ExactDuplicateMerging)?
    /// Shared create/list/add state machine used by every native album presentation in this session.
    private(set) var albumActions: AlbumActionCoordinator?
    /// Account-scoped Photos-library backup controller shared with macOS.
    private(set) var photoBackup: PhotoLibraryBackupController?
    /// The pending grid of this account and its lists, shared with macOS. `PendingGridConnection` describes each one.
    @ObservationIgnored private let pendingGridConnection = PendingGridConnection()
    var pendingGrid: PendingGridSession? { pendingGridConnection.session }
    /// The grid's view of the library: Proton photos plus pending local photos. The timeline model merges it.
    private(set) var pendingPresentation = PendingTimelinePresentation.empty {
        didSet { timeline?.setPendingPresentation(pendingPresentation) }
    }
    var pendingTrash: PendingTrashPresentation { pendingGridConnection.trash }
    var excludedPendingTiles: [PendingTile] { pendingGridConnection.excludedTiles }
    var pendingFavoriteRevision: UInt64 { pendingGridConnection.favoriteRevision }
    /// Offers to undo the last delete of pending photos.
    var undoNotice: UndoNoticeContent?
    /// Favorites as the app shows them, including the intents of pending photos.
    var displayedFavoriteUIDs: Set<PhotoUID> {
        _ = pendingFavoriteRevision
        return pendingGrid?.displayedFavorites(favoriteUIDs) ?? favoriteUIDs
    }
    /// Viewer media: pending photos from Apple Photos, every other photo from Proton.
    var viewerMedia: LocalPendingMediaRouter {
        LocalPendingMediaRouter(remote: backend, remoteVideo: backend, imageRequest: PhotoKitPlatformImages.request)
    }
    /// The viewer's previews, from disk when they were opened before.
    var viewerPreviews: EncryptedOriginalProvider {
        EncryptedOriginalProvider(media: viewerMedia, cache: previewCache, policy: .persisting)
    }
    /// True while the grid shows pending photos. The timeline model waits for the Proton timeline, so a slow first
    /// load never shows only local photos.
    var showsPendingPhotos: Bool { shownTimeline?.showsPendingPhotos ?? false }
    /// Items of the whole-library grid and viewer. Every remote-only consumer keeps using `items`.
    var gridItems: [PhotoItem] { shownTimeline?.gridItems ?? [] }
    /// Content identity of `gridItems`: 4n for Proton, 4n + 2 for pending photos, and 4n + 3 for provisional rows.
    /// Search projections use 4n + 1, so the four sources never share a value. A Proton timeline counts every content
    /// change, metadata too, so the grid shows a corrected photo.
    var gridRevision: UInt64 {
        let revision: UInt64
        if let shownTimeline {
            revision =
                shownTimeline.isProvisionalPresentation || shownTimeline.showsPendingPhotos
                ? revisionBase &* 4 &+ shownTimeline.gridSourceRevision : timelineRevision &* 4
        } else {
            revision = revisionBase &* 4
        }
        highestGridRevision = max(highestGridRevision, revision)
        return revision
    }

    /// Position of `uid` in `gridItems`. O(1).
    func gridIndex(of uid: PhotoUID) -> Int? {
        showsPendingPhotos ? pendingPresentation.snapshot.index(of: uid) : snapshot.index(of: uid)
    }
    /// Account-scoped local-album sync controller shared with macOS.
    private(set) var albumSync: AlbumSyncController?
    /// Bumped by the shared album-sync controller after remote album mutations so Collections can
    /// refresh without reloading the whole timeline.
    private(set) var albumCatalogRevision = 0
    /// Account-scoped Smart Search session. MLSearchCore owns lifecycle decisions.
    @ObservationIgnored let smartSearchSession = AppleSmartSearchSession()
    @ObservationIgnored private let smartSearchGrace = BackgroundGrace(name: "SmartSearchDrain")
    var smartSearch: MLSmartSearchController? { smartSearchSession.controller }

    /// Finds the similar photos for the Info of a library viewer.
    var similarPhotoSearch: (any SimilarPhotoSearching)? {
        #if DEBUG
            if MobileUITestLaunch.usesSimilarPhotosFixture { return SimilarPhotosFixture() }
        #endif
        return smartSearch
    }

    let searchSuggestions = SmartSearchDiscoveryScheduler { latitude, longitude in
        await NativePlaceNameResolver.shared.cityName(latitude: latitude, longitude: longitude)
    }

    /// Encrypted GPS index shared with the Map tab. The per-account key protects it at rest.
    var locationIndex: PhotoLocationIndex { locationCrawl.index }
    /// Loads the area the map opens at into MapKit's cache, so the map draws at once.
    @ObservationIgnored private let mapPrewarmer = PhotoMapPrewarmer()
    private var locationStore: PhotoLocationStore { locationCrawl.store }
    /// The GPS crawl session shared with macOS. Startup restores the location cache before a crawl can start.
    @ObservationIgnored private let locationCrawl = LocationCrawlSession(
        platform: .init(headStart: .seconds(3), requiresStoreSession: true))

    /// Encrypted thumbnail cache retained for Settings diagnostics and clear actions. Decoded previews remain
    /// in RAM, while video bytes are managed by the backend.
    private var thumbnailCache: ThumbnailCache?
    @ObservationIgnored private var thumbnailSupportSource: ThumbnailCacheSupportGroup?

    /// Encrypted on-disk cache for decrypted originals. The viewer seeds it; fullscreen opens and share/export
    /// reuse it before the network. Plaintext originals stay inside this AES-GCM store.
    private(set) var originalsCache: ThumbnailCache?
    private(set) var previewCache: ThumbnailCache?
    private var viewedMediaCaches: [ThumbnailCache] { [originalsCache, previewCache].compactMap { $0 } }

    private var configuredUID: String?
    private var store: SessionKeychainStore?
    private var session: ProtonSession? {
        didSet {
            // Every way out of an account (sign-out, a forced sign-out, an expired session or another account) ends
            // what Settings kept of it.
            onThisDayHiddenMemories.accountChanged(from: oldValue?.uid, to: session?.uid)
        }
    }
    private var cacheContext: LocalMediaCacheContext?
    private var loadTask: Task<Void, Never>?
    /// The close of a retired pending grid pair does not stop when a newer load cancels the load that waits for it.
    /// The teardown joins every close here before the purge deletes the account directory.
    @ObservationIgnored private var pendingGridCloses: [UUID: Task<Void, Never>] = [:]
    #if DEBUG
        /// Runs in the close of a retired pending grid pair, after its session closed and before its store closes.
        @ObservationIgnored var pendingGridCloseHoldForTesting: (@MainActor () async -> Void)?
        /// Runs in a trash after its pending delete took effect, before the mutation lease is re-validated.
        @ObservationIgnored var pendingDeleteHoldForTesting: (@MainActor () async -> Void)?
        /// Runs when a retry or a scope recovery retires the current backend, so a hosted test can await the
        /// retirement instead of polling `backend`.
        @ObservationIgnored var backendRetirementForTesting: (@MainActor () async -> Void)?
        /// Runs when a load configures the location store, so a hosted test can await the store opening
        /// instead of polling `locationStoreLeaseForTesting`.
        @ObservationIgnored var locationLeaseOpenedForTesting: (@MainActor () async -> Void)?
    #endif
    /// Serializes account replacement: a newly authenticated session never opens SQLite stores
    /// until the previous facade has closed every handle and completed an explicit sign-out purge.
    private var teardownTask: Task<Void, Never>?
    /// Retains the already-claimed idempotent purge after a failure so the user can retry without reopening
    /// account owners. Process termination drops this value, but the durable marker recreates it at launch.
    @ObservationIgnored private var pendingSignOutPurgeClaim: BackupLocalDataPurge.Claim?
    private var transitionTask: Task<Void, Never>?
    /// Keeps the launch activity pill while the whole-library crawl that the timeline model started runs.
    private var prefetchStartTask: Task<Void, Never>?
    /// Lifecycle callbacks may arrive while the backend is still validating its cache. They record foreground
    /// state immediately, but monitoring is gated until this launch has one stable result or a handled failure.
    private var initialLibraryLoadSettled = false
    private var favoriteLoadTask: Task<Void, Never>?
    private var cacheClearTask: Task<Void, Never>?
    /// Resume and abandon work of "Keep Only Favorites". Teardown cancels it, so no journal write survives
    /// the account. The orchestrator's own admission gate joins a write that is already in flight.
    private var seriesDissolutionTask: Task<Void, Never>?
    /// The resume of interrupted reverts to original at app start. It finishes only the trash step of a confirmed
    /// copy and never makes a copy. A new account or a teardown replaces or cancels it.
    private let editedRevertResume = EditedOriginalRevertResumeSlot()
    /// "Keep Only Favorites" runs that are in progress. Each one changes the library token many times.
    private var runningSeriesDissolutions = 0
    /// Generation token used to reject off-main snapshot results from superseded loads or teardown.
    private var loadToken = 0
    private let libraryChangeMonitor = LibraryChangeMonitor()
    private let libraryRefreshCoalescer = LibraryRefreshCoalescer()
    private let uploadRefreshCoordinator = TimelineUploadRefreshCoordinator(policy: .backupUploads)
    private(set) var applicationIsActive = true
    /// The widget exporter belongs to the account runtime, which sets its share of the background windows here.
    @ObservationIgnored var widgetBackgroundWork: BackgroundWorkUnit?
    @ObservationIgnored private var placesWindowIsOpen = false
    /// A background window started the crawl; the app pauses it when it is active again, until the Map opens.
    @ObservationIgnored private var placesCrawlBelongsToWindow = false
    private(set) var isRefreshingLibrary = false
    /// Wakes analysis-only presentation after a source inventory becomes readable.
    private(set) var sourceAnalysisRevision: UInt64 = 0
    private var smartSearchAssets: MLAssetUniverse { smartSearchSession.assets }
    var primaryInventoryAuthorityRevision: UInt64 { timeline?.wholeLibraryInventoryAuthorityRevision ?? 0 }
    var primaryInventoryAuthority: SourceInventoryAuthority {
        timeline?.wholeLibraryInventoryAuthority ?? .hydrating
    }
    /// The identities of the whole library that the location crawl last received.
    @ObservationIgnored private var locationInventoryUIDs: [PhotoUID] = []
    @ObservationIgnored private let sourceAnalysis = LibrarySourceAnalysisSession()
    private var sourceAnalysisRuntime: LibrarySourceAnalysisRuntime? { sourceAnalysis.runtime }
    /// Coalesces repeated retry taps into one ordered transient retirement and one replacement load.
    @ObservationIgnored private let retrySequence = BackendRetrySequence()
    /// Coalesces terminal Drive scope recovery. This path keeps authentication but purges all lost-scope data.
    @ObservationIgnored private let scopeRecoveryCoordinator = MobileScopeRecoveryCoordinator()
    @ObservationIgnored private var nextScopeRecoveryID: UInt64 = 0

    // MARK: - Pending grid

    /// Starts the pending grid and returns the session and store that this start replaced. The caller closes them
    /// (`RetiredPendingGrid.close`). The previous photo backup controller shuts down only in that close; without a
    /// replaced pair nothing shuts it down here.
    private func configurePendingGrid(
        store: PendingBackupManifestStore?,
        photoBackup: PhotoLibraryBackupController,
        client: ProtonClientFacade,
        feed: UIKitThumbnailFeed
    ) -> RetiredPendingGrid {
        let albums = client.albums
        return startPendingGrid(
            store: store, photoBackup: photoBackup, remote: ProtonPendingRemoteEffects(facade: client), feed: feed,
            albumAdds: { await albums.setPendingAlbumAdds($0) }
        ).replaced
    }

    /// Shows the pending photos of `photoBackup` in the grid. Without `feed`, their thumbnails do not load. A live
    /// session that this start replaces leaves its presentation and undo notice behind, so they are cleared first,
    /// as `retirePendingGrid()` does. The caller closes `replaced` of the result.
    private func startPendingGrid(
        store: PendingBackupManifestStore?,
        photoBackup: PhotoLibraryBackupController,
        remote: any PendingRemoteEffects,
        feed: UIKitThumbnailFeed?,
        albumAdds: (@Sendable (@escaping @Sendable ([PhotoUID], String) async -> Bool) async -> Void)? = nil
    ) -> PendingGridStart {
        if pendingGridConnection.session != nil { clearPendingPresentation() }
        return pendingGridConnection.start(
            store: store,
            makeSession: { PendingGridSession(store: $0, photoBackup: photoBackup, remote: remote) },
            albumAdds: albumAdds,
            prepare: { session in
                // A replaced or retired session still publishes when it closes. Only the session that the connection
                // shows may change the presentation.
                session.presenter.onChange = pendingGridConnection.presentationHandler(for: session) {
                    [weak self] presentation in
                    self?.pendingPresentation = presentation
                }
                if let feed { session.attachFeed(feed.feedCore, imageRequest: PhotoKitPlatformImages.request) }
                session.setRemote(snapshot, listedSince: shownTimeline?.wholeLibraryListingStartedAt)
            }
        )
    }

    /// Closes `retired` in the teardown order, with `photoBackup` while the store is open, in a task that every
    /// teardown joins. An empty pair runs nothing.
    private func closeRetired(
        _ retired: RetiredPendingGrid, photoBackup: PhotoLibraryBackupController?
    ) -> Task<Void, Never> {
        guard !retired.isEmpty else { return Task {} }
        let id = UUID()
        let close = Task { @MainActor [weak self] in
            await retired.close(whileStoreOpen: {
                #if DEBUG
                    await self?.pendingGridCloseHoldForTesting?()
                #endif
                await photoBackup?.shutdown()
            })
            self?.pendingGridCloses[id] = nil
        }
        pendingGridCloses[id] = close
        return close
    }

    /// Retires the pending grid (`PendingGridConnection.retire()`) and clears the iOS grid presentation and the
    /// undo notice.
    private func retirePendingGrid() -> RetiredPendingGrid {
        let retired = pendingGridConnection.retire()
        clearPendingPresentation()
        return retired
    }

    private func clearPendingPresentation() {
        pendingPresentation = .empty
        undoNotice = nil
    }

    func configure(session: ProtonSession?, store: SessionKeychainStore) {
        guard let session else {
            self.store = store
            // Cold-launch cleanup belongs to MobileSessionModel. An unconfigured library must
            // not claim the same pending reset while that startup transaction is still running.
            guard self.session != nil || configuredUID != nil else { return }
            teardown()
            return
        }
        guard !scopeRecoveryCoordinator.isActive, !isRecoveringScope else { return }
        self.store = store
        // Reuse the configured account on relaunch or route changes without restarting the crawl.
        guard configuredUID != session.uid || backend == nil else { return }
        // Another account closes its services, pending grid session, and stores before this one starts.
        if let configuredUID, configuredUID != session.uid { teardown() }
        self.session = session
        if let teardownTask {
            configuredUID = session.uid
            hostLoadState = .preparingInventory
            transitionTask?.cancel()
            transitionTask = Task { @MainActor [weak self] in
                await teardownTask.value
                guard let self,
                    !Task.isCancelled,
                    self.session == session,
                    !self.isSigningOut,
                    !BackupLocalDataPurge.isPurgePending()
                else { return }
                self.teardownTask = nil
                self.transitionTask = nil
                self.start(session: session, store: store)
            }
            return
        }
        start(session: session, store: store)
    }

    struct TrashRequest: PhotoDeletionRequest {
        let title: String
        let uids: Set<PhotoUID>
        let burstMessage: String?
        fileprivate let owner: MobileLibraryMutationLease?
        fileprivate let pending: PendingGridSession.Deletion?
    }

    /// Capture the selection before presenting the alert. Its photos can finish backup while it is open.
    func prepareTrash(_ uids: Set<PhotoUID>, items: [PhotoItem]? = nil, burstMessage: String? = nil) -> TrashRequest {
        let local = uids.filter(\.isLocalPending)
        return TrashRequest(
            title: L10n.deleteTitle(items: items ?? selectedItems(uids), count: uids.count),
            uids: uids, burstMessage: burstMessage, owner: currentMutationLease(),
            pending: local.isEmpty ? nil : pendingGrid?.prepareDeletion(Array(local)))
    }

    /// Moves items to Trash through the shared backend. The move is recoverable, not permanent.
    /// On success, the items leave the visible library. Errors propagate to the caller.
    ///
    /// Photos that are not backed up yet leave the backup instead; the local photo stays in Apple Photos. An
    /// undo notice offers to take that back.
    func trashItems(_ request: TrashRequest) async throws {
        guard let backend, let owner = request.owner else { throw CancellationError() }
        try requireCurrentMutation(owner)
        try Task.checkCancellation()
        let split = LocalPendingSplit(request.uids)
        if !split.local.isEmpty {
            guard let pendingGrid, let deletion = request.pending else { throw CancellationError() }
            let deleted = await pendingGrid.delete(
                deletion,
                offerUndo: {
                    #if DEBUG
                        await self.pendingDeleteHoldForTesting?()
                    #endif
                    // The deletion took effect; the notice must exist even when the re-validation below fails.
                    self.offerUndo(forDeleted: split.local, in: pendingGrid)
                },
                isCurrent: { pendingGrid === self.pendingGrid }
            )
            guard deleted else { throw CancellationError() }
            try requireCurrentMutation(owner)
        }
        guard !split.remote.isEmpty else { return }
        try await removeFromVisibleLibrary(Set(split.remote)) { try await backend.trash(split.remote) }
        // A copy trashed in the viewer of a group, or anywhere else, leaves the Duplicates screen at once.
        duplicates?.didTrashElsewhere(split.remote)
    }

    private func offerUndo(forDeleted uids: [PhotoUID], in pendingGrid: PendingGridSession) {
        undoNotice = UndoNoticeContent(
            message: L10n.string("pending.delete_notice"), systemImage: "icloud.slash"
        ) { [weak self, weak pendingGrid] in
            Task {
                guard let pendingGrid, pendingGrid === self?.pendingGrid else { return }
                await pendingGrid.restore(uids)
            }
        }
    }

    /// True when "Keep Only Favorites" may run for the series: uploads work, and every photo of the series
    /// lies in the account's own library. A series of a shared album never qualifies.
    func canKeepOnlySeriesFavorites(seriesUIDs: [PhotoUID]) async -> Bool {
        guard let dissolution = facade?.seriesDissolution else { return false }
        return await dissolution.canDissolve(seriesUIDs: seriesUIDs)
    }

    /// Saves the favorites of a series as standalone photos and moves the whole series to Trash. The shared
    /// orchestrator journals the operation, so calling this again after a failure resumes it without duplicates.
    func keepOnlySeriesFavorites(
        seriesMainUID: PhotoUID,
        seriesUIDs: [PhotoUID],
        favoriteUIDs: [PhotoUID],
        onProgress: @escaping @Sendable (SeriesDissolutionProgress) -> Void
    ) async throws {
        guard let dissolution = facade?.seriesDissolution else { throw SeriesDissolutionError.libraryUnavailable }
        runningSeriesDissolutions += 1
        defer { runningSeriesDissolutions -= 1 }
        try await removeFromVisibleLibrary(Set(seriesUIDs)) {
            try await dissolution.keepOnlyFavorites(
                seriesMainUID: seriesMainUID,
                seriesUIDs: seriesUIDs,
                favoriteUIDs: favoriteUIDs,
                onProgress: onProgress
            )
        }
        // The main photo of a series can be a copy in a group of duplicates; it leaves the Duplicates screen at once.
        duplicates?.didTrashElsewhere(seriesUIDs)
        // The standalone copies are new library photos; the refresh brings them into the timeline.
        refreshAfterLocalUpload()
    }

    /// The backend that reverts an edited photo to its original: the account's own, or the offline fixture's. Nil when
    /// uploads are disabled, so the viewer offers no command.
    var editedPhotoReverter: (any EditedPhotoReverting)? {
        facade?.editedPhotoReverter ?? (backend as? any EditedPhotoReverting)
    }

    /// Reverts an edited photo to its original. The restored original is a new photo and the edited photo moves to the
    /// Trash, so the edited photo leaves the visible library when the remote work succeeds, like "Keep Only Favorites".
    /// The journal of the revert resumes an interrupted run, so calling this again after a failure continues it.
    func revertEditedPhoto(
        main: PhotoItem, original: PhotoItem, using reverter: any EditedPhotoReverting
    ) async throws {
        try await removeFromVisibleLibrary([main.uid]) {
            try await reverter.revertToOriginal(of: main, original: original)
        }
        duplicates?.didTrashElsewhere([main.uid])
        // The restored original is a new library photo; the refresh brings it into the timeline.
        refreshAfterLocalUpload()
    }

    /// The user left "Keep Only Favorites" after a failure. The pending journal goes away, so no later activation
    /// can finish the operation without the user. Copies that are already saved stay as standalone photos.
    func abandonKeepOnlySeriesFavorites(seriesMainUID: PhotoUID) {
        guard let dissolution = facade?.seriesDissolution else { return }
        let previous = seriesDissolutionTask
        seriesDissolutionTask = Task {
            await previous?.value
            do {
                try await dissolution.abandon(seriesMainUID: seriesMainUID)
            } catch {
                DebugLog.log("series: abandoning the pending operation failed - \(error)")
            }
        }
    }

    /// A crash or an error can interrupt "Keep Only Favorites" in its trash step, after the user's consent and
    /// every copy are final. Activation finishes only such operations. The series is already in the trash then,
    /// so the authoritative refresh removes it and adds the copies. This recovery path does not remove photos
    /// optimistically; the refresh publishes the completed changes.
    private func resumePendingSeriesDissolutions(_ dissolution: SeriesDissolutionOrchestrator) async {
        do {
            let outcomes = try await dissolution.resumePending()
            var didFinishAny = false
            for outcome in outcomes {
                switch outcome.result {
                case .success:
                    didFinishAny = true
                    DebugLog.log("series: resumed trash step finished photos=\(outcome.seriesUIDs.count)")
                case .failure(let error):
                    DebugLog.log("series: resumed trash step failed, the journal stays pending - \(error)")
                }
            }
            if didFinishAny { refreshAfterLocalUpload() }
        } catch {
            DebugLog.log("series: pending operations could not be read - \(error)")
        }
    }

    /// Runs a remote mutation that takes `uids` out of the library, then removes them from the visible timeline.
    private func removeFromVisibleLibrary(
        _ uids: Set<PhotoUID>,
        after remoteMutation: () async throws -> Void
    ) async throws {
        // No session means no library to mutate. The caller must see that nothing happened: a remote
        // operation like "Keep Only Favorites" would otherwise report success without doing anything.
        guard let mutationLease = currentMutationLease() else { throw CancellationError() }
        try Task.checkCancellation()
        let locationStoreLease = locationStore.captureSessionLease()
        try await remoteMutation()
        try requireCurrentMutation(mutationLease)
        guard let timeline else { return }
        await timeline.commitTrash(uids: uids)
        try requireCurrentMutation(mutationLease)
        publishSmartSearchInventory(timeline.wholeLibraryTimeline.items)
        await retainSavedPlaces(of: timeline, sessionLease: locationStoreLease)
        try requireCurrentMutation(mutationLease)
    }

    /// Drops the saved places of photos that left the library, after a trash or a restore. Only a confirmed library
    /// prunes: a library that is shown before its listing is proven (or the saved library at launch) can lack photos that
    /// still exist, and the next confirmed library prunes then.
    private func retainSavedPlaces(of timeline: TimelineViewModel, sessionLease: PhotoLocationStore.SessionLease?) async
    {
        guard timeline.wholeLibraryInventoryAuthority == .authoritative else { return }
        await locationIndex.retainOnly(
            Set(timeline.wholeLibraryUIDs),
            persistTo: sessionLease == nil ? nil : locationStore,
            sessionLease: sessionLease
        )
    }

    private func replaceDuplicates(using finder: (any ExactDuplicateMerging)?) {
        duplicateFinder = finder
        let picture: @Sendable (PhotoUID) async -> PictureSignature? = { [weak self] uid in
            await self?.thumbnailFeed?.feedCore.pictureSignature(of: uid)
        }
        duplicates = duplicatesLifetime.replace(
            with: finder,
            didTrash: { [weak self] trashed, token in
                await self?.removeMergedDuplicates(Set(trashed), account: token)
            }, refreshFavorites: { [weak self] _ in await self?.reloadFavorites(trashed: []) }, picture: picture)
        mergeTask = nil
        duplicates?.mergeAllStarted = { [weak self] in self?.submitMerge() }
    }

    /// The finder already moved the photos to Recently Deleted; the library only stops showing them, and the kept
    /// photos show the favorite tag that the merge carried over. A removal during the initial load would overtake
    /// that load, so it waits for the load; the removal then hides the photos from every later listing.
    private func removeMergedDuplicates(_ uids: Set<PhotoUID>, account: ExactDuplicatesAccountLifetime.Token) async {
        guard duplicatesLifetime.isCurrent(account) else { return }
        var awaitedLoad: Task<Void, Never>?
        while !initialLibraryLoadSettled, let load = loadTask, load != awaitedLoad {
            awaitedLoad = load
            await load.value
            guard duplicatesLifetime.isCurrent(account) else { return }
        }
        guard duplicatesLifetime.isCurrent(account) else { return }
        try? await removeFromVisibleLibrary(uids) {}
        guard duplicatesLifetime.isCurrent(account) else { return }
        favoriteState.removeTrashed(uids)
    }

    private func reloadFavorites(trashed: Set<PhotoUID>) async {
        guard let backend, let lease = currentMutationLease() else { return }
        await FavoriteState.reload(
            trashed: trashed, read: { try? await backend.favoriteUIDs() }, isCurrent: { isCurrentMutation(lease) },
            state: { $0(&favoriteState) })
    }

    func restoreItems(_ items: [PhotoItem]) async throws {
        let local = items.filter(\.uid.isLocalPending)
        if !local.isEmpty {
            // A photo deleted before upload goes back into the backup queue.
            guard let pendingGrid, await pendingGrid.restore(local.map(\.uid)) else { throw CancellationError() }
        }
        let items = items.filter { !$0.uid.isLocalPending }
        guard !items.isEmpty else { return }
        guard let backend, let mutationLease = currentMutationLease() else {
            throw UploadError.backend(String(localized: "alert.restore_failed_message"))
        }
        try Task.checkCancellation()
        let locationStoreLease = locationStore.captureSessionLease()
        let uids = Set(items.map(\.uid))
        let restoredPendingGrid = pendingGrid
        try await backend.restore(Array(uids))
        try requireCurrentMutation(mutationLease)
        let pendingRestore = await restoredPendingGrid?.restoreSources(ofRemote: Array(uids))
        try requireCurrentMutation(mutationLease)
        guard let timeline else { return }
        let shouldRestartLocationCrawl = locationCrawl.isStarted
        await timeline.commitRestore(items)
        try requireCurrentMutation(mutationLease)
        publishSmartSearchInventory(timeline.wholeLibraryTimeline.items)
        await retainSavedPlaces(of: timeline, sessionLease: locationStoreLease)
        try requireCurrentMutation(mutationLease)
        if shouldRestartLocationCrawl {
            locationCrawl.prepareRestart()
            startLocationCrawlIfNeeded()
        }
        if pendingRestore?.isReadable == false {
            throw UploadError.backend(String(localized: "alert.restore_failed_message"))
        }
    }

    /// Gives the selection one favorite direction through the shared order. False lets the host show an error.
    @discardableResult
    func toggleFavorite(_ selection: Set<PhotoUID>) async -> Bool {
        guard let backend, let lease = currentMutationLease() else { return false }
        return await FavoriteState.setFavorite(
            selection, shown: displayedFavoriteUIDs,
            pending: pendingGrid.map { grid in { await grid.setFavorite($0, favorite: $1) } },
            remote: { try await backend.setFavorites($0, $1) }, isCurrent: { isCurrentMutation(lease) },
            state: { $0(&favoriteState) })
    }

    @discardableResult
    func toggleFavorite(_ uid: PhotoUID) async -> Bool {
        await toggleFavorite([uid])
    }

    private func currentMutationLease() -> MobileLibraryMutationLease? {
        guard let session else { return nil }
        return MobileLibraryMutationLease(loadToken: loadToken, sessionUID: session.uid)
    }

    private func isCurrentMutation(_ lease: MobileLibraryMutationLease) -> Bool {
        lease.isCurrent(loadToken: loadToken, sessionUID: session?.uid)
    }

    private func requireCurrentMutation(_ lease: MobileLibraryMutationLease) throws {
        guard isCurrentMutation(lease) else { throw CancellationError() }
    }

    /// Empties the Proton trash. Photos deleted before upload only leave the list: they stay excluded from the
    /// backup and stay in Apple Photos.
    func emptyTrash(includesProtonTrash: Bool = true) async throws {
        guard let backend else { return }
        let removePending: (@MainActor ([PhotoUID]) async -> Bool)? = pendingGrid.map { pendingGrid in
            { await pendingGrid.removeFromTrashList($0) }
        }
        try await TrashEmptying.empty(
            backend, pendingUIDs: pendingTrash.items.map(\.uid), removePending: removePending,
            includesProtonTrash: includesProtonTrash, checkingMergesWith: duplicateFinder,
            accountDataDirectory: facade?.accountDataDirectory, commit: {})
    }

    /// Deletes only the album container through the shared AlbumCore facade. The backend deliberately uses
    /// Proton's safe `DeleteAlbumPhotos=0` contract, so photos that exist only in the album cause an honest
    /// failure instead of being permanently deleted. The revision refreshes every album presentation on success.
    func deleteAlbum(_ albumID: String) async throws {
        guard let facade else { return }
        let actions = albumActions
        try await facade.albums.deleteAlbum(albumID: albumID)
        actions?.ownedAlbumsDidChange()
        albumCatalogRevision &+= 1
    }

    func removeItems(_ uids: [PhotoUID], fromAlbum albumID: String) async throws {
        guard let facade else { return }
        let actions = albumActions
        try await facade.albums.removePhotos(uids, from: albumID)
        actions?.ownedAlbumsDidChange()
        albumCatalogRevision &+= 1
    }

    func noteAlbumsChanged() {
        albumCatalogRevision &+= 1
    }

    /// Returns the position of `uid` through the snapshot index.
    func index(of uid: PhotoUID) -> Int? { snapshot.index(of: uid) }

    /// Returns selected items in timeline order through the snapshot index.
    func selectedItems(_ uids: Set<PhotoUID>) -> [PhotoItem] { gridSnapshot.items(withUIDs: uids) }

    /// ID-only server actions retain every selected identity even if a concurrent timeline refresh replaced
    /// the projection between the tap and presentation of the destination sheet.
    func selectedUIDs(_ uids: Set<PhotoUID>) -> [PhotoUID] { gridSnapshot.orderedUIDs(including: uids) }

    /// The whole-library grid's snapshot: it also holds pending photos, so selections of them resolve.
    private var gridSnapshot: TimelineSnapshot { showsPendingPhotos ? pendingPresentation.snapshot : snapshot }

    /// The cache whose size Settings shows. An account reload replaces it, which restarts the Settings observation.
    var diskCaches: ThumbnailCacheGroup { ThumbnailCacheGroup([thumbnailCache].compactMap { $0 } + viewedMediaCaches) }

    /// The bytes of a thumbnail from the encrypted thumbnail cache of the signed-in account; nil when it is not
    /// cached. It never starts a download.
    func cachedThumbnailData(for uid: PhotoUID) async -> Data? {
        await thumbnailCache?.data(for: uid)
    }

    /// The library model that this model shows and the account it belongs to; between the teardown of one account and
    /// the start of the next, the model shows no library of either.
    var shownLibrary: (timeline: TimelineViewModel?, accountID: String?) { (timeline, session?.uid) }

    /// Clears the thumbnails and all opened media, and restarts prefetch. The feed keeps decoded thumbnails. The next
    /// account uses the same folders, so the caches are taken at the request and the account teardown waits for the end.
    func clearCache() -> Task<Void, Never> {
        let clear = Task { [thumbnailCache, thumbnailFeed, viewedMediaCaches, previous = cacheClearTask] in
            await previous?.value
            guard let thumbnailCache else { return }
            for cache in viewedMediaCaches { await cache.clear() }
            await VideoByteRangeCache.shared.clearAllAsync()
            // The timeline admits each listing before publication. The bound feed already owns that inventory
            // and the photos from additional sources; clearing it needs no second source admission.
            if let thumbnailFeed {
                await thumbnailFeed.clearCacheAndRestartPrefetch()
            } else {
                await thumbnailCache.clear()
            }
        }
        cacheClearTask = clear
        return clear
    }

    /// Retires account owners before starting a replacement load after failure.
    func retry() async {
        guard let session, let store else { return }
        if await scopeRecoveryCoordinator.joinIfActive() { return }
        await retrySequence.run(
            retire: { [weak self] in await self?.retireForRetry() },
            start: { [weak self] in
                guard let self, self.session == session else { return }
                self.configuredUID = nil
                self.start(session: session, store: store, preserveVisibleSnapshot: true)
            })
    }

    /// Schedules a Drive-scope recovery for the exact session and load that observed the terminal result. The
    /// synchronous preparation fences old publishers and removes inaccessible content before the task can run.
    private func scheduleScopeRecovery(
        failedSession: ProtonSession,
        failedStore: SessionKeychainStore,
        failedLoadGeneration: Int
    ) {
        guard !scopeRecoveryCoordinator.isActive,
            session == failedSession,
            loadToken == failedLoadGeneration
        else { return }

        nextScopeRecoveryID &+= 1
        let identity = MobileScopeRecoveryIdentity(
            failedSession: failedSession,
            failedLoadGeneration: failedLoadGeneration,
            requestID: nextScopeRecoveryID
        )
        let activeRetry = retrySequence.current
        let activeThumbnailCache = thumbnailCache
        let activeViewedMediaCaches = viewedMediaCaches
        let locationStore = locationStore
        let locationIndex = locationIndex
        let policy = Self.backendPolicy

        let driver = MobileScopeRecoveryDriver(
            isCurrent: { [weak self] in
                self?.scopeRecoveryIsCurrent(identity) == true
            },
            recoveryStarted: {
                ProtonDriveBackendFactory.markScopeRecoveryStarted(uid: failedSession.uid)
            },
            joinRetry: {
                await activeRetry?.value
            },
            retireOwners: { [weak self] in
                await self?.retireForRetry(advanceLoadToken: false)
            },
            purgeLostScope: { [weak self] in
                guard let self else { return false }
                if let source = self.thumbnailSupportSource {
                    SupportDiagnosticsSources.shared.unregisterThumbnailCaches(source)
                    self.thumbnailSupportSource = nil
                }
                self.cacheContext = nil
                self.thumbnailCache = nil
                self.originalsCache = nil
                self.previewCache = nil
                return await Task.detached(priority: .utility) {
                    activeThumbnailCache?.clearForSignOut()
                    activeViewedMediaCaches.forEach { $0.clearForSignOut() }
                    locationStore.clear()
                    return ProtonDriveBackendFactory.purgeLocalAccountDataForScopeRecovery(
                        uid: failedSession.uid, policy: policy)
                }.value
            },
            purgeFailed: { [weak self] in
                guard let self else { return }
                // The cause is not classified, so Retry stays: it opens the account, and the opening repeats the purge.
                // The driver calls this right after its `isCurrent()` check, without a suspension, so no newer session
                // or load can have replaced this recovery. The current `loadToken` is therefore the right generation;
                // the recovery's own `prepare` step advanced it past the generation that the failing load captured.
                self.isRecoveringScope = false
                self.handleAccountOpenFailure(
                    ScopeRecoveryPurgeIncompleteError(), session: failedSession, loadGeneration: self.loadToken)
            },
            rebuild: { [weak self] in
                guard let self else { return }
                self.configuredUID = nil
                self.start(session: failedSession, store: failedStore, preserveVisibleSnapshot: false)
            }
        )

        let scheduled = scopeRecoveryCoordinator.schedule(
            identity: identity,
            prepare: { [weak self] in
                guard let self else { return }
                // Never leave inaccessible rows or provider-backed presentations visible during teardown.
                self.isRecoveringScope = true
                self.scopePresentationRevision &+= 1
                self.loadToken &+= 1
                activeRetry?.cancel()
                self.prefetchStartTask?.cancel()
                self.isThumbnailPrefetchLoading = false
                self.favoriteLoadTask?.cancel()
                self.seriesDissolutionTask?.cancel()
                self.editedRevertResume.cancel()
                self.retireTimeline(keepingItVisible: false)
                self.favoriteState.reset(keepingFavorites: false)
                self.initialLibraryLoadSettled = false
                self.hostLoadState = .preparingInventory
                locationIndex.replaceAll([])
                locationIndex.updateScanProgress(PhotoLocationScanProgress())
            },
            operation: {
                await driver.run()
            }
        )
        precondition(scheduled, "Scope recovery changed during synchronous scheduling")
    }

    /// Removes a Drive scope only after every owner has stopped. Authentication remains valid, and a clean
    /// facade resolves or recreates the Photos volume after SDK, timeline, media, and location data is purged.
    private func recoverAfterScopeAccessLoss(
        expectedSession: ProtonSession? = nil,
        expectedLoadGeneration: Int? = nil
    ) async {
        let task = scheduleScopeRecovery(
            expectedSession: expectedSession, expectedLoadGeneration: expectedLoadGeneration)
        await task?.value
    }

    /// Attempts synchronous recovery admission and returns the retained task, if any; callers choose whether to join.
    @discardableResult
    private func scheduleScopeRecovery(
        expectedSession: ProtonSession?, expectedLoadGeneration: Int?
    ) -> Task<Void, Never>? {
        guard let currentSession = session, let store else { return nil }
        scheduleScopeRecovery(
            failedSession: expectedSession ?? currentSession,
            failedStore: store,
            failedLoadGeneration: expectedLoadGeneration ?? loadToken
        )
        return scopeRecoveryCoordinator.task
    }

    private func scopeRecoveryIsCurrent(_ identity: MobileScopeRecoveryIdentity) -> Bool {
        identity.matches(
            session: session,
            loadGeneration: loadToken,
            activeIdentity: scopeRecoveryCoordinator.activeIdentity
        )
    }

    /// Lifecycle-only platform seam. Detection cadence and failure backoff remain shared TimelineCore policy.
    func setApplicationActive(_ active: Bool, returnsFromBackground: Bool = false) {
        applicationIsActive = active
        if active, placesCrawlBelongsToWindow {
            placesCrawlBelongsToWindow = false
            locationCrawl.pause()
        }
        if active, initialLibraryLoadSettled {
            startLibraryChangeMonitorIfPossible(personAwaitsLibrary: returnsFromBackground)
        } else {
            Task { await libraryChangeMonitor.stop() }
        }
        sourceAnalysis.enqueueLifecycle { await $0.setActive(active) }
    }

    /// Copies shared photos into the account's own library and refreshes it so the copies appear. Returns `nil`
    /// when the request failed as a whole; a partial result names the photos that were not saved.
    func saveToLibrary(_ uids: [PhotoUID]) async -> PhotoLibrarySaveResult? {
        guard let backend else { return nil }
        do {
            let result = try await backend.saveToLibrary(uids)
            if !result.saved.isEmpty { refreshAfterLocalUpload() }
            return result
        } catch {
            DebugLog.log("save to library failed: \(error)")
            return nil
        }
    }

    /// Local upload completion is authoritative enough to refresh immediately; repeated signals coalesce.
    func refreshAfterLocalUpload() {
        guard let work = uploadRefreshWork() else { return }
        Task { [weak self] in
            await self?.backend?.personAwaitsLibrary()
            await self?.uploadRefreshCoordinator.request(refresh: work.refresh, observer: work.observer)
        }
    }

    /// An upload of the automatic backup starts at most one refresh cycle per interval while the pass runs. A signal
    /// after the pass ended refreshes at once; `backupPassDidEnd()` publishes the one that waits.
    func refreshAfterBackupUpload(passIsRunning: Bool) {
        guard let work = uploadRefreshWork() else { return }
        uploadRefreshCoordinator.submitBackupUpload(
            passIsRunning: passIsRunning, refresh: work.refresh, observer: work.observer)
    }

    /// The backup pass ended: the refresh that the interval holds back runs now.
    func backupPassDidEnd() {
        uploadRefreshCoordinator.submitBackupPassEnd()
    }

    private func uploadRefreshWork() -> (
        refresh: TimelineUploadRefreshCoordinator.Refresh, observer: TimelineUploadRefreshCoordinator.Observer
    )? {
        guard let recoverySession = session, let refreshLease = currentMutationLease() else { return nil }
        return (
            refresh: { [weak self] _ in
                guard let self else { return .cancelled }
                let result = await self.performLibraryRefresh(lease: refreshLease)
                return result.contentUnchanged ? .unchanged : result.failureReason
            },
            observer: { [weak self] attempt in
                guard attempt.failureReason == .scopeAccessLost else { return }
                // Retirement joins this refresh worker, so return after registering recovery.
                await self?.scheduleScopeRecovery(
                    expectedSession: recoverySession,
                    expectedLoadGeneration: refreshLease.loadToken
                )
            }
        )
    }

    /// Best-effort settings metadata refresh. A failed foreground refresh keeps the last encrypted-cache value
    /// visible instead of turning a temporary network problem into an app-level error. Library sources are not
    /// refreshed here: each activation already starts one fresh source refresh through `setApplicationActive`.
    func refreshAccountInfo() async {
        try? await facade?.refreshAccountInfo()
    }

    /// True while this device runs a write that changes the library token many times: a Merge All or a series
    /// dissolution. The change monitor then waits and refreshes once after the write.
    private var isRunningOwnBulkLibraryWrite: Bool {
        duplicates?.isMerging == true || runningSeriesDissolutions > 0
    }

    /// Coalesces source discovery with any active refresh. Callers use this after connectivity or
    /// catalog change signals and do not delay the primary timeline refresh on secondary metadata.
    func refreshLibrarySources() {
        loadFavoritesIfNeeded()
        guard let sourceAnalysisRuntime else { return }
        Task { await sourceAnalysisRuntime.refresh() }
    }

    /// Unknown favorites can recover through existing refresh signals without reloading the account. Known
    /// favorites are read again only after a refresh returned a new library token. The task owner coalesces
    /// startup and refresh calls.
    private func loadFavoritesIfNeeded() {
        guard favoriteLoadTask == nil,
            favoriteState.needsRead,
            !isSigningOut, !isRecoveringScope,
            let backend, let session
        else { return }
        let loadGeneration = loadToken
        let read = favoriteState.beginLoad()
        favoriteLoadTask = Task { [weak self, backend] in
            let loaded = try? await backend.favoriteUIDs()
            guard let self,
                !Task.isCancelled,
                loadGeneration == self.loadToken,
                self.session == session
            else { return }
            self.favoriteLoadTask = nil
            self.favoriteState.finishLoad(loaded, for: read)
            // A refresh may have returned a newer token while this read ran. A failed read waits for the next signal.
            if loaded != nil { self.loadFavoritesIfNeeded() }
        }
    }

    /// Called when the grid first draws a fully populated frame to lift the loading UI.
    func markFirstContentReady() {
        if let timeline {
            timeline.markInitialContentReady()
        } else {
            hostLoadState = LibraryLoadPolicy.reduce(hostLoadState, .firstContentReady)
        }
    }

    /// Keeps the launch activity pill from the first non-empty publication until the whole-library crawl that the
    /// timeline model started has finished. Completion keeps the task, so a later publication does not show it again;
    /// later new photos use the update coordinator. Teardown and a replacement load clear the task.
    private func startCrawlProgressIfNeeded(_ timeline: TimelineViewModel, feed: UIKitThumbnailFeed) {
        guard prefetchStartTask == nil, !timeline.wholeLibraryUIDs.isEmpty else { return }
        let itemCount = timeline.wholeLibraryUIDs.count
        let token = loadToken
        isThumbnailPrefetchLoading = true
        let crawlStarted = ContinuousClock.now
        PhotoDiagnostics.shared.emit("MediaFeed", ["event": "thumbnailCrawlStarted", "items": "\(itemCount)"])
        prefetchStartTask = Task { [weak self] in
            // The crawl starts after a detached sort; its end can only be awaited once it started.
            await timeline.waitForWholeLibraryCrawlStart()
            do {
                try await feed.waitForPrefetchToFinish()
            } catch {
                return  // A replacement task or teardown owns the current presentation state.
            }
            guard !Task.isCancelled, token == self?.loadToken else { return }
            let elapsed = crawlStarted.duration(to: .now).components
            PhotoDiagnostics.shared.emit(
                "MediaFeed",
                [
                    "event": "thumbnailCrawlFinished", "items": "\(itemCount)",
                    "durationMs": "\(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)",
                ])
            self?.isThumbnailPrefetchLoading = false
        }
    }

    /// Loads the thumbnails of photos that a listing added. A pending set also follows a listing without new photos:
    /// a trash removes photos without a reconcile, so a later listing must still prune them.
    private func reconcileNewAssetThumbnails(addedUIDs: [PhotoUID], feed: UIKitThumbnailFeed) {
        guard let timeline, !addedUIDs.isEmpty || thumbnailUpdateCoordinator.state.isActive else { return }
        thumbnailUpdateCoordinator.reconcile(
            currentUIDs: timeline.wholeLibraryUIDs,
            addedUIDs: addedUIDs,
            onStateChange: { [weak self] state in
                self?.isNewAssetThumbnailLoading = state.isActive
            },
            resolver: { uids, enqueueMissing in
                await feed.libraryUpdateResolution(for: uids, enqueueMissing: enqueueMissing)
            }
        )
    }

    /// Starts one resumable, low-priority GPS crawl when the Map first opens.
    func startLocationCrawlIfNeeded() {
        if applicationIsActive { placesCrawlBelongsToWindow = false }
        guard
            MapAndPlacesPolicy.allowsLocationCrawl(
                enabled: MapAndPlacesPolicy.isEnabled(), itemCount: items.count),
            !locationCrawl.isStarted, let backend, let cacheContext
        else { return }
        let loadGeneration = loadToken
        let accountUID = cacheContext.accountUID
        let feed = thumbnailFeed
        locationCrawl.start(
            items: items,
            LocationCrawlSession.Start(
                accountUID: accountUID,
                location: LocationCrawl.metadataProbe(backend),
                visibleDemand: { await feed?.hasVisibleThumbnailPressure() ?? false },
                yieldsAlways: { [weak self] in
                    await MainActor.run { self.map { !$0.applicationIsActive && !$0.placesWindowIsOpen } ?? true }
                },
                log: { DebugLog.log($0) },
                isCurrent: { [weak self] in loadGeneration == self?.loadToken && self?.session?.uid == accountUID },
                restartForNewerInventory: { [weak self] in self?.startLocationCrawlIfNeeded() }
            )
        )
    }

    func pauseMapAndPlaces() {
        mapPrewarmer.cancel()
        locationCrawl.pause()
    }

    func resumeMapAndPlaces() {
        guard MapAndPlacesPolicy.isEnabled() else { return }
        mapPrewarmer.prewarm(locationCrawl)
        startLocationCrawlIfNeeded()
    }

    func restartLocationCrawlIfNeeded() {
        guard !items.isEmpty else { return }
        locationCrawl.prepareRestart()
        startLocationCrawlIfNeeded()
    }

    /// Builds the account-scoped Smart Search lifecycle. MLSearchCore owns lifecycle decisions.
    private func configureSmartSearch(session: ProtonSession, client: ProtonClientFacade, feed: UIKitThumbnailFeed) {
        guard AppleSmartSearchBootstrap.featureAvailability() == .available else {
            searchSuggestions.reset()
            smartSearchSession.stop()
            return
        }
        // iOS rebuilds the lifecycle on every library load; the assets universe restarts hydration first.
        smartSearchSession.assets.beginHydration()
        smartSearchSession.configure(
            accountDirectory: client.accountDataDirectory,
            accountUID: session.uid,
            keyPassword: session.keyPassword,
            feed: feed.feedCore,
            databasePolicy: client.accountDatabasePolicy
        )
    }

    /// Hands the current library to the suggestions. A window and a background launch without a scene share it.
    func updateSearchSuggestions() {
        let showsPlaces = MapAndPlacesPolicy.isEnabled()
        searchSuggestions.update(
            sections: sections, timelineRevision: timelineRevision, favoriteUIDs: favoriteUIDs,
            coordinates: MapAndPlacesPolicy.suggestionCoordinates(locationIndex.coordinates, enabled: showsPlaces),
            smartSearch: smartSearch, libraryIsSettled: allowsAutomaticSuggestionRefresh,
            cacheContentIsSettled: allowsSuggestionCacheRestore, firstPaintIsSettled: allowsFirstPaintSuggestions,
            inventoryAuthority: primaryInventoryAuthority,
            inventoryAuthorityRevision: primaryInventoryAuthorityRevision,
            placeRevision: showsPlaces ? locationIndex.placeRevision : nil,
            locationEvidence: showsPlaces ? locationIndex.placeEvidence() : nil,
            previewWarmer: thumbnailFeed.map { feed in { await feed.warmCachedImages($0) } })
    }

    /// The work that uses the background windows of iOS. The scheduler decides the order.
    private func backgroundWorkUnits(photoBackup: PhotoLibraryBackupController) -> [BackgroundWorkUnit] {
        let units = [
            photoBackup.backgroundWorkUnit(
                owner: .iOSBackgroundTask, endShortGrace: { PhotoBackupBackgroundGrace.shared.end() }),
            // The order pass, the file names and the thumbnail crawl run in every window by themselves, one step at a
            // time behind the backup. These units keep the window open until they ended.
            BackgroundWorkUnit(
                .timeline,
                state: { [weak self] in
                    self?.libraryWorkState(
                        $0, .timelineOrderPass, LibraryBackgroundWorkTuning.orderPass,
                        isOwed: self?.backend?.hasUnfinishedLibraryOrder == true) ?? .idle
                },
                run: { [weak self] _ in
                    await self?.backend?.libraryCompletionEnded()
                    return .finished
                }),
            BackgroundWorkUnit(
                .thumbnails,
                state: { [weak self] in
                    self?.libraryWorkState(
                        $0, .thumbnailCrawl, LibraryBackgroundWorkTuning.crawlBatch,
                        isOwed: self?.isThumbnailPrefetchLoading == true) ?? .idle
                },
                run: { [weak self] _ in
                    await self?.timeline?.waitForWholeLibraryCrawlStart()
                    try? await self?.thumbnailFeed?.waitForPrefetchToFinish()
                    return .finished
                }),
            smartSearchSession.backgroundWorkUnit,
            // Like the index, the suggestions wait for the window that the charger opens.
            BackgroundWorkUnit(
                .suggestions,
                state: { kind in
                    let snapshot = LibraryRuntimeState.shared.snapshot()
                    let hasLane = LibraryResourcePolicy.lanes(for: .searchSuggestions, snapshot, hasWindow: true) > 0
                    return kind == .smartSearch && hasLane ? .ready : .idle
                },
                run: { [weak self] _ in
                    self?.updateSearchSuggestions()
                    await self?.searchSuggestions.runWindow()
                    return .finished
                }),
            BackgroundWorkUnit(
                .places,
                state: { [weak self] in
                    guard let self, !applicationIsActive, MapAndPlacesPolicy.isEnabled(), !items.isEmpty,
                        !locationCrawl.isComplete
                    else {
                        return .idle
                    }
                    return libraryWorkState(
                        $0, .locationCrawl, LibraryBackgroundWorkTuning.metadataRequest, isOwed: locationCrawl.isStarted
                    )
                },
                run: { [weak self] _ in await self?.crawlPlacesInWindow() ?? .finished }),
        ]
        return units + [widgetBackgroundWork].compactMap(\.self)
    }

    /// Reads the places while the window is open. The foreground starts this crawl only for the Map.
    private func crawlPlacesInWindow() async -> BackgroundWorkUnit.End {
        guard !applicationIsActive else { return .finished }
        if !locationCrawl.isStarted { placesCrawlBelongsToWindow = true }
        placesWindowIsOpen = true
        startLocationCrawlIfNeeded()
        await locationCrawl.scanEnded()
        placesWindowIsOpen = false
        return locationCrawl.isComplete ? .finished : .deferred
    }

    /// The state of library work that needs a long window, a network and a free lane.
    private func libraryWorkState(
        _ kind: BackgroundWindowKind, _ work: LibraryLaneWork, _ request: LibraryWorkRequest, isOwed: Bool
    ) -> BackgroundWorkUnit.State {
        guard kind != .libraryRefresh else { return .idle }
        let snapshot = LibraryRuntimeState.shared.snapshot()
        if snapshot.network.isReachable, LibraryResourcePolicy.permits(work, request, snapshot) { return .ready }
        return isOwed ? .blocked : .idle
    }

    /// Smart Search keeps its execution time in the foreground. In the background, the short grace lets the running index
    /// step end; then only a background window continues the index.
    func setSmartSearchForeground(_ isForeground: Bool) {
        let change = smartSearchSession.setForeground(isForeground)
        guard !isForeground else { return smartSearchGrace.end() }
        smartSearchGrace.hold { await change?.value }
    }

    private func configureSourceAnalysis(client: ProtonClientFacade, feed: UIKitThumbnailFeed) {
        guard sourceAnalysisRuntime == nil else { return }
        let runtime = LibrarySourceAnalysisRuntime(
            coordinator: client.librarySources,
            feed: feed.feedCore,
            assets: smartSearchAssets,
            initiallyActive: applicationIsActive,
            onAssetsChanged: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.sourceAnalysisRevision &+= 1
                    self.smartSearch?.noteLibraryChanged()
                }
            }
        )
        sourceAnalysis.install(runtime)
    }

    @discardableResult
    private func stopSourceAnalysis() -> Task<Void, Never>? {
        smartSearchAssets.invalidateSourceSession()
        return sourceAnalysis.stop()
    }

    /// Captures native owners before cancellation can detach their live slots. The core retains this snapshot.
    private func captureAndCancelTransientOwners(
        signingOut: Bool, advanceLoadToken: Bool
    ) -> MobileAccountOwners {
        AccountOwnerGraphFactory.captureAndCancel(
            {
                MobileAccountOwners(
                    previousTeardown: teardownTask, facade: facade, load: loadTask, transition: transitionTask,
                    prefetch: prefetchStartTask, favorites: favoriteLoadTask, cacheClear: cacheClearTask,
                    series: seriesDissolutionTask,
                    retry: signingOut ? retrySequence.current : nil,
                    scopeRecovery: signingOut ? scopeRecoveryCoordinator.task : nil,
                    photoBackup: photoBackup, pending: retirePendingGrid(),
                    pendingCloses: Array(pendingGridCloses.values), albumSync: albumSync, feed: thumbnailFeed,
                    refresh: libraryRefreshCoalescer, uploadRefresh: uploadRefreshCoordinator,
                    changeMonitor: libraryChangeMonitor, locationSession: locationCrawl, crawl: locationCrawl.crawl,
                    crawlStarter: locationCrawl.startingTask, locationIndex: locationIndex,
                    viewedMediaCaches: viewedMediaCaches,
                    smartSearch: smartSearchSession, sourceAnalysis: sourceAnalysis, assets: smartSearchAssets,
                    thumbnailUpdates: thumbnailUpdateCoordinator)
            },
            cancel: { active in
                if signingOut {
                    retrySequence.cancel()
                    _ = scopeRecoveryCoordinator.cancel()
                } else {
                    searchSuggestions.reset()
                    active.stopSearch(stopSourceAnalysis: stopSourceAnalysis)
                }
                if advanceLoadToken { loadToken &+= 1 }
                if signingOut { isRecoveringScope = false }
                active.load?.cancel()
                loadTask = nil
                active.transition?.cancel()
                transitionTask = nil
                active.prefetch?.cancel()
                prefetchStartTask = nil
                isThumbnailPrefetchLoading = false
                active.favorites?.cancel()
                favoriteLoadTask = nil
                editedRevertResume.cancel()
                if !signingOut {
                    active.series?.cancel()
                    seriesDissolutionTask = nil
                }
                favoriteState.reset(keepingFavorites: true)
                active.thumbnailShutdown = active.thumbnailUpdates.cancel()
            })
    }

    /// Retires transient retry owners without deleting account data. Every replacement load waits for this
    /// barrier, so a retry never opens a second owner graph while the previous graph still owns SQLite handles.
    private func retireForRetry(advanceLoadToken: Bool = true) async {
        let active = captureAndCancelTransientOwners(
            signingOut: false, advanceLoadToken: advanceLoadToken)
        active.locationSession.retire()
        isRefreshingLibrary = false
        initialLibraryLoadSettled = false
        // A retry keeps the photos visible until the next runtime installs its timeline model.
        retireTimeline(keepingItVisible: true)
        hostLoadState = .preparingInventory
        backend = nil
        replaceDuplicates(using: nil)
        facade = nil
        albumActions = nil
        BackgroundWorkScheduler.shared.stop()
        PhotoBackupBackgroundCoordinator.shared.detach()
        photoBackup = nil
        albumSync = nil
        thumbnailFeed = nil
        #if DEBUG
            await backendRetirementForTesting?()
        #endif

        let coordinator: AccountTeardownCoordinator
        do {
            coordinator = try active.makeCoordinator(signingOut: false, purge: nil)
        } catch {
            preconditionFailure("Duplicate transient retry owner identifier")
        }
        _ = await coordinator.teardown()
    }

    private func teardown() {
        if let source = thumbnailSupportSource {
            SupportDiagnosticsSources.shared.unregisterThumbnailCaches(source)
            thumbnailSupportSource = nil
        }
        LibraryRuntimeState.shared.beginNewGeneration()
        let purgeClaim = BackupLocalDataPurge.claimSignOutPurge()
        isSigningOut = purgeClaim != nil
        pendingSignOutPurgeClaim = purgeClaim
        signOutCleanupFailed = false
        var active = captureAndCancelTransientOwners(signingOut: true, advanceLoadToken: true)
        isRefreshingLibrary = false
        initialLibraryLoadSettled = false
        configuredUID = nil
        session = nil
        cacheContext = nil
        backend = nil
        replaceDuplicates(using: nil)
        facade = nil
        albumActions = nil
        BackgroundWorkScheduler.shared.stop()
        PhotoBackupBackgroundCoordinator.shared.detach()
        photoBackup = nil
        albumSync = nil
        albumCatalogRevision = 0
        retireTimeline(keepingItVisible: false)
        favoriteState.reset(keepingFavorites: false)
        thumbnailFeed = nil
        searchSuggestions.reset()
        active.stopSearch(stopSourceAnalysis: stopSourceAnalysis)
        thumbnailCache = nil
        originalsCache = nil
        previewCache = nil
        hostLoadState = .initial
        active.locationSession.resetForTeardown()
        active.locationIndex.replaceAll([])
        active.locationIndex.updateScanProgress(PhotoLocationScanProgress())
        let purge: AccountOwnerGraphFactory.Shutdown?
        // Transient teardown must not delete account data. Only a claimed sign-out purge may do so.
        if let purgeClaim {
            purge = {
                PendingReplacementLedger.clearForSignOut()
                let succeeded = await ProtonAuthLocalDataPurge.performOffMain(claim: purgeClaim)
                guard succeeded else { throw TeardownFailure.purgeFailed }
            }
        } else {
            purge = nil
        }

        let teardownCoordinator: AccountTeardownCoordinator
        do {
            teardownCoordinator = try active.makeCoordinator(signingOut: true, purge: purge)
        } catch {
            preconditionFailure("Duplicate account teardown owner identifier")
        }
        teardownTask = Task { @MainActor [purgeClaim] in
            let report = await teardownCoordinator.teardown()
            guard purgeClaim != nil else { return }
            if report.succeeded {
                self.pendingSignOutPurgeClaim = nil
                self.isSigningOut = false
            } else {
                self.signOutCleanupFailed = true
            }
        }
    }

    /// Retries only the idempotent purge. The first teardown already joined every account-scoped owner.
    /// A failed retry keeps the durable marker and returns to the finite error presentation.
    func retrySignOutCleanup() {
        guard signOutCleanupFailed, let claim = pendingSignOutPurgeClaim else { return }
        signOutCleanupFailed = false
        teardownTask = Task { @MainActor in
            let succeeded = await ProtonAuthLocalDataPurge.performOffMain(claim: claim)
            if succeeded {
                self.pendingSignOutPurgeClaim = nil
                self.isSigningOut = false
            } else {
                self.signOutCleanupFailed = true
            }
        }
    }

    private func start(
        session: ProtonSession,
        store: SessionKeychainStore,
        preserveVisibleSnapshot: Bool = false
    ) {
        if let source = thumbnailSupportSource {
            SupportDiagnosticsSources.shared.unregisterThumbnailCaches(source)
            thumbnailSupportSource = nil
        }
        LibraryRuntimeState.shared.beginNewGeneration()
        isSigningOut = false
        signOutCleanupFailed = false
        pendingSignOutPurgeClaim = nil
        loadToken &+= 1  // this load supersedes any older in-flight snapshot sort
        let loadGeneration = loadToken
        loadTask?.cancel()
        prefetchStartTask?.cancel()
        prefetchStartTask = nil
        isThumbnailPrefetchLoading = false
        favoriteLoadTask?.cancel()
        favoriteLoadTask = nil
        favoriteState.reset(keepingFavorites: preserveVisibleSnapshot)
        thumbnailUpdateCoordinator.cancel()
        isRefreshingLibrary = false
        initialLibraryLoadSettled = false
        configuredUID = session.uid
        backend = nil
        facade = nil
        albumActions = nil
        let previousPhotoBackup = photoBackup
        photoBackup = nil
        // No current flow is known to leave a pair here. A pair that is still there is closed by the load below, in
        // the teardown order.
        let retiredPendingGrid = retirePendingGrid()
        albumSync = nil
        retireTimeline(keepingItVisible: preserveVisibleSnapshot)
        thumbnailFeed = nil
        searchSuggestions.reset()
        smartSearchSession.stop()
        stopSourceAnalysis()
        hostLoadState = .preparingInventory

        let cacheContext = LocalMediaCacheContext(accountUID: session.uid, keyPassword: session.keyPassword)
        self.cacheContext = cacheContext
        let cache = ThumbnailCache(
            namespace: "mobile-thumbnails",
            derivative: "thumbnail",
            configuration: UIKitMediaCachePolicy.thumbnailByteCacheConfiguration()
        )
        thumbnailCache = cache

        // Separate encrypted stores for the originals and previews of opened photos, keyed to the account and isolated
        // from thumbnails. The viewer fills them.
        let originals = ThumbnailCache(namespace: "mobile-originals", derivative: "original")
        let previews = ThumbnailCache(namespace: "mobile-previews", derivative: "preview")
        cacheContext.configure(cache, originals, previews)
        Task.detached(priority: .utility) { originals.enforceOriginalsLimit() }
        originalsCache = originals
        previewCache = previews
        let supportSource = ThumbnailCacheSupportGroup([cache, previews, originals])
        thumbnailSupportSource = supportSource
        SupportDiagnosticsSources.shared.registerThumbnailCaches(supportSource)

        // Register UIKit pressure and lifecycle signals with the shared governor. Cache registrations are
        // identity-keyed, so a new session replaces the previous cache and feed.
        UIKitMemoryPressureCoordinator.shared.install()
        UIKitMemoryPressureCoordinator.shared.attachByteCache(cache)

        let retiredPendingGridClose = closeRetired(retiredPendingGrid, photoBackup: previousPhotoBackup)
        loadTask = Task { [weak self] in
            await retiredPendingGridClose.value
            guard let self else { return }
            guard !Task.isCancelled, loadGeneration == self.loadToken, self.session == session else { return }
            do {
                // Suggestions validate locations as part of their content identity. Restore the existing
                // encrypted store before publishing settled inventory, even if Map is never opened.
                // This reads local data only; it does not start the GPS crawl or geocoding.
                let locationStore = self.locationStore
                let locationLease = locationStore.configure(
                    accountUID: cacheContext.accountUID, key: cacheContext.encryptionKey)
                #if DEBUG
                    await locationLeaseOpenedForTesting?()
                #endif
                let savedLocations = await Task.detached(priority: .utility) {
                    PhotoLocationIndex.Prepared(locationStore.loadSnapshot())
                }.value
                guard !Task.isCancelled, loadGeneration == self.loadToken, self.session == session,
                    locationStore.isCurrentSessionLease(locationLease)
                else { return }
                self.locationIndex.replaceAll(savedLocations)
                // Map tiles come from Apple, so this runs only where the Map was opened before.
                self.mapPrewarmer.prewarm(self.locationCrawl)
                let client = try await ProtonDriveBackendFactory.makeFacade(
                    session: session,
                    store: store,
                    policy: Self.backendPolicy
                )
                guard !Task.isCancelled,
                    loadGeneration == self.loadToken,
                    self.session == session
                else {
                    await client.shutdown()
                    return
                }
                let backend = client.backend
                let feed = UIKitThumbnailFeed(
                    cache: cache,
                    loader: client.librarySources,
                    targetPixels: 288
                )
                // The pending store, the photo backup and album sync are built the same way on macOS.
                let stack = AccountBackupStack(
                    accountDataDirectory: client.accountDataDirectory,
                    databasePolicy: client.accountDatabasePolicy,
                    identityResolver: client.uploadIdentityResolver,
                    uploader: client.photoUploader,
                    tagAdder: client.photoTagAdder,
                    editReplacement: client.editedPhotoReplacement,
                    albumOperations: client.albumSyncRemoteOps
                )
                let pendingStore = stack.pendingStore
                let photoBackup = stack.photoBackup
                let albumSync = stack.albumSync
                albumSync.setRemoteAlbumsChangedHandler { [weak self] in
                    guard let self,
                        loadGeneration == self.loadToken,
                        self.session == session
                    else { return }
                    self.albumCatalogRevision &+= 1
                }
                await client.uploadCoordinator.start()
                guard !Task.isCancelled,
                    loadGeneration == self.loadToken,
                    self.session == session
                else {
                    await stack.shutdownUnused()
                    await client.shutdown()
                    return
                }
                self.facade = client
                if let seriesDissolution = client.seriesDissolution {
                    self.seriesDissolutionTask?.cancel()
                    self.seriesDissolutionTask = Task(priority: .utility) { [weak self] in
                        await self?.resumePendingSeriesDissolutions(seriesDissolution)
                    }
                }
                if let revert = client.editedOriginalRevert {
                    self.editedRevertResume.start(
                        resume: { await revert.resumeAndSummarize() },
                        report: { [weak self] summary in
                            DebugLog.log(summary.logLine)
                            // The edited photos left the library; the refresh removes them and adds the originals.
                            if summary.finished > 0 { self?.refreshAfterLocalUpload() }
                        })
                }
                self.albumActions = AlbumActionCoordinator(repository: client.albums)
                let replacedPhotoBackup = self.photoBackup
                self.photoBackup = photoBackup
                PhotoBackupBackgroundCoordinator.shared.configure(controller: photoBackup)
                self.albumSync = albumSync
                self.backend = backend
                self.thumbnailFeed = feed
                let replacedPendingGrid = self.configurePendingGrid(
                    store: pendingStore, photoBackup: photoBackup, client: client, feed: feed)
                if self.isRecoveringScope {
                    self.isRecoveringScope = false
                }
                self.loadFavoritesIfNeeded()
                // The live feed's RAM tiers (UIImage wrappers + decoded core) respond to pressure tiers.
                UIKitMemoryPressureCoordinator.shared.attachFeed(feed)
                self.configureSourceAnalysis(client: client, feed: feed)
                self.configureSmartSearch(session: session, client: client, feed: feed)
                BackgroundWorkScheduler.shared.accountStarted(self.backgroundWorkUnits(photoBackup: photoBackup)) {
                    [weak self] in await self?.loadTask?.value
                }
                // No current flow is known to hand back a non-empty pair here. A pair that a replacing start left is
                // closed here, after every assignment of this block. The guard re-checks the load, as the guard after
                // the earlier await does.
                await self.closeRetired(replacedPendingGrid, photoBackup: replacedPhotoBackup).value
                guard !Task.isCancelled, loadGeneration == self.loadToken, self.session == session else { return }
                let timeline = self.makeTimeline(backend: backend, feed: feed, loadGeneration: loadGeneration)
                await self.loadInitialTimeline(
                    timeline, feed: feed, session: session, store: store, loadGeneration: loadGeneration)
            } catch {
                guard TimelineRefreshFailurePolicy.reason(for: error) == .scopeAccessLost else {
                    handleAccountOpenFailure(error, session: session, loadGeneration: loadGeneration)
                    return
                }
                guard !Task.isCancelled, loadGeneration == self.loadToken, self.session == session else { return }
                DebugLog.log("timeline: terminal scope failure during initial load - \(error)")
                // The recovery task must not join the load task that schedules it. Remove this completed owner
                // first, then synchronously register recovery before this main-actor turn ends.
                self.loadTask = nil
                self.scheduleScopeRecovery(
                    failedSession: session,
                    failedStore: store,
                    failedLoadGeneration: loadGeneration
                )
            }
        }
    }

    static func loadFailure(for error: any Error) -> (message: String, retryable: Bool) {
        let failure = LibraryOpenFailurePresentation(for: error)
        return (failure.message, failure.isRetryable)
    }

    /// Opening the account failed before a timeline model existed, so this model shows the failure itself.
    private func handleAccountOpenFailure(_ error: Error, session: ProtonSession, loadGeneration: Int) {
        guard !Task.isCancelled, loadGeneration == loadToken, self.session == session else { return }
        if isRecoveringScope { isRecoveringScope = false }
        let failure = Self.loadFailure(for: error)
        hostLoadState = LibraryLoadPolicy.reduce(
            hostLoadState, .failed(message: failure.message, retryable: failure.retryable))
        initialLibraryLoadSettled = true
    }

    /// Creates the timeline model of this runtime. It asks the source inventory to admit every whole-library listing
    /// before it shows it: otherwise the first visible pass can run against the runtime's empty scope and leave the
    /// loading cover without a rendered thumbnail with which to settle.
    private func makeTimeline(
        backend: any PhotosBackend, feed: UIKitThumbnailFeed, loadGeneration: Int
    ) -> TimelineViewModel {
        let timeline = TimelineViewModel(
            repository: backend, feed: feed.feedCore, library: backend,
            admitWholeLibrary: makeWholeLibraryAdmitter(), supportSources: .shared)
        installTimeline(timeline, feed: feed, loadGeneration: loadGeneration)
        return timeline
    }

    /// Admits a whole-library listing through the source analysis session. A newer inventory supersedes it; every
    /// other answer, such as a stopped runtime, refuses it.
    private func makeWholeLibraryAdmitter() -> TimelineViewModel.WholeLibraryAdmitter {
        { [weak self] items, authority in
            guard let self else { return .superseded }
            return switch await self.sourceAnalysis.synchronizePrimaryInventory(items, authority: authority) {
            case .accepted: .accepted
            case .superseded: .superseded
            default: .rejected
            }
        }
    }

    /// Shows `timeline` as the whole library of this runtime and hands its publications to the account.
    private func installTimeline(_ timeline: TimelineViewModel, feed: UIKitThumbnailFeed?, loadGeneration: Int) {
        endShowing(self.timeline)
        endShowing(retainedTimeline)
        retainedTimeline = nil
        timeline.setPendingPresentation(pendingPresentation)
        self.timeline = timeline
        locationInventoryUIDs = []
        observePublications(of: timeline, loadGeneration: loadGeneration)
        timelineDidPublish(timeline, feed: feed)
    }

    /// Ends the timeline model of the runtime and stops its first load. A retry keeps it visible until the next
    /// runtime installs its own.
    private func retireTimeline(keepingItVisible: Bool) {
        timeline?.cancelLoadAndCrawlStart()
        if keepingItVisible, let timeline {
            endShowing(retainedTimeline)
            retainedTimeline = timeline
        } else if !keepingItVisible {
            endShowing(timeline)
            endShowing(retainedTimeline)
            retainedTimeline = nil
        }
        timeline = nil
        locationInventoryUIDs = []
    }

    /// Moves the revisions past everything that a timeline model showed once it is no longer shown: past its timeline
    /// revisions and past the highest grid revision that was read, whichever source it named.
    private func endShowing(_ timeline: TimelineViewModel?) {
        guard let timeline else { return }
        revisionBase = max(
            revisionBase &+ timeline.wholeLibraryContentRevision &+ 1, highestGridRevision / 4 &+ 1)
    }

    private func observePublications(of timeline: TimelineViewModel, loadGeneration: Int) {
        withObservationTracking {
            _ = timeline.wholeLibraryContentRevision
            // A complete listing with unchanged content still proves which photos Proton lacks.
            _ = timeline.wholeLibraryListingStartedAt
        } onChange: { [weak self, weak timeline] in
            Task { @MainActor [weak self, weak timeline] in
                guard let self, let timeline, self.timeline === timeline, loadGeneration == self.loadToken else {
                    return
                }
                self.timelineDidPublish(timeline, feed: self.thumbnailFeed)
                self.observePublications(of: timeline, loadGeneration: loadGeneration)
            }
        }
    }

    /// Hands a whole-library publication to the pending grid, the location crawl and the crawl progress.
    private func timelineDidPublish(_ timeline: TimelineViewModel, feed: UIKitThumbnailFeed?) {
        let snapshot = timeline.wholeLibraryTimeline
        pendingGrid?.setRemote(snapshot, listedSince: timeline.wholeLibraryListingStartedAt)
        if timeline.wholeLibraryUIDs != locationInventoryUIDs {
            locationInventoryUIDs = timeline.wholeLibraryUIDs
            locationCrawl.updateInventory(snapshot.items)
        }
        if locationCrawl.finishedWithOutdatedInventory {
            locationCrawl.prepareRestart()
            startLocationCrawlIfNeeded()
        }
        if let feed { startCrawlProgressIfNeeded(timeline, feed: feed) }
    }

    /// Runs the shared first load and settles this runtime after it: a lost Drive scope recovers, new photos load
    /// their thumbnails, and the change monitor starts from the revision that the load published.
    private func loadInitialTimeline(
        _ timeline: TimelineViewModel, feed: UIKitThumbnailFeed, session: ProtonSession, store: SessionKeychainStore,
        loadGeneration: Int
    ) async {
        // Retirement cancels the load task; the shared first load then stops too and publishes nothing.
        await withTaskCancellationHandler {
            await timeline.load()
        } onCancel: {
            Task { @MainActor in timeline.cancelLoadAndCrawlStart() }
        }
        guard !Task.isCancelled, loadGeneration == loadToken, self.session == session else { return }
        if timeline.initialLoadFailureReason == .scopeAccessLost {
            DebugLog.log("timeline: terminal scope failure during initial load")
            // The recovery task must not join the load task that schedules it. Remove this completed owner
            // first, then synchronously register recovery before this main-actor turn ends.
            loadTask = nil
            scheduleScopeRecovery(failedSession: session, failedStore: store, failedLoadGeneration: loadGeneration)
            return
        }
        if loadState.failure != nil, isRecoveringScope { isRecoveringScope = false }
        reconcileNewAssetThumbnails(addedUIDs: timeline.takeInitialAuthoritativeAddedUIDs(), feed: feed)
        initialLibraryLoadSettled = true
        startLibraryChangeMonitorIfPossible(
            resetBaseline: true, initialToken: timeline.initialLibraryChangeToken ?? "")
    }

    /// Replaces the source inventory after a trash or restore of this device.
    private func publishSmartSearchInventory(_ items: [PhotoItem]) {
        sourceAnalysis.replacePrimaryInventory(
            items,
            authority: primaryInventoryAuthority,
            onFailure: { [weak self] in self?.timeline?.reportInitialContentFailure() }
        )
    }

    private func startLibraryChangeMonitorIfPossible(
        resetBaseline: Bool = false,
        initialToken: String? = nil,
        personAwaitsLibrary: Bool = false
    ) {
        guard initialLibraryLoadSettled,
            let provider = backend as? any LibraryChangeTokenProvider,
            let recoverySession = session,
            let refreshLease = currentMutationLease()
        else { return }
        // A failed cold load may have settled while inactive. Preserve its retry seed on the next foreground
        // start; otherwise that start would silently establish a baseline without ever loading the inventory.
        let initialToken = initialToken ?? (loadState.failure?.retryable == true ? "" : nil)
        Task { [weak self] in
            // The first check can run at once, so it must meet this request. The guard comes after this wait.
            if personAwaitsLibrary { await self?.backend?.personAwaitsLibrary() }
            guard let self,
                !self.isRecoveringScope,
                refreshLease.isCurrent(loadToken: self.loadToken, sessionUID: self.session?.uid)
            else { return }
            await self.libraryChangeMonitor.restart(
                provider: provider,
                isActive: self.applicationIsActive,
                returningFromBackground: personAwaitsLibrary,
                resetBaseline: resetBaseline,
                initialToken: initialToken,
                holdRefresh: { [weak self] in await self?.isRunningOwnBulkLibraryWrite ?? false },
                onTerminal: { [weak self] _ in
                    await self?.recoverAfterScopeAccessLoss(
                        expectedSession: recoverySession,
                        expectedLoadGeneration: refreshLease.loadToken
                    )
                },
                onChange: { [weak self] in
                    guard let self else { return .retry }
                    return await self.libraryRefreshCoalescer.request { [weak self] in
                        guard let self else { return .retry }
                        return await self.performLibraryRefresh(
                            lease: refreshLease, afterChangeFrom: self.libraryChangeMonitor
                        ).outcome
                    }
                }
            )
        }
    }

    private func performLibraryRefresh(
        lease refreshLease: MobileLibraryMutationLease, afterChangeFrom monitor: LibraryChangeMonitor? = nil
    ) async -> MobileLibraryRefreshResult {
        guard !isRecoveringScope,
            refreshLease.isCurrent(loadToken: loadToken, sessionUID: session?.uid),
            let timeline
        else { return .init(outcome: .retry, failureReason: .cancelled) }
        isRefreshingLibrary = true
        defer { isRefreshingLibrary = false }
        let result = await timeline.refreshLibraryInBackground(afterChangeFrom: monitor)
        // A refresh that ends after sign-out, a retry or a scope recovery belongs to a retired runtime.
        guard refreshLease.isCurrent(loadToken: loadToken, sessionUID: session?.uid), self.timeline === timeline else {
            return .init(outcome: .retry, failureReason: .cancelled)
        }
        // The shared model already decided silent and terminal; the monitor outcome comes from its result.
        guard result.failureReason == nil else {
            return .init(outcome: result.monitorOutcome, failureReason: result.failureReason)
        }
        if let thumbnailFeed { reconcileNewAssetThumbnails(addedUIDs: result.addedUIDs, feed: thumbnailFeed) }
        // The same opaque server event token covers album mutations. Reuse this central foreground
        // refresh instead of adding a second poller; Collections reloads through its existing revision key.
        albumCatalogRevision &+= 1
        // Another device's favorite change moves the same token, so refreshLibrarySources reads them again.
        favoriteState.observeLibraryToken(result.publishedLibraryChangeToken)
        refreshLibrarySources()
        return .init(
            outcome: result.monitorOutcome,
            failureReason: nil,
            contentUnchanged: result.contentUnchanged
        )
    }
}

#if DEBUG
    // MARK: - Isolated fixture (hosted tests only)

    extension MobileLibraryModel {
        /// The session lease of the location store, so a hosted test sees when a load configures the store.
        var locationStoreLeaseForTesting: PhotoLocationStore.SessionLease? { locationStore.captureSessionLease() }

        /// Retires the current mutation lease, so a hosted test can fail the re-validation after a delete.
        func bumpMutationLeaseForTesting() { loadToken &+= 1 }

        /// The task that runs the ordered sign-out teardown and clears `isSigningOut`, so a hosted test awaits
        /// the end of sign-out instead of polling model state. Debug builds only.
        var signOutTeardownTaskForTesting: Task<Void, Never>? { teardownTask }

        /// The running closes of retired pending grid pairs, so a hosted test joins the end of a pair close
        /// instead of polling the store. A finished close removes itself, so snapshot before releasing a hold.
        var pendingGridClosesForTesting: [Task<Void, Never>] { Array(pendingGridCloses.values) }

        /// Installs a deterministic, already loaded account into this model without any network or keychain
        /// access. The production composition above it (scene roots, tab shell, timeline screens, grids, viewer)
        /// is untouched; only the account backend and its content are replaced by the given values.
        ///
        /// `configure(session:store:)` for the same session becomes a no-op because the account is already
        /// configured, and `configure(session: nil, …)` runs the ordinary ordered teardown. Debug builds only.
        func installIsolatedLibrary(
            session: ProtonSession,
            store: SessionKeychainStore,
            backend: any PhotosBackend,
            sections: [TimelineSection],
            thumbnailFeed: UIKitThumbnailFeed,
            thumbnailCache: ThumbnailCache? = nil,
            previewCache: ThumbnailCache? = nil,
            albums: AlbumsRepository? = nil
        ) {
            albumActions = albums.map(AlbumActionCoordinator.init(repository:))
            self.store = store
            self.session = session
            configuredUID = session.uid
            self.backend = backend
            self.thumbnailFeed = thumbnailFeed
            self.thumbnailCache = thumbnailCache
            self.previewCache = previewCache
            // Unread favorites, so the first library refresh reads them like a signed-in account.
            favoriteState.reset(keepingFavorites: false)
            let timeline = TimelineViewModel(
                repository: backend, feed: thumbnailFeed.feedCore, library: backend,
                admitWholeLibrary: makeWholeLibraryAdmitter(), supportSources: .shared)
            installTimeline(timeline, feed: thumbnailFeed, loadGeneration: loadToken)
            timeline.installIsolatedWholeLibraryForTesting(sections)
        }

        /// Settles the installed library like a completed initial load and reads its favorites, so search
        /// suggestions compute as they do for a signed-in account.
        func settleIsolatedLibraryForTesting(initialToken: String? = nil) {
            initialLibraryLoadSettled = true
            loadFavoritesIfNeeded()
            if let initialToken {
                startLibraryChangeMonitorIfPossible(resetBaseline: true, initialToken: initialToken)
            }
        }

        func refreshIsolatedLibraryForTesting() async -> LibraryChangeRefreshOutcome {
            guard let lease = currentMutationLease() else { return .retry }
            return await performLibraryRefresh(lease: lease).outcome
        }

        func installIsolatedDuplicatesForTesting(_ finder: any ExactDuplicateMerging) {
            replaceDuplicates(using: finder)
        }

        var isolatedInventoryAuthorityForTesting: SourceInventoryAuthority { primaryInventoryAuthority }

        /// Runs the shipping first load of a new timeline model on `repository` for the installed isolated account.
        func loadIsolatedInitialTimelineForTesting(repository: any PhotosRepository) async {
            guard let thumbnailFeed, let session, let store else { return }
            initialLibraryLoadSettled = false
            let timeline = TimelineViewModel(
                repository: repository, feed: thumbnailFeed.feedCore, library: backend,
                admitWholeLibrary: makeWholeLibraryAdmitter(), supportSources: .shared)
            installTimeline(timeline, feed: thumbnailFeed, loadGeneration: loadToken)
            await loadInitialTimeline(
                timeline, feed: thumbnailFeed, session: session, store: store, loadGeneration: loadToken)
        }

        /// Replays first-load outcomes through the shipping reducer without a real account request.
        func applyIsolatedLibraryLoadEventsForTesting(_ events: [LibraryLoadEvent]) {
            if let timeline {
                timeline.applyIsolatedInitialLoadEventsForTesting(events, from: .initial)
            } else {
                // Before an account opens, no repository or feed exists from which to create a timeline model.
                // This fixture drives the host-owned account-open state through the same shipping reducer.
                // Once a timeline exists, only its core fixture replays the library events above.
                hostLoadState = events.reduce(.initial) { LibraryLoadPolicy.reduce($0, $1) }
            }
        }

        /// Fails the account open with `error` through the shipping handler, so a test sees the sentence and the Try
        /// again decision that `LibraryOpenFailurePresentation` gives this host. An open failure happens before a
        /// timeline model exists, so the fixture drops its own.
        func applyIsolatedOpenFailureForTesting(_ error: Error, session: ProtonSession) {
            timeline = nil
            self.session = session
            handleAccountOpenFailure(error, session: session, loadGeneration: loadToken)
        }

        /// Stands for an initial library load that runs until `load` returns and settles then.
        func installIsolatedInitialLoadForTesting(_ load: @escaping @MainActor () async -> Void) {
            initialLibraryLoadSettled = false
            loadTask = Task { [weak self] in
                await load()
                self?.initialLibraryLoadSettled = true
            }
        }

        func installIsolatedBackupForTesting(_ controller: PhotoLibraryBackupController) {
            photoBackup = controller
        }

        /// Also shows the pending photos of `controller` in the grid, without Apple Photos thumbnails.
        func installIsolatedPendingBackupForTesting(
            _ controller: PhotoLibraryBackupController, store: PendingBackupManifestStore,
            remote: any PendingRemoteEffects
        ) {
            photoBackup = controller
            let replaced = startPendingGrid(store: store, photoBackup: controller, remote: remote, feed: nil).replaced
            precondition(replaced.isEmpty, "A test installs the pending grid into a model that has none.")
        }

        func installIsolatedSmartSearchForTesting(_ controller: MLSmartSearchController) {
            smartSearchSession.installForTesting(controller)
        }

        func installIsolatedAlbumSyncForTesting(_ controller: AlbumSyncController) {
            albumSync = controller
        }

        /// Installs the real source runtime for bound-feed lifecycle regression tests.
        func installIsolatedSourceAnalysisForTests(_ runtime: LibrarySourceAnalysisRuntime) {
            sourceAnalysis.install(runtime)
        }

        /// Drives the production crawl and new-identity paths: the timeline model shows `sections` as its next listing.
        func replaceIsolatedThumbnailInventoryForTests(_ sections: [TimelineSection]) {
            guard let timeline, let thumbnailFeed else { return }
            let shownBefore = timeline.wholeLibraryUIDs
            timeline.installIsolatedWholeLibraryForTesting(sections)
            startIsolatedThumbnailPrefetchForTests()
            reconcileNewAssetThumbnails(
                addedUIDs: LibraryInventoryDelta.addedUIDs(previous: shownBefore, current: timeline.wholeLibraryUIDs),
                feed: thumbnailFeed)
        }

        /// Starts the whole-library crawl of the installed library and its activity pill, as a first load does.
        func startIsolatedThumbnailPrefetchForTests() {
            guard let timeline, let thumbnailFeed else { return }
            timeline.startIsolatedWholeLibraryCrawlForTesting()
            startCrawlProgressIfNeeded(timeline, feed: thumbnailFeed)
        }
    }
#endif
