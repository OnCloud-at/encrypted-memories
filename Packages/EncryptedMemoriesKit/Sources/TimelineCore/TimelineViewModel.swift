import Foundation
import GridCore
import MediaFeedCore
import Observation
import PhotosCore

public struct TimelineRefreshResult: Sendable, Equatable {
    public let uploadedUID: PhotoUID?
    public let foundItem: PhotoItem?
    public let timelineCountBefore: Int
    public let timelineCountAfter: Int
    public let filterDescription: String
    public let elapsedMs: Double
    public let errorMessage: String?
    public let failureReason: TimelineRefreshFailureReason?
    public let addedUIDs: [PhotoUID]
    /// Revision paired with the whole-library projection this refresh published. Nil for filtered routes.
    public let publishedLibraryChangeToken: String?
    /// A filtered route or a provisional listing cannot vouch for a displayed server list.
    public let provenLibraryToken: String?
    /// False when the refresh loaded a filtered route, which can never confirm a whole-library revision.
    public let coversWholeLibrary: Bool
    /// True when the refresh succeeded and the loaded content equals the content that was already shown.
    public let contentUnchanged: Bool

    public var found: Bool { foundItem != nil }

    public init(
        uploadedUID: PhotoUID?,
        foundItem: PhotoItem?,
        timelineCountBefore: Int,
        timelineCountAfter: Int,
        filterDescription: String,
        elapsedMs: Double,
        errorMessage: String? = nil,
        failureReason: TimelineRefreshFailureReason? = nil,
        addedUIDs: [PhotoUID] = [],
        publishedLibraryChangeToken: String? = nil,
        coversWholeLibrary: Bool = true,
        proven: Bool = false,
        contentUnchanged: Bool = false
    ) {
        self.uploadedUID = uploadedUID
        self.foundItem = foundItem
        self.timelineCountBefore = timelineCountBefore
        self.timelineCountAfter = timelineCountAfter
        self.filterDescription = filterDescription
        self.elapsedMs = elapsedMs
        self.errorMessage = errorMessage
        self.failureReason = failureReason
        self.addedUIDs = addedUIDs
        self.publishedLibraryChangeToken = publishedLibraryChangeToken
        self.coversWholeLibrary = coversWholeLibrary
        provenLibraryToken = coversWholeLibrary && proven ? publishedLibraryChangeToken : nil
        self.contentUnchanged = contentUnchanged
    }

    /// The change monitor's outcome for a refresh that succeeded.
    public var refreshedOutcome: LibraryChangeRefreshOutcome {
        coversWholeLibrary ? .refreshed(token: publishedLibraryChangeToken) : .refreshedWithoutRevision
    }

    /// What the change monitor does next, for a success and for every failure.
    public var monitorOutcome: LibraryChangeRefreshOutcome {
        // A load that found nothing new is a success and keeps the token that it published.
        guard let failureReason, failureReason != .unchanged else { return refreshedOutcome }
        return TimelineRefreshFailurePolicy.monitorOutcome(for: failureReason)
    }
}

@MainActor
@Observable
public final class TimelineViewModel {
    public enum State {
        case loading
        case empty
        case loaded([TimelineSection])
        /// `retryable` requests the retry affordance in the shell.
        case failed(String, retryable: Bool)
    }

    public internal(set) var state: State = .loading {
        didSet { contentRevision &+= 1 }
    }
    /// Monotonic identity for the active route's canonical content. Search workers key results to it so a
    /// completion from an older route/load can never be published over newer sections.
    public private(set) var contentRevision: UInt64 = 0
    /// Shared first-presentation state. A non-empty cached inventory becomes presentable as soon as its visible
    /// Metal viewport is drawn; server-token validation continues without extending launch latency. Cached empty
    /// remains provisional until Proton confirms it, so the shell never flashes a false empty library.
    public private(set) var initialLibraryLoadState: LibraryLoadState = .initial
    /// Event-token baseline captured by the shared cache-validation policy. The host seeds its foreground
    /// monitor with this only after `load()` settles, so a mutation during startup cannot be consumed silently.
    public private(set) var initialLibraryChangeToken: String?
    /// A terminal startup failure requires account-scope recovery instead of an ordinary retry against the same
    /// backend. The host reads this after the coalesced initial load completes.
    public private(set) var initialLoadFailureReason: TimelineRefreshFailureReason?
    /// The library on screen is not confirmed as current: the first load runs, or All Photos shows the saved library
    /// and nothing has confirmed the whole library since. A failed listing keeps it. It clears when a listing of the
    /// whole library completes, when the check proves the saved library current, when a first load without a saved
    /// library ends, when another route is shown, and when this model ends. Back on All Photos it holds again until
    /// that listing completes. It turns on `launchRefreshActivityDelay` after that state began, so a quick check never
    /// shows the pill. It ends only after the last caller that waits for the first load continued: that caller hands
    /// the new photos to the thumbnail work without a gap.
    private var isRefreshingAtLaunch = false
    public var showsRefreshActivity: Bool { isRefreshingAtLaunch || isCatchingUp }
    private var isCatchingUp = false
    private static let minimumCatchUpActivity: Duration = .seconds(1)
    @ObservationIgnored private var hideCatchUpActivity: Task<Void, Never>?

    /// How long the library stays unconfirmed before the hosts show the pill.
    public static let launchRefreshActivityDelay: Duration = .milliseconds(800)
    @ObservationIgnored var refreshActivityClock = TimelineRefreshClock.continuous
    @ObservationIgnored private(set) var launchLoadWaiters = 0
    @ObservationIgnored private(set) var launchRefreshRetired = false
    @ObservationIgnored private var launchRefreshActivityTask: Task<Void, Never>?
    @ObservationIgnored private var initialAuthoritativeAddedUIDs: [PhotoUID] = []
    private var provisionalProjection: TimelineContentProjection?
    private(set) var provisionalRevision: UInt64 = 0
    @ObservationIgnored private var provisionalGeneration: UInt64 = 0
    @ObservationIgnored private var provisionalDemand: ProvisionalTimelineDemand?

    public var isProvisionalPresentation: Bool { filter == .all && provisionalProjection != nil }
    /// Flat, chronological items of the currently active route (whole library for `.all`, else the
    /// filtered tag/album/trash set) - backs selection and the upload-found lookup, not viewer paging.
    public private(set) var allItems: [PhotoItem] = [] {
        didSet {
            presentationItems = filter == .all ? allItems : Array(allItems.reversed())
            allItemsRevision &+= 1
        }
    }
    /// Changes with every `allItems` assignment, so a refresh can tell whether its off-main comparison still holds.
    @ObservationIgnored private var allItemsRevision: UInt64 = 0
    /// Reuse one display array across grid, viewer and chrome updates. Only collections reverse it;
    /// the full library retains its chronological order and bottom-trailing anchor.
    public private(set) var presentationItems: [PhotoItem] = []
    /// Stable identity snapshot of the whole `.all` library. Filter and map routes must never be
    /// interpreted as asset deletion by consumers such as Smart Search.
    public private(set) var wholeLibraryUIDs: [PhotoUID] = []
    public private(set) var wholeLibraryRevision: UInt64 = 0
    /// Monotonic revision for canonical item content. Unlike `wholeLibraryRevision`, this also advances
    /// when metadata changes without changing identity or order.
    public private(set) var wholeLibraryContentRevision: UInt64 = 0
    /// Content revision of the whole library for location work. Nil until a whole-library load succeeded.
    public private(set) var wholeLibraryLocationRevision: UInt64?
    /// Completeness of the whole-library inventory published to source-aware derived-data consumers.
    public private(set) var wholeLibraryInventoryAuthority: SourceInventoryAuthority = .hydrating
    public private(set) var wholeLibraryInventoryAuthorityRevision: UInt64 = 0
    /// Revision of the identity/order that actually drives Metal grid presentation. Metadata enrichment can
    /// update `contentRevision` without rebuilding an unchanged whole-library grid.
    /// With pending photos the whole-library grid uses 4n + 2, so it never shares a value with the Proton
    /// timeline (4n) or a filtered route (4n + 1).
    public var gridSourceRevision: UInt64 {
        switch filter {
        case .all where isProvisionalPresentation: provisionalRevision &* 4 &+ 3
        case .all where showsPendingPhotos: pendingPresentation.membershipRevision &* 4 &+ 2
        case .all: wholeLibraryRevision &* 4
        default: contentRevision &* 4 &+ 1
        }
    }

    /// Local photos on their way to Proton, merged into the whole-library grid by the shared presenter. The
    /// Proton timeline stays in `allItems` and the whole-library snapshot for every remote-only consumer
    /// (search, Map, Smart Search, trash and export).
    public private(set) var pendingPresentation = PendingTimelinePresentation.empty

    /// Moves only when pending photos join or leave the whole library, not with their upload progress.
    public var pendingMembershipRevision: UInt64 { pendingPresentation.membershipRevision }

    public func setPendingPresentation(_ presentation: PendingTimelinePresentation) {
        pendingPresentation = presentation
    }

    /// True while the whole-library grid shows pending photos. It waits for the Proton timeline, so a slow
    /// first load never shows only local photos.
    public var showsPendingPhotos: Bool {
        filter == .all && wholeLibraryHasPendingPhotos
    }

    /// The whole library has pending photos to show, whichever route is shown. They wait until the Proton library is
    /// known or settled empty.
    private var wholeLibraryHasPendingPhotos: Bool {
        !pendingPresentation.isCanonical && !pendingPresentation.items.isEmpty
            && (!wholeLibrarySnapshot.items.isEmpty || initialLibraryLoadState.isEmpty)
    }

