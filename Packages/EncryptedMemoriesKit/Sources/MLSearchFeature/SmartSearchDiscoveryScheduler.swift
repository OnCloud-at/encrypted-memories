import Foundation
import MLSearchCore
import Observation
import PhotosCore
import TimelineCore

/// Account-owned, event-driven suggestion refresh. Visible searches and foreground media always take priority.
@MainActor @Observable
public final class SmartSearchDiscoveryScheduler {
    public private(set) var discovery: SmartSearchDiscoveryModel
    public private(set) var isRefreshing = false
    @ObservationIgnored private let selectionOwner = UUID()
    private var selectionInputRevision = 0

    public struct SavedSelection: Equatable, Sendable {
        fileprivate let row: TimelineSearchSuggestion
        fileprivate let owner: UUID
        fileprivate let generation: UInt64
        fileprivate let searchState: String
    }

    public struct SavedSelectionRequest: Equatable, Sendable {
        fileprivate let selection: SavedSelection
        fileprivate let text: String
        fileprivate let content: SmartSearchContentIdentity
        fileprivate let searchState: String
        fileprivate let scope: MLSearchScope
        fileprivate let inputRevision: Int
        fileprivate let discovery: ObjectIdentifier
        fileprivate let settledGeneration: Int
        fileprivate let isCurrent: Bool
    }

    private struct SelectionInputs: Equatable, Sendable {
        let content: SmartSearchContentIdentity
        let searchState: String
        let visualEvidenceKey: String
        let visualSearchAvailable: Bool
        let canCompute: Bool
        let inventoryAuthority: SourceInventoryAuthority
        let inventoryAuthorityRevision: UInt64
        let canProveAbsence: Bool
    }

    private struct Input: Sendable {
        let sections: [TimelineSection]
        let revision: UInt64
        let favorites: Set<PhotoUID>
        let coordinates: [PhotoCoordinate]
        let locationEvidence: PhotoPlaceEvidence?
        let controller: MLSmartSearchController?
        let snapshot: MLSmartSearchSnapshot?
        let key: String
        let contentKey: String
        let visualKey: String
        let cacheKey: String
        let libraryIsSettled: Bool
        let selectionInputs: SelectionInputs
        let cacheContentIsSettled: Bool
        /// The local library is known and its account scope is open, so saved rows can be checked against it.
        let firstPaintIsSettled: Bool
        let indexedAssetCount: @Sendable () async -> Int
        let searchEvidence: (@Sendable () async throws -> MLSearchBatchResults)?
        let cacheAccess: (@Sendable () async -> MLSearchSuggestionCacheAccess?)?
        let firstPaintAccess: (@Sendable (_ readsRecord: Bool) async -> MLSearchFirstPaintAccess?)?

        /// A metadata-only pass must not consume the later full-curation wakeup.
        var generationKey: String {
            snapshot?.permitsAutomaticSuggestionGeneration == false ? contentKey + "|metadata" : contentKey
        }
    }

    @ObservationIgnored private let runtimeState: LibraryRuntimeState
    @ObservationIgnored private let debounce: Duration
    /// The wait before each retry of a failed refresh or suggestion save. Its count is the evidence retry budget; the
    /// save budget stays four attempts.
    @ObservationIgnored private let retryDelays: [Duration]
    @ObservationIgnored private let placeName: SmartSearchDiscoveryModel.PlaceNameResolver
    @ObservationIgnored private let libraryRows: SmartSearchLibraryRowsCache
    @ObservationIgnored private var input: Input?
    @ObservationIgnored private var completedKey: String?
    @ObservationIgnored private var failedKey: String?
    /// Retired place evidence needs a publication event, not another metadata pass.
    @ObservationIgnored private var waitingForPlaceKey: String?
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var observer: Task<Void, Never>?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var eligible = false
    @ObservationIgnored private var evidenceKey: String?
    @ObservationIgnored private var evidence: MLSearchBatchResults?
    @ObservationIgnored private var cacheTask: Task<Void, Never>?
    @ObservationIgnored private var cacheCompletion: WorkCompletion?
    @ObservationIgnored private var refreshCompletion: WorkCompletion?
    @ObservationIgnored private var cacheGeneration: UInt64 = 0
    @ObservationIgnored private var preparedCacheKey: String?
    @ObservationIgnored private var cacheAccess: MLSearchSuggestionCacheAccess?
    @ObservationIgnored private var contentFingerprint: Data?
    /// Computed together with `contentFingerprint`, so a save does not read every photo again.
    @ObservationIgnored private var assetFingerprint: Data?
    @ObservationIgnored private var pendingPersistenceKey: String?
    @ObservationIgnored private var failedPersistenceKey: String?
    @ObservationIgnored private var persistenceWriteFailures = 0
    @ObservationIgnored private var firstPaintTask: Task<Void, Never>?
    @ObservationIgnored private var firstPaintSaveTask: Task<Void, Never>?
    /// The search state whose saved rows were read and judged, so a later input does not read the file again.
    @ObservationIgnored private var firstPaintJudgedKey: String?
    /// The lease of the saved rows on screen. They leave when it ends.
    @ObservationIgnored private var firstPaintLease: MLSearchFirstPaintAccess?
    @ObservationIgnored private var firstPaintCheckTask: Task<Void, Never>?
    /// The write lease that a computation took when it started. It refuses the write when the search state changed
    /// since, so rows that an earlier model revision computed never get saved under a later one.
    @ObservationIgnored private var firstPaintWriteLease: MLSearchFirstPaintAccess?
    /// The content whose restored rows were written to the first-paint record, once.
    @ObservationIgnored private var firstPaintWrittenContentKey: String?
    @ObservationIgnored private var previewWarmer: SmartSearchDiscoveryModel.PreviewWarmer?
    /// How long a publish waits for the previews to decode. The grid goes first; rows are never held longer.
    @ObservationIgnored private let previewWarmTimeout: Duration

    #if DEBUG
        private(set) var curationRunCount = 0
        private(set) var metadataPassCount = 0
        private(set) var placeClusteringCount = 0
        func waitForRefreshForTesting() async { await task?.value }
        /// The saved-row reads and writes since the last wait, also after a reset dropped them.
        @ObservationIgnored private var firstPaintTasksForTesting: [Task<Void, Never>] = []
        @ObservationIgnored var foregroundRowsWillStoreForTesting: (() async -> Void)?
        @ObservationIgnored var previewWarmNowForTesting: (@Sendable () -> Duration)?
        @ObservationIgnored var waitForPreviewWarmTimeoutForTesting: (@Sendable (Duration) async -> Void)?

        func waitForFirstPaintForTesting() async {
            while !firstPaintTasksForTesting.isEmpty {
                let tasks = firstPaintTasksForTesting
                firstPaintTasksForTesting = []
                for task in tasks { await task.value }
            }
        }
        var cachedEvidenceAssetCount: Int { evidence?.scannedUIDs.count ?? 0 }
        var libraryRowBuildCount: Int { libraryRows.buildCount }
    #endif

    /// Join work started by a cache restore, including any refresh it schedules.
    func settleForTesting() async {
        while true {
            let running = [cacheTask, task, firstPaintTask, firstPaintCheckTask].compactMap { $0 }
            if running.isEmpty { break }
            for task in running { await task.value }
        }
        #if DEBUG
            // Debug also tracks saved-row work whose handle was dropped by a reset.
            await waitForFirstPaintForTesting()
            if cacheTask != nil || task != nil || firstPaintTask != nil || firstPaintCheckTask != nil {
                await settleForTesting()
            }
        #endif
    }