    /// Upload badges of the items that `showTransientItems` shows.
    private var transientUploadBadges = PendingUploadBadges.empty

    /// Local photos deleted before upload, shown in "Zuletzt gelöscht" with the Proton trash.
    public private(set) var pendingTrash = PendingTrashPresentation.empty

    public func setPendingTrash(_ trash: PendingTrashPresentation) {
        pendingTrash = trash
        // The trash grid rebuilds for a new list; other routes do not show it.
        if filter == .trash { contentRevision &+= 1 }
    }

    private var showsPendingTrash: Bool { filter == .trash && !pendingTrash.isEmpty }

    /// The route state the grid shows. A library without Proton photos still shows its pending photos, and an
    /// empty Proton trash still shows photos deleted before upload.
    public var gridState: State {
        if isProvisionalPresentation, let provisionalProjection { return .loaded(provisionalProjection.sections) }
        if filter == .all, case .empty = state,
            !LibraryEmptyPolicy.isCompletelyEmpty(
                knownItemCount: allRouteSnapshot == nil ? nil : wholeLibrarySnapshot.count,
                authority: wholeLibraryInventoryAuthority
            )
        {
            if let failure = initialLibraryLoadState.failure {
                return .failed(failure.message, retryable: failure.retryable)
            }
            return .loading
        }
        guard showsPendingPhotos || showsPendingTrash else { return state }
        switch state {
        case .loaded, .empty: return .loaded(pendingSections)
        case .loading, .failed: return state
        }
    }

    /// Sections of the grid; see `gridState`.
    public var gridSections: [TimelineSection] {
        if isProvisionalPresentation, let provisionalProjection { return provisionalProjection.sections }
        return showsPendingPhotos || showsPendingTrash ? pendingSections : currentSections
    }

    /// Grid and viewer items; see `gridState`.
    public var gridItems: [PhotoItem] {
        if isProvisionalPresentation, let provisionalProjection { return provisionalProjection.snapshot.items }
        if showsPendingPhotos { return pendingPresentation.items }
        if showsPendingTrash { return pendingTrash.merged(intoNewestFirst: presentationItems) }
        return presentationItems
    }

    /// The grid items with these identities, pending photos included, for actions on a selection.
    public func gridItems(matching uids: Set<PhotoUID>) -> [PhotoItem] {
        guard !isProvisionalPresentation else { return [] }
        switch filter {
        case .all:
            return showsPendingPhotos
                ? pendingPresentation.snapshot.items(withUIDs: uids) : allLibraryItems(matching: uids)
        case .trash:
            return allItems.filter { uids.contains($0.uid) } + pendingTrash.items.filter { uids.contains($0.uid) }
        default:
            return allItems.filter { uids.contains($0.uid) }
        }
    }

    /// Upload badges of the whole-library grid, and "Nicht gesichert" badges in the trash.
    public var pendingUploadBadges: PendingUploadBadges {
        switch filter {
        case .all: pendingPresentation.uploadBadges
        case .trash: pendingTrash.badges
        case .map: transientUploadBadges
        default: .empty
        }
    }

    private var pendingSections: [TimelineSection] {
        let items = gridItems
        guard let first = items.first else { return [] }
        return [TimelineSection(id: "pending-presentation", date: first.captureTime, title: "", items: items)]
    }

    private let repository: PhotosRepository
    private let library: PhotoLibraryProvider?
    public let feed: ThumbnailFeedCore

    /// The active filter/album. `.all` is the whole library (fast SDK path); others use direct REST.
    public private(set) var filter: PhotoFilter = .all {
        didSet {
            if (filter == .all) != (oldValue == .all) {
                if filter != .all { provisionalDemand?.end() }
                presentationItems = filter == .all ? allItems : Array(allItems.reversed())
                updateLaunchRefreshActivity()
            }
        }
    }

    /// The answer of the source inventory to a whole-library listing before this model publishes it.
    public enum WholeLibraryAdmission: Sendable, Equatable {
        /// The source inventory admitted the listing; the model publishes it.
        case accepted
        /// A newer source inventory replaced this one; the model publishes nothing and reports no failure.
        case superseded
        /// The source inventory refused the listing; the model publishes nothing.
        case rejected
    }

    /// Asks the source inventory to admit a whole-library listing before it is shown. Nil publishes every listing at
    /// once; a host that admits its inventory after publication passes nil.
    public typealias WholeLibraryAdmitter =
        @MainActor (_ items: [PhotoItem], _ authority: SourceInventoryAuthority) async -> WholeLibraryAdmission

    private let admitWholeLibrary: WholeLibraryAdmitter?
    /// Receives what All Photos shows and how its first listing ended. Only the main timeline of a host passes it, so
    /// the grid of a picker or a map cannot replace its values.
    private let supportSources: SupportDiagnosticsSources?

    public init(
        repository: PhotosRepository, feed: ThumbnailFeedCore, library: PhotoLibraryProvider? = nil,
        admitWholeLibrary: WholeLibraryAdmitter? = nil, supportSources: SupportDiagnosticsSources? = nil
    ) {
        self.repository = repository
        self.library = library
        self.feed = feed
        self.admitWholeLibrary = admitWholeLibrary
        self.supportSources = supportSources
    }

    /// Drains additions discovered while an authoritative startup load replaced a persisted inventory.
    public func takeInitialAuthoritativeAddedUIDs() -> [PhotoUID] {
        defer { initialAuthoritativeAddedUIDs.removeAll(keepingCapacity: false) }
        return initialAuthoritativeAddedUIDs
    }

    /// Recent filtered-route sections make revisits instant while fresh requests refresh behind. Core bounds this
    /// session cache to eight routes and protects the active route. `.all` stays in its retained whole-library
    /// snapshot instead of entering this cache.
    @ObservationIgnored private var filterCache = TimelineFilterCache()

    /// In-memory snapshot of the `.all` route's sections for this session, so returning to All Photos shows
    /// its content instantly from memory (no disk read, no re-dedup) - the counterpart to `filterCache` for
    /// the whole-library route, which otherwise re-materialized from the repository on every revisit. Kept in
    /// sync by `applyAllContent`, refreshes, and the semantic trash/restore commits below.
    @ObservationIgnored private var allRouteSnapshot: [TimelineSection]?
    /// SwiftUI/AppKit may transiently mount more than one timeline host while the window settles. All callers
    /// must await the same startup refresh so validation, persistence, and monitor-token capture run once.
    @ObservationIgnored private var initialLoadTask: Task<Void, Never>?
    /// The whole-library listing that a surface over another route started; concurrent callers share it.
    @ObservationIgnored private var wholeLibraryLoadTask: Task<WholeLibraryLoadFailure?, Never>?
    /// Why All Photos' last own listing failed: the app's own sentence, or empty when it has none. A saved library on
    /// screen keeps the first-load state free of the failure, so the picker reads the reason here.
    @ObservationIgnored private var lastWholeLibraryListingFailure: WholeLibraryLoadFailure?
    /// All Photos' own loads (its first load, its retry or a switch to All Photos) while their listing runs, and the
    /// callers that wait for it to end.
    @ObservationIgnored private var runningWholeLibraryListings = 0
    @ObservationIgnored private var wholeLibraryListingWaiters: [CheckedContinuation<Void, Never>] = []
    /// Completion of that single-flight startup request is intentionally separate from presentation readiness:
    /// a rendered non-empty cache may uncover while this remains false and validation continues in the task.
    @ObservationIgnored private var initialLoadCompleted = false
    /// Whole-library crawl setup is background work. Keep it cancellable and outside the cached-token/visible
    /// launch path so checkpoint I/O and UID ordering never hold the launch veil up.
    @ObservationIgnored private var prefetchStartTask: Task<Void, Never>?
    /// This model starts the whole-library crawl once. It does not restart it for a later photo: that photo reaches the
    /// feed through the host's incremental update coordinator (`TimelineRefreshResult.addedUIDs`). The feed itself still
    /// restarts its crawl when the source scope changes (`ThumbnailFeedCore.reconcile`). A route crawl replaces the
    /// crawl list; All Photos then starts the whole-library crawl again.
    @ObservationIgnored private var wholeLibraryCrawlIsCurrent = false
    /// Indexed view of the same `.all` projection. It is built together with the normalized sections off-main,
    /// then retained so Map/viewer lookups never rebuild a whole-library dictionary on the main actor.
    @ObservationIgnored private var wholeLibrarySnapshot = TimelineSnapshot()
    /// Successful server mutations are overlaid on every later fetch for this session. This closes the race
    /// where an older in-flight response completed after trash/restore and resurrected an item in a grid.
    @ObservationIgnored private var removals = TimelineRemovalOverlay()
    /// The last trash or restore projection. The next one waits for it.
    @ObservationIgnored private var lastCommit: Task<Void, Never>?
    /// Moves with every committed trash or restore, also before a whole-library snapshot exists.
    @ObservationIgnored private var wholeLibraryMutationRevision: UInt64 = 0
    /// Moves with every write of the whole-library snapshot or its authority: a load, a refresh, a trash or restore
    /// projection, a settled result. An equal result counts too, so it overtakes an older reader.
    @ObservationIgnored private var wholeLibraryWriteCount: UInt64 = 0
    /// Moves with every route entry that a filtered load, a refresh or an emptied trash stores: a trash or restore
    /// projection that computed meanwhile runs again instead of writing its older routes over the newer entry.
    @ObservationIgnored private var routeStoreCount: UInt64 = 0

    /// Stores `sections` as the newest entry of the filtered `route`.
    private func storeRoute(_ sections: [TimelineSection], for route: PhotoFilter) {
        routeStoreCount &+= 1
        filterCache.insert(sections, for: route, activeRoute: filter)
    }

    /// `change` compares `projection` with the current whole-library snapshot. Without it, the comparison runs here.
    /// `listedSince` is the start of the complete listing behind `projection`; every other write passes nil.
    private func updateAllRouteSnapshot(
        _ projection: TimelineContentProjection,
        change: TimelineProjectionChange? = nil,
        listedSince: Date? = nil
    ) {
        let contentChanged = change?.contentChanged ?? (wholeLibrarySnapshot != projection.snapshot)
        wholeLibraryWriteCount &+= 1
        allRouteSnapshot = projection.sections
        wholeLibrarySnapshot = projection.snapshot
        // After the snapshot, so an observer of the start reads the snapshot that the listing produced.
        if wholeLibraryListingStartedAt != listedSince { wholeLibraryListingStartedAt = listedSince }
        if contentChanged { wholeLibraryContentRevision &+= 1 }
        // A cached snapshot shows the grid, but only a successful whole-library load makes the library known for
        // location work: a stale or empty cache must not prune saved pins.
        if wholeLibraryInventoryAuthority == .authoritative,
            wholeLibraryLocationRevision != .some(wholeLibraryContentRevision)
        {
            wholeLibraryLocationRevision = wholeLibraryContentRevision
        }
        let uids = projection.uids
        guard change?.identitiesChanged ?? (uids != wholeLibraryUIDs) else { return }
        wholeLibraryUIDs = uids
        wholeLibraryRevision &+= 1
    }

    /// What a whole-library result depends on: every write of the whole-library snapshot and the committed trashes and
    /// restores. A writer captures it before it reads or projects and compares it before it writes. A cache, a full
    /// listing or a refresh that was read while it moved is overtaken.
    private var wholeLibraryPublication: [UInt64] {
        [wholeLibraryWriteCount, wholeLibraryMutationRevision]
    }

    /// Revisions of everything that a refresh compares with. Equal values mean equal content.
    private var shownTimelineRevisions: [UInt64] {
        [allItemsRevision, wholeLibraryRevision, wholeLibraryContentRevision]
    }

    /// A refreshed route and its comparison with the content shown when the refresh started.
    private struct RouteRefresh: Sendable {
        let projection: TimelineContentProjection
        /// The route shows exactly these items already.
        let unchanged: Bool
        /// The comparison with the whole-library snapshot; nil for other routes.
        let wholeLibraryChange: TimelineProjectionChange?
    }

    /// Builds the route projection and compares it off the main actor, so an unchanged refresh makes no pass
    /// over the library on the main actor.
    private func prepareRefreshOffMain(
        _ sections: [TimelineSection],
        for route: PhotoFilter,
        shownItems: [PhotoItem],
        shownWholeLibrary: TimelineSnapshot?,
        reusing cached: TimelineContentProjection? = nil
    ) async -> RouteRefresh {
        let hidden = removals.hidden(on: route)
        return await Task.detached(priority: .userInitiated) {
            // A stable token can still accompany a local edit. Reuse only an exact reread, including item order.
            let projection: TimelineContentProjection
            if let cached, hidden.isEmpty, sections.count == 1, cached.sections == sections {
                projection = cached
            } else {
                projection = TimelineContentProjection(sections: sections).removing(hidden)
            }
            return RouteRefresh(
                projection: projection,
                unchanged: Self.timelineContentUnchanged(projection.sections, vs: shownItems),
                wholeLibraryChange: shownWholeLibrary.map { TimelineProjectionChange(from: $0, to: projection) }
            )
        }.value
    }

    /// When the complete Proton listing that the whole library shows started, at the latest. Nil while the whole
    /// library shows anything else: a saved library, a rebuild without a listing, a provisional page or a trash
    /// projection.
    public private(set) var wholeLibraryListingStartedAt: Date?

    private func updateWholeLibraryAuthority(_ authority: SourceInventoryAuthority) {
        guard wholeLibraryInventoryAuthority != authority else { return }
        wholeLibraryInventoryAuthority = authority
        wholeLibraryInventoryAuthorityRevision &+= 1
        wholeLibraryWriteCount &+= 1
        supportSources?.publishLibraryListing { $0.shownAuthority = authority }
        updateLaunchRefreshActivity()
    }

    /// Whether `sections` flattens to exactly `items` (same `PhotoItem`s, same order) without allocating the
    /// flattened array - the content-equality that lets an unchanged refresh/revisit skip state reassignment
    /// (no grid rebuild, no month-marker rebuild, no thumbnail-prefetch restart, scroll + selection preserved).
    /// Pure + `nonisolated`, so it is trivially testable and safe to evaluate off the main actor.
    public nonisolated static func timelineContentUnchanged(
        _ sections: [TimelineSection], vs items: [PhotoItem]
    ) -> Bool {
        var count = 0
        for section in sections { count += section.items.count }
        guard count == items.count else { return false }
        var i = 0
        for section in sections {
            for item in section.items {
                if item != items[i] { return false }
                i += 1
            }
        }
        return true
    }

    /// Records one refresh outcome per revision rather than per frame.
    private func noteRefresh(_ event: String) {
        PhotoDiagnostics.shared.increment("timeline.refresh.\(event)")
        PhotoDiagnostics.shared.emit(
            "TimelineRefreshPerf",
            [
                "event": event, "filter": Self.describe(filter), "rows": "\(allItems.count)",
            ])
    }

    /// Switches what the grid shows. `.all` reuses the cached/SDK timeline; tag & album views load
    /// from the direct endpoints. A smart collection is a part of the library, which the grid narrows. No-op if already
    /// showing that filter.
    public func select(_ route: PhotoFilter) async {
        let newFilter = route.smartCollection != nil || route.personID != nil ? .all : route
        guard newFilter != filter else { return }
        filter = newFilter
        if route.smartCollection != nil || route.personID != nil, let allRouteSnapshot {
            await displayAllContent(allRouteSnapshot)
        } else if newFilter == .all {
            await loadAll(force: true)
        } else {
            await loadFiltered(newFilter)
        }
    }

    /// Switches the route like `select(_:)`. When All Photos is shown afterwards, the whole library has loaded, so
    /// the monitor can confirm a revision that a filtered route deferred. A newer selection can replace this one
    /// while it loads: only the route that ends up shown counts.
    public func select(_ newFilter: PhotoFilter, resuming monitor: LibraryChangeMonitor) async {
        await select(newFilter)
        if filter == .all { await monitor.resumeDeferredRefresh() }
    }

    /// Re-runs the selected filter for the error-state Retry action. It does not fall back to `.all`.
    public func retry() async {
        if filter == .all {
            if allRouteSnapshot == nil, initialLibraryLoadState.failure != nil {
                applyInitialLoad(.reset)
            }
            await loadAll(force: true)
        } else {
            await loadFiltered(filter)
        }
    }

    /// Reloads the shown route after the connection returned. A person waits for it only while nothing is loaded.
    public func reloadAfterConnectionReturned() async {
        if case .loaded = state { await refreshLibraryInBackground() } else { await retry() }
    }

    /// Loads a tag/album/trash filter, showing the `.loading` animation while it fetches (so a route switch never
    /// flashes a black/stale grid). A newer switch mid-flight wins (the `filter == f` guards).
    private func loadFiltered(_ f: PhotoFilter) async {
        // If this route was loaded earlier this session, show it immediately and
        // refresh behind. Only the very first visit shows the loading animation.
        if let cached = filterCache.load(f, activeRoute: filter) {
            let items = Self.presentationItems(in: cached)
            allItems = items
            state = items.isEmpty ? .empty : .loaded(cached)
        } else {
            state = .loading
        }
        do {
            let sections = await normalizeOffMain(try await (library?.timeline(filter: f) ?? []), for: f).sections
            guard filter == f else { return }
            storeRoute(sections, for: f)
            let items = Self.presentationItems(in: sections)
            // Only swap the grid if the content actually changed - otherwise keep the instant view (and the
            // user's scroll position) untouched.
            if items != allItems {
                allItems = items
                state = items.isEmpty ? .empty : .loaded(sections)
                await startRouteCrawl(items)
            } else if case .loaded = state {
                // identical to what we already showed from cache - nothing to do
            } else {
                state = items.isEmpty ? .empty : .loaded(sections)  // first load, content equals stale allItems
            }
        } catch is CancellationError {
        } catch {
            guard filter == f else { return }
            // Keep the cached view on a refresh error; surface failure only if we have nothing to show.
            if case .loaded = state {} else { surfaceLoadFailure(LibraryLoadFailureMessage.message(for: error)) }
        }
    }

    #if DEBUG
        /// Replays first-load events through the production reducer, from `start` or from the current state, then
        /// mirrors a resulting failure into the grid state exactly like `loadAll` does. Isolates the non-retryable
        /// verdict, which no production producer emits yet, and drives the offline fixture account. Debug builds only.
        public func applyIsolatedInitialLoadEventsForTesting(
            _ events: [LibraryLoadEvent], from start: LibraryLoadState? = nil
        ) {
            if let start { initialLibraryLoadState = start }
            for event in events { applyInitialLoad(event) }
            if let failure = initialLibraryLoadState.failure {
                surfaceLoadFailure(failure.message)
            }
        }
        /// Runs after a trash or restore projection computed its result and before it writes it.
        @ObservationIgnored var afterProjectionComputedForTesting: (@MainActor () async -> Void)?