    public init(
        runtimeState: LibraryRuntimeState = .shared,
        debounce: Duration = .milliseconds(250),
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4)],
        previewWarmTimeout: Duration = .milliseconds(300),
        placeName: @escaping SmartSearchDiscoveryModel.PlaceNameResolver
    ) {
        precondition(!retryDelays.isEmpty, "a failed suggestion save needs at least one retry delay")
        self.runtimeState = runtimeState
        self.debounce = debounce
        self.retryDelays = retryDelays
        self.previewWarmTimeout = previewWarmTimeout
        self.placeName = placeName
        let libraryRows = SmartSearchLibraryRowsCache()
        self.libraryRows = libraryRows
        discovery = SmartSearchDiscoveryModel(
            refreshPolicy: .background, placeName: placeName, libraryRows: libraryRows)
    }

    private func makeModel() -> SmartSearchDiscoveryModel {
        SmartSearchDiscoveryModel(refreshPolicy: .background, placeName: placeName, libraryRows: libraryRows)
    }

    /// A shared place publication replaces raw coordinate count as the location trigger.
    /// Callers without a shared snapshot can omit `placeRevision` and supply `coordinateCount`.
    public static func revisionKey(
        timelineRevision: UInt64, favoriteUIDs: Set<PhotoUID>, coordinateCount: Int = 0,
        smartSearch: MLSmartSearchController?, placeRevision: Int? = nil,
        inventoryAuthorityRevision: UInt64 = 0
    ) -> String {
        revisionKey(
            timelineRevision: timelineRevision, favoriteUIDs: favoriteUIDs, coordinateCount: coordinateCount,
            smartSearch: smartSearch, snapshot: smartSearch?.snapshot, placeRevision: placeRevision)
            + "|inventoryAuthorityRevision:\(inventoryAuthorityRevision)"
    }

    private static func revisionKey(
        timelineRevision: UInt64, favoriteUIDs: Set<PhotoUID>, coordinateCount: Int,
        smartSearch: MLSmartSearchController?, snapshot: MLSmartSearchSnapshot?, placeRevision: Int?
    ) -> String {
        contentKey(
            timelineRevision: timelineRevision, favoriteUIDs: favoriteUIDs, coordinateCount: coordinateCount,
            smartSearch: smartSearch, snapshot: snapshot, placeRevision: placeRevision)
            + "|generationReady:\(permitsAutomaticGeneration(snapshot))"
            + "|fullGenerationReady:\(snapshot?.permitsAutomaticSuggestionGeneration ?? true)"
            + "|cacheAuthority:\(cacheAuthorityKey(snapshot))"
            + "|visualSearchAvailable:\(snapshot?.isSearchAvailable == true)"
    }

    /// Activation publishes an empty coverage snapshot before the first index pass restores its counts.
    /// That transition can make the saved cache readable without changing the evidence coverage key.
    private static func cacheAuthorityKey(_ snapshot: MLSmartSearchSnapshot?) -> String {
        switch snapshot?.phase {
        case .ready, .waiting, .indexing: "active"
        default: "pending"
        }
    }

    private static func contentKey(
        timelineRevision: UInt64, favoriteUIDs: Set<PhotoUID>, coordinateCount: Int,
        smartSearch: MLSmartSearchController?, snapshot: MLSmartSearchSnapshot?, placeRevision: Int?
    ) -> String {
        let visualKey = visualEvidenceKey(
            timelineRevision: timelineRevision, snapshot: snapshot)
        let day = Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0
        return [
            visualKey, "\(favoriteUIDs.hashValue)",
            placeRevision.map { "places:\($0)" } ?? "coordinates:\(coordinateCount)", "\(day)",
            "\(snapshot?.isEnabled == true)",
            smartSearch.map { "\(ObjectIdentifier($0))" } ?? "-",
        ].joined(separator: "|")
    }

    /// Pass the same place publication revision as the host key and its matching evidence.
    public func update(
        sections: [TimelineSection], timelineRevision: UInt64, favoriteUIDs: Set<PhotoUID>,
        coordinates: [PhotoCoordinate], smartSearch: MLSmartSearchController?, libraryIsSettled: Bool = true,
        cacheContentIsSettled: Bool = true, firstPaintIsSettled: Bool = false,
        inventoryAuthority: SourceInventoryAuthority = .authoritative, inventoryAuthorityRevision: UInt64 = 0,
        placeRevision: Int? = nil, locationEvidence: PhotoPlaceEvidence? = nil,
        previewWarmer: SmartSearchDiscoveryModel.PreviewWarmer? = nil
    ) {
        let lifecycle = smartSearch?.lifecycleActor
        let searchEvidence: (@Sendable () async throws -> MLSearchBatchResults)?
        let cacheAccess: (@Sendable () async -> MLSearchSuggestionCacheAccess?)?
        let firstPaintAccess: (@Sendable (_ readsRecord: Bool) async -> MLSearchFirstPaintAccess?)?
        if let lifecycle {
            searchEvidence = { try await lifecycle.searchSuggestionEvidence() }
            cacheAccess = { await lifecycle.suggestionCacheAccess() }
            firstPaintAccess = { await lifecycle.firstPaintAccess(readsRecord: $0) }
        } else {
            searchEvidence = nil
            cacheAccess = nil
            firstPaintAccess = nil
        }
        update(
            sections: sections, timelineRevision: timelineRevision, favoriteUIDs: favoriteUIDs,
            coordinates: coordinates, smartSearch: smartSearch, snapshot: smartSearch?.snapshot,
            indexedAssetCount: { await lifecycle?.semanticIndexedAssetCount() ?? 0 },
            searchEvidence: searchEvidence, libraryIsSettled: libraryIsSettled,
            cacheContentIsSettled: cacheContentIsSettled, firstPaintIsSettled: firstPaintIsSettled,
            inventoryAuthority: inventoryAuthority, inventoryAuthorityRevision: inventoryAuthorityRevision,
            cacheAccess: cacheAccess, firstPaintAccess: firstPaintAccess, placeRevision: placeRevision,
            locationEvidence: locationEvidence, previewWarmer: previewWarmer)
    }

    func update(
        sections: [TimelineSection], timelineRevision: UInt64, favoriteUIDs: Set<PhotoUID>,
        coordinates: [PhotoCoordinate], smartSearch: MLSmartSearchController? = nil,
        snapshot: MLSmartSearchSnapshot?, indexedAssetCount: @escaping @Sendable () async -> Int,
        searchEvidence: (@Sendable () async throws -> MLSearchBatchResults)?, libraryIsSettled: Bool = true,
        cacheContentIsSettled: Bool = true, firstPaintIsSettled: Bool = false,
        inventoryAuthority: SourceInventoryAuthority = .authoritative, inventoryAuthorityRevision: UInt64 = 0,
        cacheAccess: (@Sendable () async -> MLSearchSuggestionCacheAccess?)? = nil,
        firstPaintAccess: (@Sendable (_ readsRecord: Bool) async -> MLSearchFirstPaintAccess?)? = nil,
        placeRevision: Int? = nil, locationEvidence: PhotoPlaceEvidence? = nil,
        previewWarmer: SmartSearchDiscoveryModel.PreviewWarmer? = nil
    ) {
        // Coordinates and eligibility must describe the same classified snapshot during a crawl.
        let coordinates = locationEvidence?.coordinates ?? coordinates
        if let input, input.controller !== smartSearch { reset() }
        // The thumbnail source can be replaced without any other input changing, so it is taken on every call. It
        // is taken after the reset above, which clears it: the call that changes the controller needs it too.
        self.previewWarmer = previewWarmer
        let visualKey = Self.visualEvidenceKey(
            timelineRevision: timelineRevision, snapshot: snapshot)
        let key =
            Self.revisionKey(
                timelineRevision: timelineRevision, favoriteUIDs: favoriteUIDs,
                coordinateCount: coordinates.count, smartSearch: smartSearch, snapshot: snapshot,
                placeRevision: placeRevision
            ) + "|librarySettled:\(libraryIsSettled)|cacheContentSettled:\(cacheContentIsSettled)"
            + "|firstPaintSettled:\(firstPaintIsSettled)"
            + "|inventoryAuthority:\(inventoryAuthority.rawValue)|inventoryAuthorityRevision:\(inventoryAuthorityRevision)"
        guard input?.key != key else { return }
        let contentKey = Self.contentKey(
            timelineRevision: timelineRevision, favoriteUIDs: favoriteUIDs, coordinateCount: coordinates.count,
            smartSearch: smartSearch, snapshot: snapshot, placeRevision: placeRevision)
        let cacheKey = contentKey + "|cacheAuthority:\(Self.cacheAuthorityKey(snapshot))"
        // A replacement inventory must stop the superseded scan, not queue another full pass behind it.
        if input?.contentKey != contentKey || !libraryIsSettled || !cacheContentIsSettled
            || !Self.permitsAutomaticGeneration(snapshot)
            || input?.snapshot?.permitsAutomaticSuggestionGeneration != snapshot?.permitsAutomaticSuggestionGeneration
        {
            task?.cancel()
        }
        if input?.contentKey != contentKey {
            pendingPersistenceKey = nil
            failedPersistenceKey = nil
            persistenceWriteFailures = 0
        }
        if input?.cacheKey != cacheKey || !cacheContentIsSettled {
            cacheGeneration &+= 1
            cacheTask?.cancel()
            cacheTask = nil
            preparedCacheKey = nil
            self.cacheAccess = nil
            contentFingerprint = nil
            assetFingerprint = nil
        }
        if !SmartSearchDiscoveryModel.visualConceptsAvailable(snapshot) || evidenceKey != visualKey {
            discardEvidence()
        }
        if let previous = input, discovery.hasComputed {
            if Self.persistedModelKey(previous.snapshot) != Self.persistedModelKey(snapshot) {
                // The key also changes when the model list arrives from the catalog. Saved rows stay: the matching
                // rules below withdraw them when the search state itself changed.
                let replacement = makeModel()
                replacement.reusePlaceNames(from: discovery)
                replacement.adoptFirstPaint(from: discovery)
                discovery = replacement
            } else {
                // Invalid rows disappear at once, so this diff stays on the main actor; it indexes only the
                // part of the library that differs.
                let affectedUIDs =
                    previous.revision != timelineRevision
                    ? Self.changedPhotos(from: previous.sections, to: sections) : []
                discovery.invalidateRows(
                    affectedUIDs: affectedUIDs, favoritesChanged: previous.favorites != favoriteUIDs,
                    locationsChanged: locationEvidence == nil && previous.coordinates != coordinates)
            }
        }
        if let previous = input, let paint = discovery.firstPaint {
            // Saved rows on screen follow the library at once: a removed photo withdraws its rows, and a lost scope or
            // another search state withdraws them all.
            if !firstPaintIsSettled || !paint.matches(snapshot) {
                discovery.clearFirstPaint()
                firstPaintJudgedKey = nil
                firstPaintLease = nil
            } else if previous.revision != timelineRevision {
                discovery.invalidateFirstPaint(affectedUIDs: Self.changedPhotos(from: previous.sections, to: sections))
            }
        }
        let runtime = runtimeState.snapshot()
        eligible =
            libraryIsSettled && cacheContentIsSettled && Self.permitsAutomaticGeneration(snapshot)
            && permitsRefresh(runtime)
        if !eligible {
            Self.recordBlocked(
                libraryIsSettled: libraryIsSettled, cacheContentIsSettled: cacheContentIsSettled,
                generationAllowed: Self.permitsAutomaticGeneration(snapshot), runtime: runtime)
        }
        PhotoDiagnostics.shared.emitDebug(
            "SearchSuggestions",
            [
                "event": "input", "generationAllowed": "\(Self.permitsAutomaticGeneration(snapshot))",
                "librarySettled": "\(libraryIsSettled)", "cacheContentSettled": "\(cacheContentIsSettled)",
                "eligible": "\(eligible)", "items": "\(sections.reduce(0) { $0 + $1.items.count })",
                "coordinates": "\(coordinates.count)",
            ])
        let selectionInputs = SelectionInputs(
            content: SmartSearchContentIdentity(timelineRevision: timelineRevision, favoriteUIDs: favoriteUIDs),
            searchState: Self.firstPaintKey(snapshot), visualEvidenceKey: visualKey,
            visualSearchAvailable: snapshot?.isSearchAvailable == true,
            canCompute: firstPaintIsSettled || cacheContentIsSettled,
            inventoryAuthority: inventoryAuthority, inventoryAuthorityRevision: inventoryAuthorityRevision,
            canProveAbsence: inventoryAuthority == .authoritative && libraryIsSettled)
        // The resolver keeps running through background changes that leave its answer unchanged.
        if input?.selectionInputs != selectionInputs { selectionInputRevision &+= 1 }
        input = Input(
            sections: sections, revision: timelineRevision, favorites: favoriteUIDs,
            coordinates: coordinates, locationEvidence: locationEvidence, controller: smartSearch, snapshot: snapshot,
            key: key,
            contentKey: contentKey, visualKey: visualKey, cacheKey: cacheKey, libraryIsSettled: libraryIsSettled,
            selectionInputs: selectionInputs,
            cacheContentIsSettled: cacheContentIsSettled, firstPaintIsSettled: firstPaintIsSettled,
            indexedAssetCount: indexedAssetCount, searchEvidence: searchEvidence, cacheAccess: cacheAccess,
            firstPaintAccess: firstPaintAccess)
        failedKey = nil
        if input?.contentKey != waitingForPlaceKey { waitingForPlaceKey = nil }
        retryCount = 0
        if observer == nil {
            let updates = runtimeState.updates()
            observer = Task { [weak self] in
                for await snapshot in updates {
                    guard !Task.isCancelled, let self else { return }
                    self.conditionsChanged(snapshot)
                }
            }
        }
        prepareCacheIfNeeded()
        prepareFirstPaintIfNeeded()
        checkFirstPaintLease()
        schedule(after: debounce)
    }

    public func beginSavedSelection(_ row: TimelineSearchSuggestion) -> SavedSelection {
        SavedSelection(
            row: row, owner: selectionOwner, generation: generation,
            searchState: Self.firstPaintKey(input?.snapshot))
    }

    public func savedSelectionRequest(
        _ selection: SavedSelection?, text: String, content: SmartSearchContentIdentity,
        snapshot: MLSmartSearchSnapshot?, scope: MLSearchScope
    ) -> SavedSelectionRequest? {
        selection.map {
            SavedSelectionRequest(
                selection: $0, text: text, content: content, searchState: Self.firstPaintKey(snapshot), scope: scope,
                inputRevision: selectionInputRevision, discovery: ObjectIdentifier(discovery),
                settledGeneration: discovery.settledGeneration, isCurrent: discovery.isCurrent(content: content))
        }
    }

    /// A chosen row can resolve while automatic suggestions yield to the active search. Compute its result
    /// separately so selection never publishes or persists a new landing.
    public func resolveSavedSelection(_ request: SavedSelectionRequest) async -> SmartSearchSavedSelection {
        guard !Task.isCancelled, selectionIsCurrent(request.selection, searchState: request.searchState) else {
            return .ended
        }
        guard request.inputRevision == selectionInputRevision else { return .waiting }
        let lease = firstPaintLease
        if let lease, !(await lease.isCurrent()) { return .ended }
        guard !Task.isCancelled,
            selectionIsCurrent(request.selection, searchState: Self.firstPaintKey(input?.snapshot)),
            selectionInputRevision == request.inputRevision
        else { return .waiting }
        let published = publishedSelection(request)
        guard published == .waiting else { return published }
        guard let input, input.selectionInputs.canCompute, request.content == input.selectionInputs.content
        else { return .waiting }
        let computed = await computeSavedSelection(request, input: input)
        if let lease, !(await lease.isCurrent()) { return .ended }
        guard !Task.isCancelled,
            selectionIsCurrent(request.selection, searchState: Self.firstPaintKey(self.input?.snapshot)),
            selectionInputRevision == request.inputRevision
        else { return .waiting }
        let latest = publishedSelection(request)
        return latest == .waiting ? computed : latest
    }

    private func selectionIsCurrent(_ selection: SavedSelection, searchState: String) -> Bool {
        selection.owner == selectionOwner && selection.generation == generation && selection.searchState == searchState
    }

    private func publishedSelection(_ request: SavedSelectionRequest) -> SmartSearchSavedSelection {
        discovery.savedSelection(
            request.selection.row, text: request.text, content: request.content, snapshot: input?.snapshot,
            scope: request.scope, inventoryIsAuthoritative: input?.selectionInputs.canProveAbsence == true)
    }

    private func computeSavedSelection(
        _ request: SavedSelectionRequest, input: Input
    ) async -> SmartSearchSavedSelection {
        let row = request.selection.row
        let content = request.content
        let visual = row.kind == .concept
        let search: MLSearchConceptDiscovery.Search?
        let covered: Int
        let scannedUIDs: MLScannedUIDMembership
        if visual {
            covered = await input.indexedAssetCount()
            guard covered > 0, !Task.isCancelled else { return .waiting }
            guard let batch = await foregroundVisualEvidence(request, input: input) else { return .waiting }
            search = Self.conceptSearch(in: batch)
            scannedUIDs = batch.scannedUIDs
        } else {
            covered = 0
            search = nil
            scannedUIDs = []
        }
        guard !Task.isCancelled else { return .waiting }
        // The resolver can outlive a scheduler reset. Its rows must stay within the selection's library.
        let model = SmartSearchDiscoveryModel(refreshPolicy: .background, placeName: placeName)
        #if DEBUG
            model.rowsWillStoreForTesting = foregroundRowsWillStoreForTesting
        #endif
        await model.refresh(
            sections: input.sections, timelineRevision: input.revision, favoriteUIDs: input.favorites,
            coordinates: [], snapshot: input.snapshot, indexedAssetCount: { covered }, search: search,
            includeVisualConcepts: visual, metadataOnly: !visual,
            allowsRepresentative: { !visual || scannedUIDs.contains($0) })
        return model.savedSelection(
            row, text: request.text, content: content, snapshot: input.snapshot,
            scope: request.scope, inventoryIsAuthoritative: input.selectionInputs.canProveAbsence)
    }

    private func foregroundVisualEvidence(_ request: SavedSelectionRequest, input: Input) async -> MLSearchBatchResults?
    {
        let query: @Sendable () async throws -> MLSearchBatchResults
        if let lifecycle = input.controller?.lifecycleActor {
            query = { try await lifecycle.searchSuggestionEvidence(forSelectedSuggestion: true) }
        } else if let searchEvidence = input.searchEvidence {
            query = searchEvidence
        } else {
            return nil
        }
        for attempt in 0...retryDelays.count {
            guard !Task.isCancelled, selectionInputRevision == request.inputRevision,
                selectionIsCurrent(request.selection, searchState: Self.firstPaintKey(self.input?.snapshot))
            else { return nil }
            do {
                return try await query()
            } catch is CancellationError {
                return nil
            } catch {
                guard attempt < retryDelays.count, !Task.isCancelled else { return nil }
                do { try await Task.sleep(for: retryDelays[attempt]) } catch { return nil }
            }
        }
        return nil
    }

    /// A preview can take longer to decode than the landing can wait. Race the completion signal, so
    /// cancelling the wait never joins a decode that has already started on its execution queue.
    private var warmer: SmartSearchDiscoveryModel.PreviewWarmer? {
        guard let warm = previewWarmer else { return nil }
        let timeout = previewWarmTimeout
        let clock = ContinuousClock()
        let origin = clock.now
        let readClock: @Sendable () -> Duration = { origin.duration(to: clock.now) }
        let sleep: @Sendable (Duration) async -> Void = { try? await clock.sleep(until: origin.advanced(by: $0)) }
        #if DEBUG
            let now = previewWarmNowForTesting ?? readClock
            let waitForTimeout = waitForPreviewWarmTimeoutForTesting ?? sleep
        #else
            let now = readClock
            let waitForTimeout = sleep
        #endif
        return { uids in
            guard !uids.isEmpty, !Task.isCancelled else { return }
            let deadline = now() + timeout
            let (completion, signal) = AsyncStream<Void>.makeStream()
            let work = Task {
                await warm(uids)
                signal.finish()
            }
            await withTaskCancellationHandler {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { for await _ in completion {} }
                    group.addTask { await waitForTimeout(deadline) }
                    await group.next()
                    group.cancelAll()
                }
            } onCancel: {
                work.cancel()
            }
        }
    }

    /// Photos of `previous` that `current` removed or changed as suggestions see them. Consecutive timelines
    /// share long unchanged runs at both ends; only the differing middle is indexed. Each timeline must hold a
    /// photo once, as `TimelineContentProjection` guarantees for both hosts.
    nonisolated static func changedPhotos(
        from previous: [TimelineSection], to current: [TimelineSection]
    ) -> Set<PhotoUID> {
        let old = previous.flatMap(\.items)
        let new = current.flatMap(\.items)
        func same(_ lhs: PhotoItem, _ rhs: PhotoItem) -> Bool {
            lhs == rhs
                || SmartSearchDiscoveryPersistence.suggestionItem(lhs)
                    == SmartSearchDiscoveryPersistence.suggestionItem(rhs)
        }
        var prefix = 0
        while prefix < old.count, prefix < new.count, same(old[prefix], new[prefix]) { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
            same(old[old.count - 1 - suffix], new[new.count - 1 - suffix])
        {
            suffix += 1
        }
        let remaining = Dictionary(
            new[prefix..<(new.count - suffix)].map { ($0.uid, SmartSearchDiscoveryPersistence.suggestionItem($0)) },
            uniquingKeysWith: { first, _ in first })
        var changed = Set<PhotoUID>()
        for item in old[prefix..<(old.count - suffix)]
        where remaining[item.uid] != SmartSearchDiscoveryPersistence.suggestionItem(item) {
            changed.insert(item.uid)
        }
        return changed
    }

    private static func visualEvidenceKey(timelineRevision: UInt64, snapshot: MLSmartSearchSnapshot?) -> String {
        SmartSearchDiscoveryModel.visualEvidenceKey(
            timelineRevision: timelineRevision, snapshot: snapshot,
            indexingKey: snapshot?.isVisualIndexComplete == true ? "complete" : "pending")
    }

    private static func permitsAutomaticGeneration(_ snapshot: MLSmartSearchSnapshot?) -> Bool {
        guard let snapshot else { return true }
        return snapshot.permitsAutomaticSuggestionGeneration || snapshot.permitsAutomaticSuggestionMetadata
    }

    /// Called by account/scope teardown before its controllers and stores are retired.
    public func reset() {
        generation &+= 1
        task?.cancel()
        observer?.cancel()
        cacheTask?.cancel()
        cacheTask = nil
        cacheGeneration &+= 1
        preparedCacheKey = nil
        cacheAccess = nil
        contentFingerprint = nil
        assetFingerprint = nil
        pendingPersistenceKey = nil
        failedPersistenceKey = nil
        persistenceWriteFailures = 0
        // A cancelled read never shows its rows. The read leaves this task once its record is judged, so after the
        // wait for the previews it checks the generation instead.
        firstPaintTask?.cancel()
        firstPaintTask = nil
        firstPaintSaveTask?.cancel()
        firstPaintSaveTask = nil
        firstPaintJudgedKey = nil
        firstPaintLease = nil
        firstPaintWriteLease = nil
        firstPaintCheckTask?.cancel()
        firstPaintCheckTask = nil
        firstPaintWrittenContentKey = nil
        previewWarmer = nil
        task = nil
        observer = nil
        input = nil
        libraryRows.removeAll()
        completedKey = nil
        failedKey = nil
        waitingForPlaceKey = nil
        evidenceKey = nil
        evidence = nil
        retryCount = 0
        isRefreshing = false
        discovery = makeModel()
    }

    private func permitsRefresh(_ snapshot: LibraryRuntimeSnapshot) -> Bool {
        LibraryResourcePolicy.lanes(for: .searchSuggestions, snapshot) > 0
    }

    /// Suggestions share the charging window with Smart Search.
    public func backgroundWorkUnit(prepare: @escaping @MainActor () -> Void) -> BackgroundWorkUnit {
        BackgroundWorkUnit(
            .suggestions,
            state: { [runtimeState] kind in
                let hasLane =
                    LibraryResourcePolicy.lanes(for: .searchSuggestions, runtimeState.snapshot(), hasTurn: true) > 0
                guard kind == .smartSearch else { return .idle }
                return hasLane ? .ready : .blocked
            },
            run: { [weak self] _ in
                prepare()
                return await self?.runWindow() ?? .deferred
            })
    }

    /// Prepares the suggestions of the last `update` in a background window. Returns when no refresh is left, or at once
    /// when the caller is cancelled; the refresh then stops.
    @discardableResult
    public func runWindow() async -> BackgroundWorkUnit.End {
        conditionsChanged(runtimeState.snapshot())
        while let work = windowCompletion {
            await work.wait()
            guard !Task.isCancelled else { return .deferred }
            if work === windowCompletion { break }
        }
        guard let input, input.libraryIsSettled, input.cacheContentIsSettled, !Task.isCancelled,
            completedKey == input.contentKey || completedKey == input.generationKey
        else { return .deferred }
        return .finished
    }

    private var windowCompletion: WorkCompletion? {
        cacheTask != nil ? cacheCompletion : (task == nil ? nil : refreshCompletion)
    }

    /// One line, at most every 10 seconds per distinct state, that names which gate keeps the refresh from
    /// starting. Fixed scalars only.
    private static func recordBlocked(
        libraryIsSettled: Bool, cacheContentIsSettled: Bool, generationAllowed: Bool,
        runtime: LibraryRuntimeSnapshot
    ) {
        PhotoDiagnostics.shared.emit(
            "SearchSuggestions",
            [
                "event": "refreshBlocked", "eligible": "false", "librarySettled": "\(libraryIsSettled)",
                "cacheContentSettled": "\(cacheContentIsSettled)", "generationAllowed": "\(generationAllowed)",
                "lowPower": "\(runtime.isLowPowerMode)", "thermal": "\(runtime.thermalLevel)",
                "memory": "\(runtime.memoryPressure)",
                "foreground": "\(runtime.executionOpportunity == .foregroundActive)",
                "searchCount": "\(runtime.activeSearchCount)", "transferCount": "\(runtime.activeUserTransferCount)",
            ], throttleSeconds: 10)
    }

    private func conditionsChanged(_ snapshot: LibraryRuntimeSnapshot) {
        let wasEligible = eligible
        if snapshot.memoryPressure != .normal || snapshot.memoryHeadroom >= .constrained {
            discardEvidence()
            if cacheTask != nil {
                cacheGeneration &+= 1
                cacheTask?.cancel()
                cacheTask = nil
                preparedCacheKey = nil
            }
        } else {
            prepareCacheIfNeeded()
        }
        prepareFirstPaintIfNeeded()
        eligible =
            input?.libraryIsSettled == true && input?.cacheContentIsSettled == true
            && Self.permitsAutomaticGeneration(input?.snapshot)
            && permitsRefresh(snapshot)
        if !eligible {
            task?.cancel()
            if input != nil {
                Self.recordBlocked(
                    libraryIsSettled: input?.libraryIsSettled == true,
                    cacheContentIsSettled: input?.cacheContentIsSettled == true,
                    generationAllowed: Self.permitsAutomaticGeneration(input?.snapshot), runtime: snapshot)
            }
        } else if !wasEligible {
            failedKey = nil
            retryCount = 0
            prepareCacheIfNeeded()
            schedule(after: debounce)
        }
    }

    private func discardEvidence() {
        evidence = nil
        evidenceKey = nil
        pendingPersistenceKey = nil
    }

    private static func persistedModelKey(_ input: Input) -> String {
        persistedModelKey(input.snapshot)
    }

    private static func persistedModelKey(_ snapshot: MLSmartSearchSnapshot?) -> String {
        "\(snapshot?.isEnabled == true)|"
            + SmartSearchDiscoveryModel.visualEvidenceKey(
                timelineRevision: 0, snapshot: snapshot, indexingKey: "persisted")
    }

    private struct PreparedCache: Sendable {
        let fingerprint: Data?
        let assetFingerprint: Data?
        let saved: SmartSearchDiscoveryPersistence?
        let snapshot: SmartSearchDiscoveryModel.PersistedSnapshot?
        let exact: Bool
        let reusesEvidence: Bool
        /// What the saved payload failed, for the restore outcome line. All true without a payload to judge.
        var versionMatches = true
        var modelMatches = true
        var evidenceComplete = true
    }

    /// Hydrate saved rows even while Search is active. This performs no inference or geocoding.
    private func prepareCacheIfNeeded() {
        guard cacheTask == nil, let input, input.cacheContentIsSettled, preparedCacheKey != input.cacheKey else {
            return
        }
        guard let load = input.cacheAccess, input.sections.contains(where: { !$0.items.isEmpty }) else {
            preparedCacheKey = input.cacheKey
            return
        }
        let runtime = runtimeState.snapshot()
        guard runtime.memoryPressure == .normal, runtime.memoryHeadroom < .constrained else { return }
        // The first restore is worth a pass over every photo. Later checks of changed content wait while the device
        // saves energy or is hot; `conditionsChanged` prepares again when that ends.
        guard !discovery.hasComputed || (!runtime.isLowPowerMode && runtime.thermalLevel < .serious) else { return }
        let owner = cacheGeneration
        let modelKey = Self.persistedModelKey(input)
        let completion = WorkCompletion()
        cacheCompletion = completion
        cacheTask = Task(priority: .utility) { [weak self] in
            defer { completion.finish() }
            let started = ContinuousClock.now
            let writeLease = await input.firstPaintAccess?(false)
            var access = await load()
            let data = access?.data
            var prepared = await SmartSearchDiscoveryModel.background {
                Result { () throws -> PreparedCache in
                    try Task.checkCancellation()
                    var saved: SmartSearchDiscoveryPersistence?
                    var versionMatches = true
                    var modelMatches = true
                    var evidenceComplete = true
                    if let data {
                        do {
                            let decoded = try PropertyListDecoder().decode(
                                SmartSearchDiscoveryPersistence.self, from: data)
                            evidenceComplete = decoded.hasCompleteEvidence(
                                requiresVisualEvidence: SmartSearchDiscoveryModel.visualConceptsAvailable(
                                    input.snapshot))
                            versionMatches = decoded.version == SmartSearchDiscoveryPersistence.version
                            modelMatches = decoded.modelKey == modelKey
                            if versionMatches, modelMatches, evidenceComplete { saved = decoded }
                        } catch {
                            PhotoDiagnostics.shared.increment("ml.suggestions.snapshotDecodeFailed")
                        }
                    }
                    guard let saved else {
                        return PreparedCache(
                            fingerprint: nil, assetFingerprint: nil, saved: nil, snapshot: nil, exact: false,
                            reusesEvidence: false, versionMatches: versionMatches, modelMatches: modelMatches,
                            evidenceComplete: evidenceComplete)
                    }
                    let fingerprints = try SmartSearchDiscoveryPersistence.fingerprints(
                        sections: input.sections, favorites: input.favorites, coordinates: input.coordinates)
                    try Task.checkCancellation()
                    let exact = saved.fingerprint == fingerprints.content
                    // Changed content (a running backup adds photos) still shows what was computed before, as
                    // provisional rows that the next refresh replaces.
                    let snapshot =
                        exact
                        ? saved.snapshot
                        : saved.snapshot.provisional(sections: input.sections, favorites: input.favorites)
                    return PreparedCache(
                        fingerprint: fingerprints.content, assetFingerprint: fingerprints.assets, saved: saved,
                        snapshot: snapshot, exact: exact,
                        reusesEvidence: exact || saved.assetFingerprint == fingerprints.assets,
                        versionMatches: versionMatches, modelMatches: modelMatches,
                        evidenceComplete: evidenceComplete)
                }
            }
            guard let self, owner == self.cacheGeneration, !Task.isCancelled,
                self.input?.cacheKey == input.cacheKey
            else { return }
            // Restored rows show with their previews already decoded from the encrypted cache. The wait comes after
            // the checks above, only for rows that the restore will show. The lease check and the checks below run
            // after it, so they also cover an account change or a reset that the wait overlapped.
            if let warm = self.warmer, case .success(let ready) = prepared,
                let rows = ready.snapshot?.forYouRows, ready.exact || !self.discovery.hasComputed
            {
                await warm(SmartSearchDiscoveryModel.previewUIDs(of: rows))
            }
            if let lease = access, !(await lease.isCurrent()) {
                // Decoding can outlive a model/index reset. Retire the read result as well as its writer.
                prepared = .success(
                    PreparedCache(
                        fingerprint: nil, assetFingerprint: nil, saved: nil, snapshot: nil, exact: false,
                        reusesEvidence: false))
                access = await load()
            }
            guard owner == self.cacheGeneration, !Task.isCancelled, self.input?.cacheKey == input.cacheKey
            else { return }
            self.cacheTask = nil
            self.preparedCacheKey = input.cacheKey
            // Do not retain a second copy of the serialized payload alongside the decoded rows.
            self.cacheAccess = access.map {
                MLSearchSuggestionCacheAccess(data: nil, isCurrent: $0.isCurrent, save: $0.save)
            }
            if access != nil {
                self.failedPersistenceKey = nil
                self.persistenceWriteFailures = 0
            }
            switch prepared {
            case .success(let prepared):
                let outcome =
                    access == nil
                    ? "unavailable"
                    : access?.data == nil
                        ? "missing"
                        : prepared.saved == nil
                            ? "incompatible"
                            : prepared.exact
                                ? "restored"
                                : prepared.snapshot == nil
                                    ? "contentChanged" : self.discovery.hasComputed ? "skipped" : "provisional"
                Self.recordPersistence(action: "restore", result: outcome, started: started)
                PhotoDiagnostics.shared.emit(
                    "SearchSuggestions",
                    [
                        "event": "restoreOutcome", "outcome": outcome, "versionMatches": "\(prepared.versionMatches)",
                        "modelMatches": "\(prepared.modelMatches)", "evidenceComplete": "\(prepared.evidenceComplete)",
                        "exactContent": "\(prepared.exact)",
                    ])
                self.contentFingerprint = prepared.fingerprint
                self.assetFingerprint = prepared.assetFingerprint
                PhotoDiagnostics.shared.emitDebug(
                    "SearchSuggestions",
                    [
                        "cache": "prepared", "lease": "\(access != nil)", "payload": "\(prepared.saved != nil)",
                        "exactContent": "\(prepared.exact)", "versionMatches": "\(prepared.versionMatches)",
                        "modelMatches": "\(prepared.modelMatches)", "evidenceComplete": "\(prepared.evidenceComplete)",
                    ])
                if let saved = prepared.saved {
                    self.discovery.restorePlaceNames(from: saved.snapshot)
                    // Provisional rows only fill an empty screen. A model that already shows rows keeps them: a
                    // library change during the session must not replace valid rows, places included, by a filtered
                    // older copy.
                    if let snapshot = prepared.snapshot, prepared.exact || !self.discovery.hasComputed {
                        self.discovery.restore(
                            snapshot,
                            content: SmartSearchContentIdentity(
                                timelineRevision: input.revision, favoriteUIDs: input.favorites),
                            isExactContent: prepared.exact)
                    }
                    let runtime = self.runtimeState.snapshot()
                    if prepared.reusesEvidence, runtime.memoryPressure == .normal, runtime.memoryHeadroom < .constrained
                    {
                        self.evidence = saved.evidence
                        self.evidenceKey = saved.evidence == nil ? nil : input.visualKey
                    }
                    if prepared.exact { self.completedKey = input.contentKey }
                    if prepared.exact, let snapshot = prepared.snapshot,
                        self.firstPaintWrittenContentKey != input.contentKey
                    {
                        // A launch after an update has the full snapshot but no early rows yet: write them once.
                        self.firstPaintWrittenContentKey = input.contentKey
                        self.firstPaintSaveTask?.cancel()
                        let write = Task { [weak self] () -> Void in
                            await self?.persistFirstPaint(from: snapshot, input: input, lease: writeLease)
                        }
                        self.firstPaintSaveTask = write
                        #if DEBUG
                            self.firstPaintTasksForTesting.append(write)
                        #endif
                    }
                    if prepared.exact { PhotoDiagnostics.shared.increment("ml.suggestions.snapshotRestored") }
                }
            case .failure(let error):
                Self.recordPersistence(action: "restore", result: "failed", started: started)
                if !(error is CancellationError) {
                    PhotoDiagnostics.shared.increment("ml.suggestions.snapshotPreparationFailed")
                }
            }
            self.schedule(after: self.debounce)
        }
    }

    /// The search state that saved rows are read for: Smart Search on or off and the selected model.
    private static func firstPaintKey(_ snapshot: MLSmartSearchSnapshot?) -> String {
        "\(snapshot?.isEnabled == true)|\(snapshot?.selectedModelID?.rawValue ?? "-")"
    }

    /// Shows the saved rows of the last completed result at once. It waits for neither the favorites, nor a model
    /// session, nor the fingerprint of the whole library: the rows carry no result set, and a row is shown only
    /// while the local library still holds all its previews. Results that compute a row's kind replace it.
    private func prepareFirstPaintIfNeeded() {
        guard firstPaintTask == nil, let input, input.firstPaintIsSettled, let access = input.firstPaintAccess,
            !discovery.hasComputed, discovery.firstPaint == nil,
            input.sections.contains(where: { !$0.items.isEmpty })
        else { return }
        let key = Self.firstPaintKey(input.snapshot)
        guard firstPaintJudgedKey != key else { return }
        let sections = input.sections
        let revision = input.revision
        let startKey = input.key
        let owner = generation
        let read = Task(priority: .userInitiated) { [weak self] in
            guard let lease = await access(true) else {
                // The lifecycle refused the read. The next input asks again.
                guard let self, !Task.isCancelled else { return }
                self.firstPaintTask = nil
                return
            }
            let data = lease.data
            let decoded = await SmartSearchDiscoveryModel.background(priority: .userInitiated) {
                Result { () throws -> SmartSearchFirstPaint? in
                    guard let data, let paint = try SmartSearchFirstPaint.decode(from: data, state: lease.state)
                    else { return nil }
                    return paint.keeping(previewsIn: Self.library(holding: paint.previewUIDs, in: sections))
                }
            }
            let leaseIsCurrent = await lease.isCurrent()
            guard let self, !Task.isCancelled else { return }
            self.firstPaintTask = nil
            // An input that arrived during the read could not start its own read: read again for it. Without a new
            // input, the next one starts the read.
            let inputChanged = self.input?.key != startKey
            guard leaseIsCurrent else {
                if inputChanged { self.prepareFirstPaintIfNeeded() }
                return
            }
            guard case .success(let judged) = decoded else {
                self.firstPaintJudgedKey = key
                PhotoDiagnostics.shared.increment("ml.suggestions.firstPaintDecodeFailed")
                return
            }
            guard let current = self.input, current.firstPaintIsSettled, Self.firstPaintKey(current.snapshot) == key
            else {
                if inputChanged { self.prepareFirstPaintIfNeeded() }
                return
            }
            self.firstPaintJudgedKey = key
            // The model shows the rows only while they match the search state on screen.
            guard var paint = judged else { return }
            if current.revision != revision {
                // The library changed while the record was read: a photo that left must not show.
                guard
                    let kept = paint.removing(
                        photos: Self.changedPhotos(from: sections, to: current.sections))
                else { return }
                paint = kept
            }
            // The saved rows show with their previews already decoded from the encrypted cache. The wait is bounded,
            // and the checks above run again after it.
            if let warm = self.warmer {
                await warm(SmartSearchDiscoveryModel.previewUIDs(of: paint.forYouRows()))
                // A reset during the wait cannot cancel this read: it has left `firstPaintTask`.
                guard self.generation == owner else { return }
                guard await lease.isCurrent() else {
                    // The search state ended during the wait: the record is read again with the next input.
                    self.firstPaintJudgedKey = nil
                    return
                }
                // The account scope can end without the search state ending.
                guard let now = self.input, now.firstPaintIsSettled else {
                    self.firstPaintJudgedKey = nil
                    return
                }
                if now.revision != current.revision {
                    guard
                        let kept = paint.removing(
                            photos: Self.changedPhotos(from: current.sections, to: now.sections))
                    else { return }
                    paint = kept
                }
            }
            if self.discovery.installFirstPaint(paint) {
                self.firstPaintLease = lease
                PhotoDiagnostics.shared.emit("SearchSuggestions", ["event": "firstPaintShown"], throttleSeconds: 10)
            }
        }
        firstPaintTask = read
        #if DEBUG
            firstPaintTasksForTesting.append(read)
        #endif
    }

    /// Withdraws the saved rows on screen when the search state that they were read for ended, for example when a
    /// new model revision is activated.
    private func checkFirstPaintLease() {
        guard firstPaintCheckTask == nil, discovery.firstPaint != nil, let lease = firstPaintLease,
            let startKey = input?.key
        else { return }
        let check = Task { [weak self] in
            let isCurrent = await lease.isCurrent()
            guard let self, !Task.isCancelled else { return }
            self.firstPaintCheckTask = nil
            guard !isCurrent else {
                // An input that arrived during the check could not start its own: check again for it.
                if self.input?.key != startKey { self.checkFirstPaintLease() }
                return
            }
            self.discovery.clearFirstPaint()
            self.firstPaintLease = nil
        }
        firstPaintCheckTask = check
        #if DEBUG
            firstPaintTasksForTesting.append(check)
        #endif
    }

    /// The photos of `wanted` that the library holds. It stops at the last one.
    nonisolated private static func library(
        holding wanted: Set<PhotoUID>, in sections: [TimelineSection]
    ) -> Set<PhotoUID> {
        var found = Set<PhotoUID>()
        guard !wanted.isEmpty else { return found }
        for section in sections {
            for item in section.items where wanted.contains(item.uid) {
                found.insert(item.uid)
                if found.count == wanted.count { return found }
            }
        }
        return found
    }

    /// Writes the saved rows of a completed result. The full snapshot stays the record of truth, so a failed write
    /// only costs the early rows of the next launch. A record is written only for the search state that computed
    /// the result: a write after Smart Search was turned off or another model was chosen is dropped.
    private func persistFirstPaint(
        from snapshot: SmartSearchDiscoveryModel.PersistedSnapshot, input: Input, lease: MLSearchFirstPaintAccess?
    ) async {
        guard let lease else { return }
        let paint = SmartSearchFirstPaint.make(from: snapshot, state: lease.state)
        guard paint.matches(input.snapshot) else { return }
        let encoded = await SmartSearchDiscoveryModel.background { [paint] in Result { try paint.encoded() } }
        guard !Task.isCancelled else { return }
        do {
            try await lease.save(encoded.get())
        } catch is CancellationError {
        } catch MLSmartSearchQueryError.staleEpoch {
        } catch {
            PhotoDiagnostics.shared.increment("ml.suggestions.firstPaintWriteFailed")
        }
    }

    /// Shows a model that a refresh built privately. It takes over the saved rows on screen that it did not compute.
    private func present(_ model: SmartSearchDiscoveryModel) {
        model.adoptFirstPaint(from: discovery)
        discovery = model
    }

    private func persistCompletedSuggestions(_ input: Input) async -> Bool {
        guard input.cacheAccess != nil else { return true }
        guard let access = cacheAccess, let fingerprint = contentFingerprint, let assets = assetFingerprint,
            let snapshot = discovery.persistedSnapshot(), !Task.isCancelled,
            self.input?.contentKey == input.contentKey
        else { return false }
        pendingPersistenceKey = input.contentKey
        let started = ContinuousClock.now
        var saved = SmartSearchDiscoveryPersistence(
            version: SmartSearchDiscoveryPersistence.version, modelKey: Self.persistedModelKey(input),
            fingerprint: fingerprint, snapshot: snapshot,
            evidence: evidenceKey == input.visualKey ? evidence : nil)
        saved.assetFingerprint = assets
        let encoded = await SmartSearchDiscoveryModel.background { [saved] in Result { try saved.encoded() } }
        guard !Task.isCancelled, self.input?.contentKey == input.contentKey else { return false }
        do {
            try await access.save(encoded.get())
            guard !Task.isCancelled, self.input?.contentKey == input.contentKey else { return false }
            pendingPersistenceKey = nil
            failedPersistenceKey = nil
            persistenceWriteFailures = 0
            Self.recordPersistence(action: "save", result: "saved", started: started)
            PhotoDiagnostics.shared.emitDebug(
                "SearchSuggestions", ["cache": "saved", "rows": "\(snapshot.candidates.count)"])
            await persistFirstPaint(from: snapshot, input: input, lease: firstPaintWriteLease)
            return true
        } catch is CancellationError {
            return false
        } catch MLSmartSearchQueryError.staleEpoch {
            guard !Task.isCancelled, self.input?.cacheKey == input.cacheKey else { return false }
            // Reacquire authority and evidence together. Never attach an old scan to a new index lease.
            PhotoDiagnostics.shared.increment("ml.suggestions.snapshotWriteSuperseded")
            Self.recordPersistence(action: "save", result: "superseded", started: started)
            pendingPersistenceKey = nil
            discardEvidence()
            preparedCacheKey = nil
            cacheAccess = nil
            contentFingerprint = nil
            assetFingerprint = nil
            prepareCacheIfNeeded()
        } catch {
            guard !Task.isCancelled, self.input?.cacheKey == input.cacheKey else { return false }
            PhotoDiagnostics.shared.increment("ml.suggestions.snapshotWriteFailed")
            Self.recordPersistence(action: "save", result: "failed", started: started)
            persistenceWriteFailures += 1
            if persistenceWriteFailures >= 4 {
                failedPersistenceKey = input.cacheKey
                PhotoDiagnostics.shared.increment("ml.suggestions.persistenceRetryExhausted")
                Self.recordPersistence(action: "save", result: "exhausted", started: started)
            }
        }
        return false
    }

    private static func recordPersistence(action: String, result: String, started: ContinuousClock.Instant) {
        let elapsed = started.duration(to: .now).components
        PhotoDiagnostics.shared.emitSupport(
            "SearchSuggestions",
            [
                "action": action, "result": result,
                "durationMs": "\(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)",
            ])
    }

    private func schedule(after delay: Duration) {
        guard task == nil, eligible, let input, completedKey != input.contentKey,
            completedKey != input.generationKey, failedKey != input.key, waitingForPlaceKey != input.contentKey
        else { return }
        guard failedPersistenceKey != input.cacheKey else { return }
        guard input.cacheAccess == nil || preparedCacheKey == input.cacheKey else { return }
        let generation = generation
        let completion = WorkCompletion()
        refreshCompletion = completion
        task = Task(priority: .utility) { [weak self] in
            defer { completion.finish() }
            do { try await Task.sleep(for: delay) } catch {}
            guard let self, self.generation == generation else { return }
            var succeeded = false
            let current = self.input
            if !Task.isCancelled, self.eligible, let current {
                self.isRefreshing = true
                succeeded = await self.refresh(current)
            }
            guard self.generation == generation else { return }
            self.isRefreshing = false
            self.task = nil
            guard let current, !Task.isCancelled else {
                self.schedule(after: self.debounce)
                return
            }
            guard current.contentKey == self.input?.contentKey else {
                self.schedule(after: self.debounce)
                return
            }
            guard self.waitingForPlaceKey != current.contentKey else { return }
            if succeeded {
                self.completedKey = current.generationKey
            } else if current.key != self.input?.key {
                self.schedule(after: self.debounce)
            } else {
                let delays = self.retryDelays
                if self.pendingPersistenceKey == current.contentKey {
                    guard self.failedPersistenceKey != current.cacheKey else { return }
                    let retry = min(delays.count - 1, max(0, self.persistenceWriteFailures - 1))
                    self.schedule(after: delays[retry])
                    return
                }
                guard self.retryCount < delays.count else {
                    PhotoDiagnostics.shared.increment("ml.suggestions.evidenceRetryExhausted")
                    self.failedKey = current.key
                    return
                }
                let delay = delays[self.retryCount]
                self.retryCount += 1
                self.schedule(after: delay)
            }
        }
    }

    private func refresh(_ input: Input) async -> Bool {
        guard input.cacheContentIsSettled else { return false }
        if pendingPersistenceKey == input.contentKey {
            return await persistCompletedSuggestions(input)
        }
        guard Self.permitsAutomaticGeneration(input.snapshot), input.libraryIsSettled else { return false }
        if input.snapshot?.permitsAutomaticSuggestionGeneration == false {
            // Keep existing valid rows. An unavailable model only needs this cheap path for an empty landing.
            if discovery.forYou.isEmpty && discovery.chips.isEmpty {
                await discovery.refresh(
                    sections: input.sections, timelineRevision: input.revision, favoriteUIDs: input.favorites,
                    coordinates: [], snapshot: input.snapshot, indexedAssetCount: { 0 }, search: nil,
                    includeVisualConcepts: false, metadataOnly: true, warmPreviews: warmer)
            } else {
                // This pass never replaces invalidated rows. The kept rows are final, so a selection stops waiting.
                discovery.settleRetainedRows()
            }
            return !Task.isCancelled && self.input?.key == input.key
        }
        if input.cacheAccess != nil, contentFingerprint == nil || assetFingerprint == nil {
            let prepared = await SmartSearchDiscoveryModel.background {
                Result {
                    try SmartSearchDiscoveryPersistence.fingerprints(
                        sections: input.sections, favorites: input.favorites, coordinates: input.coordinates)
                }
            }
            guard !Task.isCancelled, self.input?.contentKey == input.contentKey else { return false }
            do {
                let fingerprints = try prepared.get()
                contentFingerprint = fingerprints.content
                assetFingerprint = fingerprints.assets
            } catch is CancellationError {
                return false
            } catch {
                PhotoDiagnostics.shared.increment("ml.suggestions.snapshotPreparationFailed")
                return false
            }
        }
        #if DEBUG
            curationRunCount += 1
        #endif
        // The rows of this computation belong to the search state that is current now.
        firstPaintWriteLease = await input.firstPaintAccess?(false)
        let previous = discovery
        // Build later updates privately. Entering Search during cancellation keeps the published rows usable.
        // Saved rows on screen stay until the replacement has previews, as rows that were computed earlier do.
        let model =
            previous.hasComputed || previous.firstPaint != nil ? makeModel() : previous
        model.reusePlaceNames(from: previous)
        #if DEBUG
            model.metadataDidRunForTesting = { [weak self] in self?.metadataPassCount += 1 }
            model.clusteringDidRunForTesting = { [weak self] in self?.placeClusteringCount += 1 }
        #endif
        let covered = await input.indexedAssetCount()
        guard !Task.isCancelled else { return false }
        // Publish local metadata first. Place-name requests must not delay the evidence gate and previews.
        await model.refresh(
            sections: input.sections, timelineRevision: input.revision, favoriteUIDs: input.favorites,
            coordinates: input.coordinates, snapshot: input.snapshot, indexedAssetCount: { covered },
            search: nil, includeVisualConcepts: false,
            metadataOnly: SmartSearchDiscoveryModel.visualConceptsAvailable(input.snapshot),
            locationEvidence: input.locationEvidence, warmPreviews: warmer
        )
        guard !Task.isCancelled else { return false }
        if model.lastRefreshWaitsForPlaces {
            waitingForPlaceKey = input.contentKey
            return false
        }
        guard SmartSearchDiscoveryModel.visualConceptsAvailable(input.snapshot), covered > 0,
            let searchEvidence = input.searchEvidence
        else {
            if !SmartSearchDiscoveryModel.visualConceptsAvailable(input.snapshot)
                || !previous.forYou.contains(where: { $0.kind == .concept })
                || previous.computedContent != model.computedContent
            {
                present(model)
                // Metadata-only startup is not a completed visual presentation to persist.
                if model.lastRefreshCompleted { return await persistCompletedSuggestions(input) }
            }
            return true
        }
        if evidenceKey != input.visualKey {
            do {
                PhotoDiagnostics.shared.emitDebug("SearchSuggestions", ["event": "evidenceScanStarted"])
                let fresh = try await searchEvidence()
                guard !Task.isCancelled, self.input?.visualKey == input.visualKey,
                    SmartSearchDiscoveryModel.visualConceptsAvailable(self.input?.snapshot),
                    permitsRefresh(runtimeState.snapshot()), self.input?.libraryIsSettled == true
                else { return false }
                evidence = fresh
                evidenceKey = input.visualKey
                PhotoDiagnostics.shared.emitDebug(
                    "SearchSuggestions", ["event": "evidenceScanCompleted", "assets": "\(fresh.scannedUIDs.count)"])
            } catch is CancellationError {
                return false
            } catch {
                PhotoDiagnostics.shared.increment("ml.suggestions.evidenceBatchFailed")
                return false
            }
        }
        guard let evidence else { return false }
        let replacesEmptyPreviews = !previous.forYou.contains {
            !$0.representativeUIDs.isEmpty || $0.kind == .concept || $0.kind == .place || $0.kind == .placeSeason
        }
        await model.refresh(
            sections: input.sections, timelineRevision: input.revision, favoriteUIDs: input.favorites,
            coordinates: input.coordinates, snapshot: input.snapshot, indexedAssetCount: { covered },
            search: Self.conceptSearch(in: evidence),
            allowsRepresentative: { evidence.scannedUIDs.contains($0) },
            previewsDidPublish: {
                // First usable previews need not wait for geocoding. Keep existing places even without preview photos.
                guard replacesEmptyPreviews, !Task.isCancelled, self.input?.contentKey == input.contentKey,
                    self.permitsRefresh(self.runtimeState.snapshot()),
                    model.forYou.contains(where: { !$0.representativeUIDs.isEmpty })
                else { return }
                self.present(model)
            },
            locationEvidence: input.locationEvidence, warmPreviews: warmer
        )
        guard !Task.isCancelled else { return false }
        if model.lastRefreshWaitsForPlaces {
            waitingForPlaceKey = input.contentKey
            return false
        }
        guard model.lastRefreshCompleted else { return false }
        present(model)
        return await persistCompletedSuggestions(input)
    }

    private static func conceptSearch(in evidence: MLSearchBatchResults) -> MLSearchConceptDiscovery.Search {
        let matchesByPrompt = Dictionary(
            uniqueKeysWithValues: evidence.results.map { ($0.queryText, $0.results.map(\.uid)) })
        return { prompt, limit in
            guard let matches = matchesByPrompt[prompt] else { throw MLSmartSearchQueryError.unavailable }
            return Array(matches.prefix(max(0, limit)))
        }
    }

    deinit {
        task?.cancel()
        observer?.cancel()
        cacheTask?.cancel()
        firstPaintTask?.cancel()
        firstPaintSaveTask?.cancel()
        firstPaintCheckTask?.cancel()
    }
}