        /// The cached routes, which a trash projection must not overwrite with older content. Debug builds only.
        var filterCacheForTesting: TimelineFilterCache { filterCache }

        /// Shows `sections` as the current, drawn whole library, as after a completed first load, without a read. The
        /// offline fixture account of the app tests uses it. Debug builds only.
        public func installIsolatedWholeLibraryForTesting(_ sections: [TimelineSection]) {
            let projection = TimelineContentProjection(sections: sections)
            updateWholeLibraryAuthority(.authoritative)
            updateAllRouteSnapshot(projection)
            allItems = projection.snapshot.items
            state = allItems.isEmpty ? .empty : .loaded(projection.sections)
            applyInitialLoad(
                .authoritativeInventoryResolved(count: projection.snapshot.count, requiresNewFrame: true))
            applyInitialLoad(.firstContentReady)
            initialLoadCompleted = true
        }

        /// Sets the authority of the installed library, as a load that is not proven yet does. Debug builds only.
        public func setIsolatedWholeLibraryAuthorityForTesting(_ authority: SourceInventoryAuthority) {
            updateWholeLibraryAuthority(authority)
        }

        /// Starts the whole-library crawl for the installed library, as a completed first load does. Debug builds only.
        public func startIsolatedWholeLibraryCrawlForTesting() {
            scheduleThumbnailPrefetch(allItems)
        }
    #endif

    public func load() async {
        // Every way out of the first load that publishes no baseline (a failure, a cancellation, a route switch, a
        // route without a timeline, content that another route already published) leaves the empty seed. The
        // monitor's first probe then refreshes instead of silently adopting the server token.
        defer { if initialLibraryChangeToken == nil { initialLibraryChangeToken = "" } }
        guard filter.hasTimeline else { return }
        if let initialLoadTask {
            await waitForLaunchLoad(initialLoadTask)
            return
        }
        guard !initialLoadCompleted else { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadAll(force: false)
        }
        initialLoadTask = task
        await waitForLaunchLoad(task)
        initialLoadTask = nil
        initialLoadCompleted = true
    }

    /// Waits for the first load. The library counts as unconfirmed until the last waiting caller continues.
    private func waitForLaunchLoad(_ task: Task<Void, Never>) async {
        launchLoadWaiters += 1
        updateLaunchRefreshActivity()
        await task.value
        launchLoadWaiters -= 1
        updateLaunchRefreshActivity()
    }

    /// The first load runs, or All Photos shows the saved library and waits for its confirmation.
    var libraryAwaitsConfirmation: Bool {
        !launchRefreshRetired
            && (launchLoadWaiters > 0 || (wholeLibraryInventoryAuthority == .cached && filter == .all))
    }

    /// Clears `isRefreshingAtLaunch` at once when the library is confirmed, and sets it after the delay otherwise.
    private func updateLaunchRefreshActivity() {
        guard libraryAwaitsConfirmation else {
            launchRefreshActivityTask?.cancel()
            launchRefreshActivityTask = nil
            if isRefreshingAtLaunch { isRefreshingAtLaunch = false }
            return
        }
        guard !isRefreshingAtLaunch, launchRefreshActivityTask == nil else { return }
        let clock = refreshActivityClock
        launchRefreshActivityTask = Task { @MainActor [weak self] in
            do { try await clock.sleep(Self.launchRefreshActivityDelay) } catch { return }
            // The sleep can end just before a cancellation that a newer task follows; this task must not clear the
            // newer one. Every change of the state that ends it cancels this task, so the state still holds here.
            guard let self, !Task.isCancelled else { return }
            self.launchRefreshActivityTask = nil
            self.isRefreshingAtLaunch = true
        }
    }

    /// Cancels a running first load and a whole-library crawl start that has not reached the feed yet. A host that
    /// ends this model's runtime calls it, so a cancelled load publishes nothing and no late start restarts the crawl
    /// on the retired account's feed. The retired model no longer reports a launch refresh.
    public func cancelLoadAndCrawlStart() {
        initialLoadTask?.cancel()
        prefetchStartTask?.cancel()
        retireLaunchRefreshActivity()
    }

    /// Ends the launch refresh line for good. A library that is shown without being confirmed, because its listing is
    /// not proven yet, ends it too: the person sees the library, and the proof goes on without the line.
    private func retireLaunchRefreshActivity() {
        launchRefreshRetired = true
        updateLaunchRefreshActivity()
    }

    /// The authority that a listing earns. A listing that is not proven yet is admitted like the saved library: it
    /// authorizes reads and no deletion of thumbnails, search entries or saved places.
    private func authority(of listing: TimelineLoadSnapshot) -> SourceInventoryAuthority {
        listing.isProven ? .authoritative : .cached
    }

    /// Whether a listing that is not proven yet would lower a library that is confirmed already. Nothing is shown then,
    /// as when the history is lost in the middle of a session.
    private func lowersConfirmedLibrary(_ listing: TimelineLoadSnapshot) -> Bool {
        !listing.isProven && wholeLibraryInventoryAuthority == .authoritative
    }

    /// Waits until the whole-library crawl that this model started has reached the feed. Without such a start it
    /// returns at once. A host that shows crawl progress waits for this before it waits for the crawl's end.
    public func waitForWholeLibraryCrawlStart() async {
        await prefetchStartTask?.value
    }

    /// Called by the Metal host after it actually rendered every visible item for the active library revision.
    /// The pure Core reducer decides whether that frame is eligible to uncover the shell.
    public func markInitialContentReady() {
        applyInitialLoad(.firstContentReady)
    }

    /// A rejected source inventory cannot render a first thumbnail. Preserve an already displayed library.
    public func reportInitialContentFailure() {
        let message = L10n.string("error.load_library_title")
        applyInitialLoad(.contentLoadFailed(message: message))
        if initialLibraryLoadState.failure != nil { surfaceLoadFailure(message) }
    }

    /// Shows a caller-provided, already-resolved item set in the existing timeline grid without asking the
    /// backend for a server-side filter. Used by map cluster/member pins: the map owns which UIDs are grouped,
    /// while the grid, selection, export, trash, viewer, and thumbnail prefetch remain the normal timeline path.
    /// The album photo picker shows its candidates the same way, with the upload badges of photos still backing up.
    /// It passes `restartsPrefetch: false`, so the crawl that the window's routes started on the shared feed keeps
    /// running under the sheet; a route crawl (`startRouteCrawl`) would replace that crawl list. The picker's grid still
    /// loads the thumbnails that it shows.
    public func showTransientItems(
        _ items: [PhotoItem], sectionID: String, uploadBadges: PendingUploadBadges = .empty,
        restartsPrefetch: Bool = true
    ) async {
        filter = .map
        transientUploadBadges = uploadBadges
        let sections =
            items.isEmpty
            ? []
            : [TimelineSection(id: sectionID, date: items.first?.captureTime ?? .distantPast, title: "", items: items)]
        allItems = items
        state = items.isEmpty ? .empty : .loaded(sections)
        guard restartsPrefetch else { return }
        await startRouteCrawl(items)
    }

    /// Updates the upload badges of the items that `showTransientItems` shows, as their backups move on.
    public func updateTransientUploadBadges(_ uploadBadges: PendingUploadBadges) {
        guard filter == .map else { return }
        transientUploadBadges = uploadBadges
    }

    /// Resolves map UID lists against the last known whole-library snapshot. This keeps Map taps independent
    /// of the sidebar route that happened to be visible underneath the map.
    public func allLibraryItems(matching uids: Set<PhotoUID>) -> [PhotoItem] {
        guard allRouteSnapshot != nil else { return allItems.filter { uids.contains($0.uid) } }
        return wholeLibrarySnapshot.items(withUIDs: uids)
    }

    /// Resolves map-cluster identities in canonical timeline order without materializing every PhotoItem.
    public func allLibraryUIDs(matching uids: Set<PhotoUID>) -> [PhotoUID] {
        guard allRouteSnapshot != nil else {
            return allItems.lazy.filter { uids.contains($0.uid) }.map(\.uid)
        }
        return wholeLibrarySnapshot.orderedUIDs(including: uids)
    }

    public func allLibraryItem(matching uid: PhotoUID) -> PhotoItem? {
        guard allRouteSnapshot != nil else { return allItems.first { $0.uid == uid } }
        return wholeLibrarySnapshot.item(for: uid)
    }

    /// The canonical whole-library Proton timeline, for the pending presenter.
    public var wholeLibraryTimeline: TimelineSnapshot { wholeLibrarySnapshot }

    /// Viewer paging for Map taps should use the whole-library snapshot when available, not whichever filtered
    /// timeline happened to be underneath the Map overlay.
    public var wholeLibraryItemsForViewer: [PhotoItem] {
        allRouteSnapshot == nil ? allItems : wholeLibrarySnapshot.items
    }

    /// What All Photos shows, whichever route is shown: the Proton library with the photos that are still backing
    /// up. Empty until a whole-library snapshot exists, so pending photos never stand in for the library.
    public var wholeLibraryGridTimeline: TimelineSnapshot {
        // The snapshot itself is not observed; its revision lets a view that draws from it follow the library.
        _ = wholeLibraryContentRevision
        if wholeLibraryHasPendingPhotos { return pendingPresentation.snapshot }
        return allRouteSnapshot == nil ? TimelineSnapshot() : wholeLibrarySnapshot
    }
    public var wholeLibraryGridItems: [PhotoItem] { wholeLibraryGridTimeline.items }

    /// The whole library for location work, or nil until a whole-library load succeeded. Unlike
    /// `wholeLibraryItemsForViewer`, it never falls back to the open route or to a cached snapshot.
    public var wholeLibraryItemsForLocations: [PhotoItem]? {
        wholeLibraryLocationRevision == nil ? nil : wholeLibrarySnapshot.items
    }

    /// Loads the whole library for a surface such as the album picker. Returns nil once the whole library is known, or
    /// the typed failure. It waits for All Photos' own load (its first load, its retry or a switch to All Photos)
    /// while its listing runs, and concurrent callers share one listing. While All Photos is shown, its own retry loads
    /// the library, so its grid, first-load state and change baseline follow. Under another route, one listing settles
    /// the whole library and leaves that route's grid as it is; a newer whole-library publication overtakes it.
    @discardableResult
    public func loadWholeLibraryIfNeeded() async -> WholeLibraryLoadFailure? {
        if let initialLoadTask { await initialLoadTask.value }
        while runningWholeLibraryListings > 0 {
            await withCheckedContinuation { wholeLibraryListingWaiters.append($0) }
        }
        guard wholeLibraryInventoryAuthority != .authoritative else { return nil }
        if let wholeLibraryLoadTask { return await wholeLibraryLoadTask.value }
        let task = Task { @MainActor [weak self] () -> WholeLibraryLoadFailure? in
            guard let self else { return nil }
            if self.filter == .all {
                // One more retry when a trash, a restore or a newer source inventory overtook the listing; nothing
                // failed then.
                for _ in 0..<2 {
                    self.lastWholeLibraryListingFailure = nil
                    await self.retry()
                    if self.wholeLibraryInventoryAuthority == .authoritative { return nil }
                    if let failure = self.lastWholeLibraryListingFailure { return failure }
                }
                return nil
            }
            // One more listing when a cached publication or a trash overtook the first one without making the
            // library known.
            if let failure = await self.readWholeLibrary() { return failure }
            guard self.wholeLibraryInventoryAuthority != .authoritative else { return nil }
            return await self.readWholeLibrary()
        }
        wholeLibraryLoadTask = task
        let failure = await task.value
        wholeLibraryLoadTask = nil
        return failure
    }

    /// Counts the listing of All Photos' own load (its first load, its retry or a switch to All Photos), which settles
    /// the whole library even after a route switch, so `loadWholeLibraryIfNeeded` waits for it instead of reading
    /// again. A refresh is not counted: it drops its listing when the route switches.
    private func countingWholeLibraryListing<Result>(_ listing: () async throws -> Result) async rethrows -> Result {
        runningWholeLibraryListings += 1
        defer {
            runningWholeLibraryListings -= 1
            if runningWholeLibraryListings == 0 {
                let waiters = wholeLibraryListingWaiters
                wholeLibraryListingWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        return try await listing()
    }

    /// One whole-library listing that settles without touching the shown route, like a route switch during a load.
    private func readWholeLibrary() async -> WholeLibraryLoadFailure? {
        let publishedBeforeLoad = wholeLibraryPublication
        do {
            await repository.personAwaitsLibrary()
            let listing = try await repository.loadTimelineSnapshot()
            let projection = await normalizeOffMain(listing.sections, for: .all)
            guard publishedBeforeLoad == wholeLibraryPublication, !lowersConfirmedLibrary(listing) else { return nil }
            // The source inventory admits the listing first, as on every other path that settles the whole library.
            let admission = await admit(projection, as: authority(of: listing))
            guard publishedBeforeLoad == wholeLibraryPublication, admission != .superseded else { return nil }
            // The screen's title already says that the library did not load; the app has no sentence of its own here.
            guard admission == .accepted else { return .init(message: "", cause: .localState) }
            settleWholeLibrary(projection, listedSince: listing.listingStartedAt, authority: authority(of: listing))
            return nil
        } catch {
            return wholeLibraryFailure(for: error)
        }
    }

    private func wholeLibraryFailure(for error: any Error) -> WholeLibraryLoadFailure {
        .init(
            message: LibraryLoadFailureMessage.message(for: error),
            cause: repository.wholeLibraryLoadFailureCause(for: error))
    }

    /// Manual user-triggered reload of the currently visible library/filter. A person waits for it.
    @discardableResult
    public func refreshLibrary() async -> TimelineRefreshResult {
        await refreshCurrent(uploadedUID: nil, situation: .awaitedByPerson)
    }

    /// Reload for a remote library change or a backup upload. No person waits for it, so a failure stays silent.
    @discardableResult
    public func refreshLibraryInBackground(
        afterChangeFrom monitor: LibraryChangeMonitor? = nil,
        reconcileThumbnails: @MainActor ([PhotoUID]) -> Void = { _ in }
    ) async -> TimelineRefreshResult {
        let catchingUp = await monitor?.takeForegroundReturn() == true
        let clock = refreshActivityClock
        let minimumEnd = clock.now() + Self.minimumCatchUpActivity
        if catchingUp {
            hideCatchUpActivity?.cancel()
            isCatchingUp = true
        }
        let result = await refreshCurrent(uploadedUID: nil, situation: .background)
        if result.failureReason != .scopeAccessLost { reconcileThumbnails(result.addedUIDs) }
        if catchingUp {
            if clock.now() >= minimumEnd {
                isCatchingUp = false
            } else {
                hideCatchUpActivity = Task { @MainActor [weak self] in
                    try? await clock.sleepUntil(minimumEnd)
                    if !Task.isCancelled { self?.isCatchingUp = false }
                }
            }
        }
        return result
    }

    /// Reloads the current timeline after a manual upload and warms the new UID's thumbnail cache if known.
    /// A person waits for it.
    @discardableResult
    public func refreshAfterUpload(uploadedUID: PhotoUID?) async -> TimelineRefreshResult {
        let result = await refreshCurrent(uploadedUID: uploadedUID, situation: .awaitedByPerson)
        guard result.failureReason != .scopeAccessLost else { return result }
        if let uploadedUID {
            await feed.requestPriority(uploadedUID, priority: .visibleNow)
            _ = await feed.warmDecoded([uploadedUID], limit: 1)
        }
        return result
    }

    /// Commits a successful server-side trash mutation across the whole-library snapshot and every cached route.
    /// The O(library-size) transforms run off-main; the actor publishes only the completed projections.
    public func commitTrash(_ items: [PhotoItem]) async {
        await commitTrash(Set(items.map(\.uid)), knownItems: items)
    }

    /// Commits a trash that another feature already did on the server, such as the merge of duplicates. A photo that
    /// no listing has shown yet still stays hidden from every later listing; Recently Deleted gets the known ones.
    public func commitTrash(uids: Set<PhotoUID>) async {
        await commitTrash(uids, knownItems: allLibraryItems(matching: uids))
    }

    private func commitTrash(_ uids: Set<PhotoUID>, knownItems items: [PhotoItem]) async {
        guard !uids.isEmpty else { return }
        removals.trashed(uids)
        wholeLibraryMutationRevision &+= 1
        await afterEarlierCommits { [self] in await projectTrash(items, uids: uids) }
    }

    private func projectTrash(_ items: [PhotoItem], uids: Set<PhotoUID>) async {
        // Another write of the whole-library snapshot during the projection leaves it outdated, and so does a route
        // that a load, a refresh or an emptied trash stored meanwhile. It never overwrites either write: it runs again
        // on the newer state. A rerun needs another such write during its own computation, so it cannot repeat
        // without a new listing or person action each time.
        while true {
            let written = wholeLibraryWriteCount
            if await projectTrashOnce(items, uids: uids, whileWriteCountIs: written) { return }
        }
    }

    private func projectTrashOnce(
        _ items: [PhotoItem], uids: Set<PhotoUID>, whileWriteCountIs written: UInt64
    ) async
        -> Bool
    {
        let all = allRouteSnapshot
        let caches = filterCache
        let cachedRoutes = caches.routesByRecency
        let routeStores = routeStoreCount
        let activeFilter = filter
        let activeSections = currentSections
        let result = await Task.detached(priority: .userInitiated) {
            let all = all.map { TimelineContentProjection(sections: $0).removing(uids) }
            var updatedCaches: [PhotoFilter: [TimelineSection]] = [:]
            for route in cachedRoutes {
                let projection = TimelineContentProjection(sections: caches.snapshot(for: route) ?? [])
                updatedCaches[route] =
                    route == .trash
                    ? projection.inserting(items).sections
                    : projection.removing(uids).sections
            }
            let transient =
                activeFilter == .map
                ? TimelineContentProjection(sections: activeSections).removing(uids).sections
                : nil
            return (all, updatedCaches, transient)
        }.value
        #if DEBUG
            await afterProjectionComputedForTesting?()
        #endif
        guard written == wholeLibraryWriteCount, routeStores == routeStoreCount else { return false }

        var updatedCache = TimelineFilterCache(maximumEntries: filterCache.maximumEntries)
        for route in cachedRoutes {
            if let sections = result.1[route] {
                updatedCache.insert(sections, for: route, activeRoute: activeFilter)
            }
        }
        filterCache = updatedCache
        if let all = result.0 { updateWholeLibraryAfterCommit(all) }
        publishCurrentRoute(transientMapSections: result.2)
        return true
    }

    /// Commits a successful restore: remove from Trash, insert into All Photos, and invalidate filtered caches
    /// whose membership must be resolved by the backend (albums/tags may have changed while the item was trashed).
    public func commitRestore(_ items: [PhotoItem]) async {
        let uids = Set(items.map(\.uid))
        guard !uids.isEmpty else { return }
        removals.restored(uids)
        wholeLibraryMutationRevision &+= 1
        await afterEarlierCommits { [self] in await projectRestore(items, uids: uids) }
    }

    private func projectRestore(_ items: [PhotoItem], uids: Set<PhotoUID>) async {
        while true {
            let written = wholeLibraryWriteCount
            if await projectRestoreOnce(items, uids: uids, whileWriteCountIs: written) { return }
        }
    }

    private func projectRestoreOnce(
        _ items: [PhotoItem], uids: Set<PhotoUID>, whileWriteCountIs written: UInt64
    ) async
        -> Bool
    {
        let all = allRouteSnapshot
        let trash = filterCache.snapshot(for: .trash)
        let routeStores = routeStoreCount
        let result = await Task.detached(priority: .userInitiated) {
            let all = all.map { TimelineContentProjection(sections: $0).inserting(items) }
            let trash = trash.map { TimelineContentProjection(sections: $0).removing(uids).sections }
            return (all, trash)
        }.value
        #if DEBUG
            await afterProjectionComputedForTesting?()
        #endif
        guard written == wholeLibraryWriteCount, routeStores == routeStoreCount else { return false }

        filterCache.removeAll()
        if let trash = result.1 {
            filterCache.insert(trash, for: .trash, activeRoute: filter)
        }
        if let all = result.0 { updateWholeLibraryAfterCommit(all) }
        publishCurrentRoute()
        return true
    }

    /// A successful whole-library refresh is an authoritative listing. It settles a first load that failed or showed
    /// nothing, for example after an offline launch or a superseded first listing; a settled library only updates its
    /// count.
    private func settleFirstLoadAfterRefresh(count: Int, requiresNewFrame: Bool) {
        applyInitialLoad(.authoritativeInventoryResolved(count: count, requiresNewFrame: requiresNewFrame))
    }

    /// A trash or restore changes the known library count, so an emptied library shows its empty state.
    private func updateWholeLibraryAfterCommit(_ projection: TimelineContentProjection) {
        updateAllRouteSnapshot(projection)
        applyInitialLoad(.inventoryResolved(count: projection.snapshot.count, cached: false))
    }

    /// Runs `projection` after every earlier trash or restore projection. Each projection reads the snapshot that the
    /// one before it published, so an earlier change can never overwrite a later one.
    private func afterEarlierCommits(_ projection: @escaping @MainActor () async -> Void) async {
        let earlier = lastCommit
        let commit = Task { @MainActor in
            await earlier?.value
            await projection()
        }
        lastCommit = commit
        await commit.value
    }

    /// Commits a successful empty-trash request against the Trash route even if the user switched routes while
    /// the network request was in flight.
    public func commitEmptyTrash(_ uids: Set<PhotoUID>) {
        guard !uids.isEmpty else { return }
        removals.trashEmptied(uids)
        storeRoute([], for: .trash)
        if filter == .trash { publish([]) }
    }

    private func loadAll(force: Bool) async {
        if !force, case .loaded = state { return }  // load once
        initialLoadFailureReason = nil
        var cacheValidation = TimelineCacheValidation.refreshRequired(monitorBaseline: nil)
        var hadInventoryBaseline = allRouteSnapshot != nil

        // Show the in-memory `.all` snapshot when available. The first visit or a relaunch uses the
        // on-disk cache. `applyAllContent` reassigns state only when the content differs.
        if let snapshot = allRouteSnapshot {
            noteRefresh("snapshotHit")
            await displayAllContent(snapshot)
        } else {
            let publishedBeforeCacheRead = wholeLibraryPublication
            let cached = await repository.cachedTimelineSnapshot()
            // A sidebar switch may complete while this fetch is suspended. Do not publish `.all` content
            // after the active route changes. Re-check the route after each suspension point.
            guard filter == .all else { return }
            if let cached {
                hadInventoryBaseline = true
                let projection = await normalizeOffMain(cached.sections, for: .all)
                // A newer publication must not be replaced by the saved library, and never lowered to `.cached`.
                guard !Task.isCancelled, filter == .all, publishedBeforeCacheRead == wholeLibraryPublication else {
                    return
                }
                let admission = await admit(projection, as: .cached)
                guard !Task.isCancelled, filter == .all, publishedBeforeCacheRead == wholeLibraryPublication else {
                    return
                }
                if admission == .rejected {
                    reportInitialContentFailure()
                    return
                }
                // A superseded saved library shows nothing; the current listing below replaces it.
                if admission == .accepted {
                    updateWholeLibraryAuthority(.cached)
                    applyInitialLoad(.inventoryResolved(count: projection.snapshot.count, cached: true))
                    await applyAllContent(projection)
                }
                if !force, admission == .accepted {
                    let shownRevisions = shownTimelineRevisions
                    let shownItems = allItems
                    let shownWholeLibrary = wholeLibrarySnapshot
                    let publishedAfterCache = wholeLibraryPublication
                    let validation = await TimelineCacheValidationPolicy.validateForPublication(
                        snapshot: cached,
                        repository: repository
                    )
                    // The comparisons with the shown content run off the main actor with the projection.
                    var currentRefresh: RouteRefresh?
                    if let current = validation.snapshot {
                        currentRefresh = await prepareRefreshOffMain(
                            current.sections, for: .all, shownItems: shownItems, shownWholeLibrary: shownWholeLibrary,
                            reusing: projection)
                    }
                    let currentProjection = currentRefresh?.projection
                    cacheValidation = validation.validation
                    guard !Task.isCancelled else { return }
                    guard filter == .all else {
                        // A route switch during the check. A saved library that the check proved current is the whole
                        // library for location work; it does not replace the grid of the route that is shown.
                        if case .validated = cacheValidation, let currentProjection,
                            publishedAfterCache == wholeLibraryPublication
                        {
                            settleWholeLibrary(currentProjection)
                        }
                        return
                    }
                    guard shownRevisions == shownTimelineRevisions, publishedAfterCache == wholeLibraryPublication
                    else {
                        return
                    }
                    if case .terminalFailure = cacheValidation {
                        initialLoadFailureReason = .scopeAccessLost
                        return
                    }
                    if case .validated(let token) = cacheValidation, let currentProjection {
                        guard
                            let admission = await admitValidated(
                                currentProjection, whilePublicationIs: publishedAfterCache)
                        else { return }
                        if admission == .rejected {
                            reportInitialContentFailure()
                            return
                        }
                        // A superseded check publishes nothing and falls through to the current listing below.
                        if admission == .accepted {
                            // The off-main comparisons hold while nothing else published since the check started.
                            let comparison = shownRevisions == shownTimelineRevisions ? currentRefresh : nil
                            let requiresNewFrame =
                                comparison?.wholeLibraryChange?.identitiesChanged
                                ?? (currentProjection.uids != wholeLibraryUIDs)
                            updateWholeLibraryAuthority(.authoritative)
                            applyInitialLoad(
                                .authoritativeInventoryResolved(
                                    count: currentProjection.snapshot.count,
                                    requiresNewFrame: requiresNewFrame
                                ))
                            await applyAllContent(currentProjection, comparison: comparison)
                            initialLibraryChangeToken = token
                            if let volume = cached.probeVolumeID {
                                await validation.snapshot?.didAccept?(volume, token)
                            }
                            return
                        }
                    }
                }
            } else if case .loaded = state {
            } else {
                state = .loading
            }
        }

        let publishedBeforeLoad = wholeLibraryPublication
        provisionalDemand?.end()
        provisionalGeneration &+= 1
        let progressGeneration = provisionalGeneration
        let access = hadInventoryBaseline ? nil : await feed.beginProvisionalThumbnailAccess()
        let listingStart = ContinuousClock.now
        await countingWholeLibraryListing {
            await loadInitialInventorySnapshot(
                hadInventoryBaseline: hadInventoryBaseline, progressGeneration: progressGeneration,
                publishedBeforeLoad: publishedBeforeLoad, thumbnailAccess: access)
        }
        let milliseconds = Int(((ContinuousClock.now - listingStart) / .milliseconds(1)).rounded())
        supportSources?.publishLibraryListing { $0.launchListingMs = milliseconds }
        clearProvisionalTimeline(generation: progressGeneration)
        if let access { await feed.endProvisionalThumbnailAccess(access) }
    }

    /// A listing that a newer publication or a newer source inventory overtook shows nothing; the support report counts
    /// it unless its task was cancelled.
    private func noteListingSuperseded() {
        if !Task.isCancelled { noteListingOutcome(.superseded) }
    }

    private func noteListingOutcome(_ outcome: LibrarySyncSupportSnapshot.ListingOutcome) {
        supportSources?.publishLibraryListing { $0.lastListingOutcome = outcome }
    }

    private func loadInitialInventorySnapshot(
        hadInventoryBaseline: Bool, progressGeneration: UInt64, publishedBeforeLoad: [UInt64],
        thumbnailAccess: UUID?
    ) async {
        do {
            await repository.personAwaitsLibrary()
            let refreshed: TimelineLoadSnapshot
            if hadInventoryBaseline {
                refreshed = try await repository.loadTimelineSnapshot()
            } else {
                let demand = ProvisionalTimelineDemand()
                if filter == .all, progressGeneration == provisionalGeneration {
                    provisionalDemand = demand
                } else {
                    demand.end()
                }
                defer {
                    demand.end()
                    if provisionalDemand === demand { provisionalDemand = nil }
                }
                refreshed = try await repository.loadTimelineSnapshot(demand: demand) { [weak self] page in
                    await self?.applyProvisionalTimeline(
                        page, generation: progressGeneration, publishedBeforeLoad: publishedBeforeLoad,
                        thumbnailAccess: thumbnailAccess)
                }
            }
            let projection = await normalizeOffMain(refreshed.sections, for: .all)
            // A cancellation or a newer publication of the whole library during the read supersedes this older listing.
            // Another route's grid does not: it leaves the whole library unchanged.
            guard !Task.isCancelled, publishedBeforeLoad == wholeLibraryPublication, !lowersConfirmedLibrary(refreshed)
            else {
                noteListingSuperseded()
                return
            }
            let admission = await admit(projection, as: authority(of: refreshed))
            guard !Task.isCancelled, publishedBeforeLoad == wholeLibraryPublication, admission != .superseded else {
                noteListingSuperseded()
                return
            }
            guard admission == .accepted else {
                noteListingOutcome(.refused)
                if filter == .all {
                    lastWholeLibraryListingFailure = .init(message: "", cause: .localState)
                    reportInitialContentFailure()
                }
                return
            }
            guard filter == .all else {
                // A route switch during the read: the listing is the whole library, but the grid keeps its route.
                settleWholeLibrary(
                    projection, listedSince: refreshed.listingStartedAt, authority: authority(of: refreshed))
                noteListingOutcome(.published)
                return
            }
            initialAuthoritativeAddedUIDs =
                hadInventoryBaseline
                ? LibraryInventoryDelta.addedUIDs(previous: wholeLibraryUIDs, current: projection.uids)
                : []
            let requiresNewFrame = projection.uids != wholeLibraryUIDs
            updateWholeLibraryAuthority(authority(of: refreshed))
            if !refreshed.isProven { retireLaunchRefreshActivity() }
            applyInitialLoad(
                .authoritativeInventoryResolved(
                    count: projection.snapshot.count,
                    requiresNewFrame: requiresNewFrame
                ))
            // Only swap the grid if the library actually changed - otherwise keep the shown view (and the
            // user's scroll position) untouched.
            await applyAllContent(projection, listedSince: refreshed.listingStartedAt)
            initialLibraryChangeToken = refreshed.monitorBaseline(afterPublishing: true)
            noteListingOutcome(.published)
        } catch {
            // A cancelled owner cannot publish. A backend cancellation of an active read is a load failure.
            guard !Task.isCancelled, filter == .all else { return }
            noteListingOutcome(.failed)
            initialLoadFailureReason = TimelineRefreshFailurePolicy.reason(for: error)
            lastWholeLibraryListingFailure = wholeLibraryFailure(for: error)
            applyInitialLoad(.failed(message: LibraryLoadFailureMessage.message(for: error), retryable: true))
            // Keep showing the cached timeline on a refresh error; surface failure only if we have
            // nothing to show. The reducer's verdict - not this site - decides the Retry affordance.
            if case .loaded = state {} else { surfaceLoadFailure(LibraryLoadFailureMessage.message(for: error)) }
        }
    }

    private func applyProvisionalTimeline(
        _ page: ProvisionalTimelineSnapshot, generation: UInt64, publishedBeforeLoad: [UInt64], thumbnailAccess: UUID?
    ) async {
        guard !Task.isCancelled, filter == .all, allRouteSnapshot == nil,
            generation == provisionalGeneration, publishedBeforeLoad == wholeLibraryPublication
        else { return }
        let projection = await normalizeOffMain(page.sections, for: .all)
        guard !Task.isCancelled, filter == .all, allRouteSnapshot == nil,
            generation == provisionalGeneration, publishedBeforeLoad == wholeLibraryPublication
        else { return }
        if projection.snapshot.items.isEmpty {
            // A listing that filtered out everything retracts a shown provisional preview: display, frame
            // state and thumbnail access together. Before anything was shown, an empty page changes nothing.
            guard provisionalProjection != nil else { return }
            if let thumbnailAccess {
                await feed.updateProvisionalThumbnailAccess([], using: thumbnailAccess)
                guard !Task.isCancelled, filter == .all, allRouteSnapshot == nil,
                    generation == provisionalGeneration, publishedBeforeLoad == wholeLibraryPublication
                else { return }
            }
            provisionalProjection = nil
            provisionalRevision &+= 1
            if case .provisionalContent = initialLibraryLoadState {
                applyInitialLoad(.reset)
            }
            return
        }
        if let thumbnailAccess {
            await feed.updateProvisionalThumbnailAccess(projection.uids, using: thumbnailAccess)
            guard !Task.isCancelled, filter == .all, allRouteSnapshot == nil,
                generation == provisionalGeneration, publishedBeforeLoad == wholeLibraryPublication
            else { return }
        }
        provisionalProjection = projection
        provisionalRevision &+= 1
        applyInitialLoad(.provisionalInventoryResolved(count: projection.snapshot.count))
    }

    private func clearProvisionalTimeline(generation: UInt64) {
        guard generation == provisionalGeneration else { return }
        provisionalProjection = nil
        if Task.isCancelled, case .provisionalContent = initialLibraryLoadState { applyInitialLoad(.reset) }
    }

    private func applyInitialLoad(_ event: LibraryLoadEvent) {
        initialLibraryLoadState = LibraryLoadPolicy.reduce(initialLibraryLoadState, event)
    }

    /// Asks the host's source inventory to admit a whole-library listing (`WholeLibraryAdmitter`). Without an
    /// admitter every listing is admitted.
    private func admit(
        _ projection: TimelineContentProjection, as authority: SourceInventoryAuthority
    ) async -> WholeLibraryAdmission {
        guard let admitWholeLibrary else { return .accepted }
        return await admitWholeLibrary(projection.snapshot.items, authority)
    }

    /// Admits a listing that the cache check proved current. Nil means that a newer publication or a cancellation
    /// overtook the admission; nothing is published then.
    private func admitValidated(
        _ projection: TimelineContentProjection, whilePublicationIs publication: [UInt64]
    ) async -> WholeLibraryAdmission? {
        let admission = await admit(projection, as: .authoritative)
        guard !Task.isCancelled, filter == .all, publication == wholeLibraryPublication else { return nil }
        return admission
    }

    /// Mirrors a failure into the grid state, carrying the first-load reducer's `retryable` verdict so the
    /// shell's Retry affordance follows the recorded flag. A failure the reducer never classified (a
    /// filtered route, a background refresh) stays retryable, as every unclassified failure must.
    private func surfaceLoadFailure(_ message: String) {
        state = .failed(message, retryable: initialLibraryLoadState.failure?.retryable ?? true)
    }

    /// Show `.all` content when the flattened item sequence differs from the displayed sequence, and start the
    /// whole-library crawl when none is current. The `.loaded`/`.empty` guard lets the first empty load leave `.loading`.
    private func applyAllContent(
        _ projection: TimelineContentProjection, comparison: RouteRefresh? = nil, listedSince: Date? = nil
    ) async {
        updateAllRouteSnapshot(projection, change: comparison?.wholeLibraryChange, listedSince: listedSince)
        await displayAllContent(projection.sections, unchanged: comparison?.unchanged)
    }

    /// Makes a current whole-library result the whole library for location work, the viewer and the Map while another
    /// route is shown. The grid keeps that route; returning to All Photos shows the snapshot.
    private func settleWholeLibrary(
        _ projection: TimelineContentProjection, listedSince: Date? = nil,
        authority: SourceInventoryAuthority = .authoritative
    ) {
        updateWholeLibraryAuthority(authority)
        updateAllRouteSnapshot(projection, listedSince: listedSince)
        if authority == .cached { retireLaunchRefreshActivity() }
    }

    /// Re-publishes already retained `.all` sections without rebuilding their canonical snapshot/index.
    private func displayAllContent(_ sections: [TimelineSection], unchanged: Bool? = nil) async {
        let settled: Bool
        switch state {
        case .loaded, .empty: settled = true
        default: settled = false
        }
        if settled, unchanged ?? Self.timelineContentUnchanged(sections, vs: allItems) {
            noteRefresh("unchangedSkip")
            return
        }
        let items = Self.presentationItems(in: sections)
        allItems = items
        state = items.isEmpty ? .empty : .loaded(sections)
        noteRefresh("applied")
        scheduleThumbnailPrefetch(items)
    }

    /// Starts the whole-library crawl unless one is current. An empty library does not use up the start.
    private func scheduleThumbnailPrefetch(_ items: [PhotoItem]) {
        guard !items.isEmpty, !wholeLibraryCrawlIsCurrent else { return }
        wholeLibraryCrawlIsCurrent = true
        prefetchStartTask?.cancel()
        let feed = self.feed
        prefetchStartTask = Task {
            let uids = await Task.detached(priority: .utility) {
                ThumbnailCrawlOrder.newestToOldestFromChronological(items)
            }.value
            guard !Task.isCancelled else { return }
            await feed.startPrefetch(uids)
        }
    }

    /// Crawls the photos of another route. This replaces the crawl list, so All Photos starts the whole-library crawl
    /// again later. A whole-library start that is still being prepared is cancelled; it would replace this route crawl.
    private func startRouteCrawl(_ items: [PhotoItem]) async {
        wholeLibraryCrawlIsCurrent = false
        prefetchStartTask?.cancel()
        await feed.startPrefetch(ThumbnailCrawlOrder.newestToOldest(items))
    }

    private func refreshCurrent(uploadedUID: PhotoUID?, situation: FailureSituation) async -> TimelineRefreshResult {
        let start = ContinuousClock.now
        let before = allItems.count
        let previousWholeLibraryUIDs = wholeLibraryUIDs
        let f = filter  // the route this refresh is for
        let shownItems = allItems
        let shownWholeLibrary = f == .all ? wholeLibrarySnapshot : nil
        let shownRevisions = shownTimelineRevisions
        let publishedBeforeRefresh = wholeLibraryPublication
        let superseded = { (message: String) -> TimelineRefreshResult in
            TimelineRefreshResult(
                uploadedUID: uploadedUID, foundItem: nil,
                timelineCountBefore: before, timelineCountAfter: self.allItems.count,
                filterDescription: Self.describe(f), elapsedMs: self.elapsedMilliseconds(since: start),
                errorMessage: message,
                failureReason: .superseded
            )
        }
        do {
            if f == .all, situation == .awaitedByPerson { await repository.personAwaitsLibrary() }
            let loaded = try await freshSnapshot(for: f)
            let refresh = await prepareRefreshOffMain(
                loaded.sections, for: f, shownItems: shownItems,
                shownWholeLibrary: shownWholeLibrary)
            try Task.checkCancellation()
            let projection = refresh.projection
            let sections = projection.sections
            guard filter == f else {  // a sidebar switch landed mid-refresh - don't clobber the new route
                return superseded("superseded by route switch")
            }
            // A trash, restore or other publication of the whole library during the read overtakes this listing. It
            // replaces neither the grid nor the snapshot. The monitor reads again: this result acknowledges no revision.
            if f == .all, publishedBeforeRefresh != wholeLibraryPublication {
                return superseded("superseded by a newer library change")
            }
            if f == .all {
                guard !lowersConfirmedLibrary(loaded) else {
                    return superseded("a listing that is not proven yet does not replace a confirmed library")
                }
                let admission = await admit(projection, as: authority(of: loaded))
                try Task.checkCancellation()
                guard filter == f, publishedBeforeRefresh == wholeLibraryPublication, admission != .superseded else {
                    return superseded("superseded by a newer library change or source inventory")
                }
                // A refused listing fails this refresh like any other read error; nothing is published.
                guard admission == .accepted else { throw WholeLibraryAdmissionRefusal() }
            }
            // The off-main comparisons hold while nothing else published since this refresh started.
            let comparison = shownRevisions == shownTimelineRevisions ? refresh : nil
            // Equal content keeps the rows and an already loaded/empty grid stable, preserving scroll and selection.
            // A whole-library refresh still settles authority and recovers a loading/failed grid below.
            // The found-item lookup runs against the current list.
            if comparison?.unchanged ?? Self.timelineContentUnchanged(sections, vs: allItems) {
                if f == .all {
                    updateWholeLibraryAuthority(authority(of: loaded))
                    if !loaded.isProven { retireLaunchRefreshActivity() }
                    updateAllRouteSnapshot(
                        projection, change: comparison?.wholeLibraryChange, listedSince: loaded.listingStartedAt)
                    // A content failure can cover unchanged empty or non-empty rows; restore the authoritative grid.
                    switch state {
                    case .loaded, .empty: break
                    case .loading, .failed:
                        state = projection.snapshot.items.isEmpty ? .empty : .loaded(sections)
                    }
                    settleFirstLoadAfterRefresh(count: projection.snapshot.count, requiresNewFrame: false)
                }
                noteRefresh("unchangedSkip")
                let foundItem = uploadedUID.flatMap { uid in allItems.first { $0.uid == uid } }
                return TimelineRefreshResult(
                    uploadedUID: uploadedUID,
                    foundItem: foundItem,
                    timelineCountBefore: before,
                    timelineCountAfter: allItems.count,
                    filterDescription: Self.describe(filter),
                    elapsedMs: elapsedMilliseconds(since: start),
                    publishedLibraryChangeToken: loaded.validationToken,
                    coversWholeLibrary: f == .all, proven: loaded.isProven,
                    contentUnchanged: true
                )
            }
            let items = Self.presentationItems(in: sections)
            let wholeLibraryChange = comparison?.wholeLibraryChange
            let addedUIDs =
                f == .all
                ? wholeLibraryChange?.addedUIDs
                    ?? LibraryInventoryDelta.addedUIDs(previous: previousWholeLibraryUIDs, current: projection.uids)
                : []
            // Compared before the snapshot below replaces `wholeLibraryUIDs`; only All Photos uses it.
            let identitiesChanged =
                f == .all && (wholeLibraryChange?.identitiesChanged ?? (projection.uids != wholeLibraryUIDs))
            allItems = items
            state = items.isEmpty ? .empty : .loaded(sections)
            if f == .all {
                updateWholeLibraryAuthority(authority(of: loaded))
                if !loaded.isProven { retireLaunchRefreshActivity() }
                updateAllRouteSnapshot(projection, change: wholeLibraryChange, listedSince: loaded.listingStartedAt)
                settleFirstLoadAfterRefresh(count: projection.snapshot.count, requiresNewFrame: identitiesChanged)
            } else {
                storeRoute(sections, for: f)
            }  // keep the route's instant-revisit view fresh
            noteRefresh("applied")
            if f != .all {
                await startRouteCrawl(items)
            } else if identitiesChanged {
                scheduleThumbnailPrefetch(items)
            }
            let foundItem = uploadedUID.flatMap { uid in items.first { $0.uid == uid } }
            return TimelineRefreshResult(
                uploadedUID: uploadedUID,
                foundItem: foundItem,
                timelineCountBefore: before,
                timelineCountAfter: items.count,
                filterDescription: Self.describe(filter),
                elapsedMs: elapsedMilliseconds(since: start),
                addedUIDs: addedUIDs,
                publishedLibraryChangeToken: loaded.validationToken,
                coversWholeLibrary: f == .all, proven: loaded.isProven
            )
        } catch is CancellationError {
            return TimelineRefreshResult(
                uploadedUID: uploadedUID,
                foundItem: nil,
                timelineCountBefore: before,
                timelineCountAfter: allItems.count,
                filterDescription: Self.describe(filter),
                elapsedMs: elapsedMilliseconds(since: start),
                errorMessage: "cancelled",
                failureReason: .cancelled
            )
        } catch {
            // The caller names who waits: a background refresh leaves the grid as it is and the next refresh tries
            // again; a refresh that a person started shows its failure while nothing is loaded.
            let verdict = TimelineRefreshFailurePolicy.verdict(for: error, situation: situation)
            if verdict.presentation == .alert {
                if case .loaded = state {} else { surfaceLoadFailure(LibraryLoadFailureMessage.message(for: error)) }
            }
            return TimelineRefreshResult(
                uploadedUID: uploadedUID,
                foundItem: nil,
                timelineCountBefore: before,
                timelineCountAfter: allItems.count,
                filterDescription: Self.describe(filter),
                elapsedMs: elapsedMilliseconds(since: start),
                errorMessage: error.localizedDescription,
                failureReason: verdict.reason
            )
        }
    }

    private func freshSnapshot(for route: PhotoFilter) async throws -> TimelineLoadSnapshot {
        switch route {
        case .all:
            return try await repository.loadTimelineSnapshot()
        default:
            let sections = try await library?.timeline(filter: route) ?? []
            // A filtered projection cannot certify a whole-library revision.
            return TimelineLoadSnapshot(sections: sections, validationToken: nil)
        }
    }

    private func normalizeOffMain(
        _ sections: [TimelineSection], for route: PhotoFilter
    ) async -> TimelineContentProjection {
        let hidden = removals.hidden(on: route)
        return await Task.detached(priority: .userInitiated) {
            TimelineContentProjection(sections: sections).removing(hidden)
        }.value
    }

    public var currentSections: [TimelineSection] {
        if case .loaded(let sections) = state { return sections }
        return []
    }

    private func publishCurrentRoute(transientMapSections: [TimelineSection]? = nil) {
        switch filter {
        case .all:
            if let allRouteSnapshot { publish(allRouteSnapshot) }
        case .map:
            if let transientMapSections { publish(transientMapSections) }
        default:
            if let cached = filterCache.load(filter, activeRoute: filter) { publish(cached) }
        }
    }

    private func publish(_ sections: [TimelineSection]) {
        let items = Self.presentationItems(in: sections)
        allItems = items
        state = items.isEmpty ? .empty : .loaded(sections)
    }

    private static func presentationItems(in sections: [TimelineSection]) -> [PhotoItem] {
        sections.count == 1 ? sections[0].items : sections.flatMap(\.items)
    }

    /// The source inventory refused a refreshed whole-library listing.
    private struct WholeLibraryAdmissionRefusal: Error {}

    private nonisolated static func describe(_ filter: PhotoFilter) -> String {
        switch filter {
        case .all: return "all"
        case .tag(let tag): return "tag:\(tag.title)"
        case .albums: return "albums"
        case .sharedAlbums: return "shared-albums"
        case .album(let id, let title): return "album:\(title):\(id)"
        case .sharedAlbum(let volumeID, let nodeID, let title): return "shared-album:\(title):\(volumeID)~\(nodeID)"
        case .smartCollection(let id): return "smart-collection:\(id.rawValue)"
        case .trash: return "trash"
        case .map: return "map"
        case .duplicates: return "duplicates"
        case .people: return "people"
        case .person: return "person"
        }
    }

    private nonisolated func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: ContinuousClock.now)
        let components = elapsed.components
        return Double(components.seconds) * 1000 + Double(components.attoseconds) / 1_000_000_000_000_000
    }
}
