import Foundation
import PhotosCore

public enum MLSmartSearchQueryError: Error, Equatable {
    /// Smart Search is disabled, has no active model, or has no indexed coverage yet.
    case unavailable
    /// The model epoch changed while the query was in flight; the result was discarded.
    case staleEpoch
}

/// Disposition of an OS-granted catch-up window over the existing indexing loop.
public enum MLBackgroundProcessingResult: Sendable, Equatable {
    case complete
    case deferred
    case cancelled
}

/// The single universal Smart Search lifecycle: one state machine, one implementation of
/// enable/disable, model selection, download, verification, activation, indexing, switching
/// and purge for every Apple platform. Platform code renders snapshots and calls intents;
/// it never makes lifecycle decisions.
///
/// Durability model:
/// - Installations are transactional (see `MLModelInstaller`).
/// - Multi-step operations (switch, purge) journal a `pendingOperation` before mutating
///   shared state and complete it on the next `start()` after a crash.
/// - Vectors are keyed by `MLModelDescriptor`, so even an interrupted cleanup can never make
///   an old epoch queryable: queries always use the active descriptor.
public actor MLSmartSearchLifecycle {
    public struct Configuration: Sendable {
        /// Delay before re-attempting indexing after a pass ends with transient failures.
        public var indexRetryDelay: Duration
        typealias RetryTime = @Sendable () -> ContinuousClock.Instant
        var retryNow: RetryTime = { .now }
        /// Fallback cadence for rechecking a closed indexing gate. Hosts wake the loop when a change can open the gate
        /// (`noteConditionsChanged`), so this only covers an opening that no host reports.
        public var closedGateRecheckDelay: Duration
        /// Minimum download-fraction change worth emitting to observers.
        public var downloadProgressStep: Double
        /// Maximum native Vision work in one scheduling turn.
        public var nativeAnalysisQuantumAssets: Int
        /// Maximum semantic work in one scheduling turn.
        public var semanticQuantumAssets: Int
        /// Minimum interval between foreground catalog checks.
        public var catalogRefreshInterval: Duration

        public init(
            indexRetryDelay: Duration = .seconds(120),
            closedGateRecheckDelay: Duration = .seconds(30),
            downloadProgressStep: Double = 0.01,
            nativeAnalysisQuantumAssets: Int = 32,
            semanticQuantumAssets: Int = 128,
            catalogRefreshInterval: Duration = .seconds(15 * 60)
        ) {
            self.indexRetryDelay = indexRetryDelay
            self.closedGateRecheckDelay = closedGateRecheckDelay
            self.downloadProgressStep = downloadProgressStep
            self.nativeAnalysisQuantumAssets = max(1, nativeAnalysisQuantumAssets)
            self.semanticQuantumAssets = max(1, semanticQuantumAssets)
            self.catalogRefreshInterval = max(.zero, catalogRefreshInterval)
        }
    }

    public struct Dependencies: Sendable {
        public var catalog: MLModelCatalog
        public var catalogProvider: any MLModelCatalogProvider
        public var layout: MLModelInstallLayout
        public var stateStore: any MLSmartSearchStateStore
        public var installer: MLModelInstaller
        public var storeProvider: any MLIndexStoreProvider
        public var runtimeProvider: any MLSmartSearchRuntimeProvider
        /// The host's atomic library inventory. Startup hydration is explicitly non-authoritative
        /// so a transient empty timeline can never erase a completed index.
        public var assetsProvider: @Sendable () async -> MLAssetInventorySnapshot
        /// Creates the one native-analysis runtime for this account session. It is recreated after
        /// a full disable/purge so no closed SQLite handle can survive re-enabling Smart Search.
        public var nativeSearchFactory: (@Sendable () async -> (any MLNativeSearchServing)?)?
        /// Product-visible native search backends supported by this composition. This is separate
        /// from the live runtime so the shared UI doesn't flicker or hide OCR while the native
        /// index is being opened behind the resource coordinator.
        public var advertisedNativeSearchBackends: Set<MLSearchBackend>

        public var runtime: LibraryRuntimeState
        public var governor: any MLIndexingGovernor
        /// Cross-feature admission owner for model loading, inference and indexing quanta.
        /// Network downloads remain governed by their transport and never hold a heavy permit.
        public var resourceCoordinator: LibraryResourceCoordinator
        /// `false` in Release builds: developer-only catalog entries cannot be listed,
        /// selected, or activated.
        public var allowsDeveloperModels: Bool
        /// Core-level gate. Hosts may omit UI, but lifecycle work is independently blocked here so
        /// a platform cannot accidentally activate an unsupported or unlicensed feature.
        public var featureAvailability: AppFeatureAvailability
        /// Adapter-injected sustained-work envelope. Scheduling and ramp state remain Core-owned.
        public var indexingCapacityProfile: MLIndexingCapacityProfile
        /// Shared adapter caches outlive individual native/semantic sessions.
        public var releaseDerivedResources: @Sendable () async -> Void
        public var suggestionCache: MLSearchSuggestionCache?
        /// The people of the library; nil in a composition without them.
        public var faces: FaceIndex?

        public init(
            catalog: MLModelCatalog,
            catalogProvider: (any MLModelCatalogProvider)? = nil,
            layout: MLModelInstallLayout,
            stateStore: any MLSmartSearchStateStore,
            installer: MLModelInstaller,
            storeProvider: any MLIndexStoreProvider,
            runtimeProvider: any MLSmartSearchRuntimeProvider,
            assetsProvider: @escaping @Sendable () async -> MLAssetInventorySnapshot,
            nativeSearchFactory: (@Sendable () async -> (any MLNativeSearchServing)?)? = nil,
            advertisedNativeSearchBackends: Set<MLSearchBackend> = [],
            governor: any MLIndexingGovernor,
            runtime: LibraryRuntimeState = .shared,
            resourceCoordinator: LibraryResourceCoordinator = .shared,
            allowsDeveloperModels: Bool,
            featureAvailability: AppFeatureAvailability = .available,
            indexingCapacityProfile: MLIndexingCapacityProfile = .constrained,
            releaseDerivedResources: @escaping @Sendable () async -> Void = {},
            suggestionCache: MLSearchSuggestionCache? = nil,
            faces: FaceIndex? = nil
        ) {
            self.catalog = catalog
            self.catalogProvider = catalogProvider ?? StaticMLModelCatalogProvider(catalog)
            self.layout = layout
            self.stateStore = stateStore
            self.installer = installer
            self.storeProvider = storeProvider
            self.runtimeProvider = runtimeProvider
            self.assetsProvider = assetsProvider
            self.nativeSearchFactory = nativeSearchFactory
            self.advertisedNativeSearchBackends = advertisedNativeSearchBackends
            self.governor = governor
            self.runtime = runtime
            self.resourceCoordinator = resourceCoordinator
            self.allowsDeveloperModels = allowsDeveloperModels
            self.featureAvailability = featureAvailability
            self.indexingCapacityProfile = indexingCapacityProfile
            self.releaseDerivedResources = releaseDerivedResources
            self.suggestionCache = suggestionCache
            self.faces = faces
        }
    }

    private let deps: Dependencies
    private let configuration: Configuration
    private var catalog: MLModelCatalog {
        didSet {
            if oldValue.faceModel != catalog.faceModel {
                lastFaceStep = nil
                faceWorkPending = true
                notifyPeople()
            }
        }
    }

    private var persistent = MLSmartSearchPersistentState()
    private var phase: MLSmartSearchPhase = .disabled
    private var indexingState: MLSmartSearchIndexingState = .idle
    private var session: (any MLSmartSearchSession)?
    private var nativeSearch: (any MLNativeSearchServing)?
    private var openingNative = false
    /// The collections confirmed by the current native runtime.
    private var smartCollections: [SmartCollectionID] = []
    private var nativeParallelismRamp: MLNativeParallelismRamp
    private var activeModel: MLInstalledModel?
    /// Bumped on every activation/deactivation; in-flight queries from an older generation
    /// discard their results.
    private var sessionGeneration: UInt64 = 0

    private struct SimilarPhotosQuery: Equatable {
        let uid: PhotoUID
        let library: UUID
        let session: UInt64
        let index: MLSearchSuggestionCacheIdentity
    }

    private var lastSimilarPhotos: (query: SimilarPhotosQuery, answer: [PhotoUID])?
    /// Retires every first-paint lease when a purge removes the record, also when Smart Search was already off and
    /// the search state stays the same. Every other removal changes the search state, which ends the lease too.
    private var firstPaintGeneration: UInt64 = 0
    /// First-paint reads that arrived before `start()` restored the saved state.
    private var stateRestoreWaiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG
        private var stateRestoreWaiterAddedForTesting: (@Sendable () -> Void)?
        func onStateRestoreWaiterForTesting(_ added: @escaping @Sendable () -> Void) {
            stateRestoreWaiterAddedForTesting = added
        }
    #endif
    private var lastCoverage = MLIndexCoverage(total: 0, indexed: 0, permanentlyUnindexable: 0)
    private var lastNativeProgress: MLDerivedPipelineProgress?
    private var lastFaceStep: FaceIndex.Step?
    private var inventoryKnown = false
    private var faceWorkPending = true
    private struct Retry {
        let deadline: ContinuousClock.Instant
        let failure: MLSmartSearchFailure?
        let wake: UInt64?
        func isDue(_ now: ContinuousClock.Instant, _ generation: UInt64) -> Bool {
            deadline <= now || wake.map { $0 != generation } == true
        }
    }
    private var nativeRetry: Retry?
    private var semanticRetry: Retry?
    private var semanticUnavailableAssetUIDs: Set<PhotoUID> = []
    /// The library generation that `semanticUnavailableAssetUIDs` covers; each pass then adds its new failures.
    private var semanticUnavailableLibraryGeneration: UInt64?
    private var nativeUnavailableAssetUIDs: Set<PhotoUID> = []
    private var libraryGeneration: UInt64 = 0
    private var peopleInventoryCache: (inventory: MLAssetInventorySnapshot, photos: Set<PhotoUID>)?
    private var peopleRevision = MLNameRevision() {
        didSet { oldValue.invalidate() }
    }
    private var personAccess: [FacePersonID: MLNameRevision] = [:]
    private var visibilityRevision = MLNameRevision() {
        didSet { oldValue.invalidate() }
    }
    private var semanticIndexedLibraryGeneration: UInt64?
    private var nativeIndexedLibraryGeneration: UInt64?
    /// The last authoritative inventory whose native work was enqueued, even while other stages still run.
    private var enqueuedInventory: MLAssetInventorySnapshot?
    /// Last authoritative inventory whose semantic store reconciliation committed. The snapshot
    /// shares its immutable UID buffer with the source universe, so retaining it does not copy the
    /// library. A new descriptor or source epoch deliberately falls back to one durable store scan.
    private var semanticReconciliationBaseline:
        (
            descriptor: MLModelDescriptor,
            inventory: MLAssetInventorySnapshot
        )?
    private var lastEmittedDownloadFraction: Double = -1
    private var lastCatalogRefreshAt: ContinuousClock.Instant?
    /// A verified catalog is present: a read in this process or the last verified copy on disk.
    private var isCatalogVerified = false
    private var catalogRefreshTask: Task<Void, Never>?
    private var storageRecoveryTask: Task<Void, Never>?
    private var activationGeneration: UInt64 = 0
    /// The preferred languages of a switch-on that waits for the model list; a retry resumes it, and turning
    /// Smart Search off before the list arrives drops it.
    private var pendingRecommendedEnable: [String]?
    /// Orders switch-on and switch-off intents: hosts number them, and an older one than the last applied one is
    /// ignored, because separate intent tasks may reach the actor in any order.
    private var startIntentSequence: UInt64 = 0
    private var faceIntent: UInt64 = 0
    /// A failed off keeps the saved choice visible, but a later master start cannot grant it.
    private var faceSaveFailed = false
    private var stoppingFaces: Task<Void, Never>?
    private var recommendedStartTask: Task<Void, Never>?
    /// The model whose download runs now, so choosing another first model can stop it.
    private var hostedDownloads: [UUID: (generation: UInt64, owner: Task<MLModelInstallRecord, Error>)] = [:]
    /// Revisions whose download failed verification. Only a tap fetches one of them again.
    private var rejectedDownloads: [MLModelInstaller.InstallDestinationKey: MLSmartSearchFailure] = [:]

    private var indexTask: Task<Void, Never>?
    private var indexTaskID: UUID?
    private var activationTasks: [UUID: Task<Void, Never>] = [:]
    private var indexingExecutionIsAllowed = true
    private var backgroundPassWaiters: [UUID: CheckedContinuation<MLBackgroundProcessingResult, Never>] = [:]
    /// Presentation events are best-effort and never awaited by the indexer. A pass identity
    /// prevents delayed UI work from changing the phase of a later catch-up pass.
    private var activeIndexPassID: UUID?
    private var acceptedIndexProgressSettled = 0
    private var observers: [UUID: AsyncStream<MLSmartSearchSnapshot>.Continuation] = [:]
    private var kickWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var kickTimeoutTasks: [UUID: Task<Void, Never>] = [:]
    /// Monotonic wake token. A library or condition change that arrives during a pass must be
    /// observed before the indexing loop parks after that pass.
    private var kickGeneration: UInt64 = 0
    private var started = false
    private enum Operation: Equatable {
        case unknown
        case purge(saved: Bool)
        case catalog
        case model(MLModelID)
        case importing(MLModelID)
    }
    private var operation: Operation?
    private var catalogRead: UInt64?

    @discardableResult
    private func begin(_ next: Operation?) -> UInt64 {
        activationGeneration &+= 1
        operation = next
        catalogRead = nil
        return activationGeneration
    }

    /// A known permanent runtime failure is not retried by automatic wakeups or repeated intents
    /// during this actor session. The marker is deliberately in-memory: it is not invented
    /// persisted state, and a relaunch gets a chance to recover from a changed environment.
    private struct BlockedRuntimeFailure: Sendable {
        let modelID: MLModelID
        let revision: String
        let failure: MLRuntimeFailure
    }

    private struct ActivationToken: Sendable {
        let generation: UInt64
        let entry: MLModelCatalogEntry
    }
    private var blockedRuntimeFailure: BlockedRuntimeFailure?
    /// Terminal: set by `shutdown()`. Every intent becomes a no-op, so a host tearing the
    /// session down can never race new lifecycle work against its account purge.
    private var isShutDown = false

    public init(
        dependencies: Dependencies,
        configuration: Configuration = Configuration(),
        initiallyAllowsIndexingExecution: Bool = true
    ) {
        self.deps = dependencies
        self.configuration = configuration
        self.catalog = dependencies.catalog
        self.indexingExecutionIsAllowed = initiallyAllowsIndexingExecution
        self.nativeParallelismRamp = MLNativeParallelismRamp(
            ceiling: 1,
            profile: dependencies.indexingCapacityProfile
        )
    }

    // MARK: - Observation

    /// All public reads and edits go through the lifecycle. A pending purge also closes access
    /// when its journal write failed and Settings offers Retry.
    private var allowsSearch: Bool {
        persistent.isEnabled && !isShutDown && persistent.pendingOperation != .purge
    }

    private var faceSession: FaceRecognitionAccess.Session? {
        allowsSearch ? deps.faces?.access.session : nil
    }

    private var allowsPeople: Bool { faceSession != nil }

    public func peopleChanges() async -> AsyncStream<Void>? {
        guard let permission = faceSession else { return nil }
        let changes = await deps.faces?.changes()
        return permission.work.isClosed ? nil : changes
    }

    private func notifyPeople() {
        if let faces = deps.faces { Task { await faces.notifyObservers() } }
    }

    private func readablePeopleRevision() -> MLNameRevision {
        if !peopleRevision.valid { peopleRevision = MLNameRevision() }
        return peopleRevision
    }

    private func access(to person: FacePersonID) -> MLNameRevision {
        if let access = personAccess[person] { return access }
        let access = MLNameRevision()
        personAccess[person] = access
        return access
    }

    private func revokeAllPeopleAccess() {
        for access in personAccess.values { access.invalidate() }
        personAccess.removeAll()
        visibilityRevision = MLNameRevision()
    }

    private func visibility(for people: some Sequence<FacePersonID>) -> PeopleVisibility {
        PeopleVisibility(
            revision: visibilityRevision,
            people: Dictionary(uniqueKeysWithValues: Set(people).map { ($0, access(to: $0)) }))
    }

    private func revokePeopleAccess<IDs: Sequence>(_ people: IDs) where IDs.Element == FacePersonID {
        var revoked = false
        for id in people {
            if let access = personAccess.removeValue(forKey: id) {
                access.invalidate()
                revoked = true
            }
        }
        if revoked { visibilityRevision = MLNameRevision() }
    }

    private func readPeople<Result: Sendable>(
        includeProgress: Bool = false,
        _ read:
            @Sendable (SQLiteFaceStore, MLAssetInventorySnapshot, Set<PhotoUID>, Double?, MLNameRevision)
            throws -> Result
    ) async throws -> Result {
        guard let permission = faceSession, let faces = deps.faces else { throw FaceStoreError.unavailable }
        let session = sessionGeneration
        let library = libraryGeneration
        let model = catalog.faceModel
        let inventory = await deps.assetsProvider()
        guard !permission.work.isClosed, session == sessionGeneration, library == libraryGeneration else {
            throw FaceStoreError.changed
        }
        let photos: Set<PhotoUID>
        if let cached = peopleInventoryCache, cached.inventory == inventory {
            photos = cached.photos
        } else {
            photos = Set(inventory.uidsForFaces)
            peopleInventoryCache = (inventory, photos)
        }
        let currentRevision = readablePeopleRevision()
        let progress = includeProgress ? await faces.progress(for: library, model: model, inventory: inventory) : nil
        guard !permission.work.isClosed, session == sessionGeneration else { throw FaceStoreError.changed }
        let outcome = try await faces.read { store in
            Swift.Result {
                guard !permission.work.isClosed else { throw FaceStoreError.changed }
                try store.observe(currentRevision) { [weak faces] in
                    Task { await faces?.notifyObservers() }
                }
                return try read(store, inventory, photos, progress, currentRevision)
            }
        }
        let current = await deps.assetsProvider()
        guard !permission.work.isClosed, session == sessionGeneration, library == libraryGeneration,
            currentRevision === peopleRevision, currentRevision.valid, model == catalog.faceModel, inventory == current
        else { throw FaceStoreError.changed }
        guard let result = try outcome?.get() else { throw FaceStoreError.unavailable }
        return result
    }

    public func peopleDirectory(retaining previous: PeopleDirectory? = nil) async throws -> PeopleDirectory {
        guard let permission = faceSession else { throw FaceStoreError.unavailable }
        let model = catalog.faceModel
        let status: PeopleDirectory.Availability
        if let model {
            status = await deps.faces?.availability(for: model) ?? .unavailable
        } else {
            status = .unavailable
        }
        let gaveUp = await deps.faces?.gaveUp == true
        guard !permission.work.isClosed, model == catalog.faceModel else { throw FaceStoreError.changed }
        let library = libraryGeneration
        let checkpoint = lastFaceStep?.directoryCheckpoint.map {
            SQLiteFaceStore.DirectoryCheckpoint(library: library, bucket: $0)
        }
        let (answer, newPeople) = try await readPeople(includeProgress: true) {
            store, inventory, photos, progress, revision -> (PeopleDirectory, [FacePersonID]?) in
            let authoritative = inventory.isAuthoritativeForFaces
            let availability = authoritative ? status : .pending
            let confirmedProgress = authoritative ? progress : nil
            let snapshot = try store.directory(
                in: photos, revision: revision, checkpoint: confirmedProgress == nil ? nil : checkpoint)
            if var previous, previous.contentID == snapshot.id, previous.isAuthoritative == authoritative {
                previous.revision = revision
                previous.progress = confirmedProgress
                previous.availability = availability
                return (previous, nil)
            }
            return (
                PeopleDirectory(
                    snapshot.people, progress: confirmedProgress, availability: availability, revision: revision,
                    isAuthoritative: authoritative, contentID: snapshot.id
                ),
                snapshot.people.map(\.id)
            )
        }
        var directory = answer
        // The search is over when the pass only has photos that it has to wait for.
        directory.searching =
            directory.isAuthoritative && !gaveUp && lastFaceStep.map { $0.remaining > $0.deferred } != false
        if let newPeople { directory.visibility = visibility(for: newPeople) }
        return directory
    }

    public func peopleSearchSuggestions(query: String) async throws -> PeopleRead<[PeopleSearchToken]> {
        let access = faceSession?.presentation
        return try await readPeople { store, _, photos, _, revision in
            try PeopleRead(store.nameSuggestions(in: photos, query: query), revision: revision, access: access)
        }
    }

    /// Person and photos are read together. A scope change invalidates both.
    public func personDetail(_ id: FacePersonID) async throws -> PeopleRead<PersonPhotos> {
        try await personDetail(id, includingEmpty: false)
    }

    private func personDetail(_ id: FacePersonID, includingEmpty: Bool) async throws -> PeopleRead<PersonPhotos> {
        guard allowsPeople else { throw FaceStoreError.unavailable }
        let access = access(to: id)
        return try await readPeople { store, inventory, photos, _, revision in
            let minimum = includingEmpty ? 0 : 1
            let candidate = try store.persons(minimumPhotos: minimum, in: photos, matching: id).first
            guard candidate?.areDetailsUnreadable != true else { throw FaceStoreError.unavailable }
            let person = candidate.flatMap { !$0.isHidden && $0.photoCount >= minimum ? $0 : nil }
            return PeopleRead(
                .init(person: person, photos: person?.visiblePhotoUIDs ?? []), revision: revision,
                isAuthoritative: inventory.isAuthoritativeForFaces, access: access)
        }
    }

    public func person(_ id: FacePersonID) async throws -> FacePerson? {
        try await personDetail(id).current?.person
    }

    public func personPhotos(_ id: FacePersonID) async throws -> Set<PhotoUID> {
        try await readPeople { store, _, photos, _, _ in try store.visiblePhotos(of: id, in: photos) }
    }

    public func photoPeople(_ uid: PhotoUID) async throws -> PeopleRead<[FaceInPhoto]> {
        let access = faceSession?.presentation
        var read = try await readPeople { store, inventory, photos, _, revision in
            try PeopleRead(
                photos.contains(uid) ? store.faces(in: uid, complete: true) : [],
                revision: revision, isAuthoritative: inventory.isAuthoritativeForFaces, access: access)
        }
        read.visibility = visibility(for: (read.current ?? []).lazy.map(\.person))
        return read
    }

    public func containsPeopleAnchor(_ face: FaceInPhoto) async throws -> Bool {
        try await readPeople { store, inventory, photos, _, _ in
            guard inventory.isAuthoritativeForFaces else { throw FaceStoreError.changed }
            return try photos.contains(face.face.uid) && store.containsVisibleFace(face)
        }
    }

    public func people(in uid: PhotoUID) async throws -> [FaceInPhoto] {
        try await photoPeople(uid).current ?? []
    }

    public func mergeCandidates(for person: FacePerson) async throws -> PeopleRead<[FacePerson]> {
        let access = faceSession?.presentation
        return try await readPeople { store, _, photos, _, revision in
            try PeopleRead(
                store.mergeCandidates(for: person, among: store.directory(in: photos, revision: revision).people),
                revision: revision, access: access)
        }
    }

    @discardableResult
    public func editPerson(_ edit: PersonEdit, session expected: UUID? = nil) async throws -> PersonCorrection? {
        let session = sessionGeneration
        let library = libraryGeneration
        guard let permission = faceSession, expected == nil || expected == permission.id,
            let faces = deps.faces, let store = await faces.store
        else {
            throw FaceStoreError.unavailable
        }
        let inventory = await deps.assetsProvider()
        guard !permission.work.isClosed, session == sessionGeneration, library == libraryGeneration,
            inventory.isAuthoritativeForFaces
        else { throw FaceStoreError.unavailable }
        // No suspension between validating this library and committing the edit.
        let result = try store.apply(edit, in: Set(inventory.uidsForFaces))
        switch edit {
        case .hide(let person, _, _):
            revokePeopleAccess([person.id])
        case .merge(let people, let winner, _, _, _):
            revokePeopleAccess(people.lazy.map(\.id).filter { $0 != winner })
        case .undo(let correction):
            revokePeopleAccess(correction.affectedPeople.filter { (try? store.permitsPerson($0)) != true })
        default: break
        }
        if result?.canUndo == true || result == nil {
            peopleRevision = MLNameRevision()
            notifyPeople()
        }
        return result
    }

    public func currentSnapshot() -> MLSmartSearchSnapshot { makeSnapshot() }

    package var restoredEnablement: Bool? {
        guard started, operation != .unknown, !isShutDown, persistent.pendingOperation != .purge else { return nil }
        return persistent.isEnabled
    }

    /// Reading completed suggestions requires no model inference or automatic-work permit.
    /// The durable index generation survives relaunch; the separate session generation fences writes.
    public func suggestionCacheAccess() -> MLSearchSuggestionCacheAccess? {
        guard let cache = deps.suggestionCache, let identity = suggestionCacheIdentity() else { return nil }
        let generation = sessionGeneration
        let data: Data?
        do {
            data = try cache.load(identity: identity)
        } catch {
            PhotoDiagnostics.shared.increment("ml.suggestions.cacheReadFailed")
            data = nil
        }
        return MLSearchSuggestionCacheAccess(
            data: data,
            isCurrent: { [weak self] in
                await self?.suggestionCacheLeaseIsCurrent(identity: identity, generation: generation) == true
            },
            save: { [weak self] payload in
                guard let self else { throw CancellationError() }
                try await self.saveSuggestionCache(payload, identity: identity, generation: generation)
            }
        )
    }

    /// The first-paint record needs neither a model session nor a catalog read, so a cold start can read it at once.
    /// It is available only after the saved state is restored and while no purge or model switch is journaled:
    /// until then the record could belong to data that is being deleted. The lease names the current search state
    /// and stays current only while that state lasts, so a record is never shown or written for another state.
    /// A lease for a write does not read the record.
    public func firstPaintAccess(readsRecord: Bool = true) async -> MLSearchFirstPaintAccess? {
        guard let cache = deps.suggestionCache else { return nil }
        // A read that comes before the start waits for the saved state, never for the network or a model.
        if !started, !isShutDown {
            await withCheckedContinuation { continuation in
                stateRestoreWaiters.append(continuation)
                #if DEBUG
                    stateRestoreWaiterAddedForTesting?()
                #endif
            }
        }
        guard firstPaintLeaseIsAllowed() else { return nil }
        let generation = firstPaintGeneration
        let state = firstPaintState()
        var data: Data?
        if readsRecord {
            do {
                data = try cache.loadFirstPaint()
            } catch {
                PhotoDiagnostics.shared.increment("ml.suggestions.firstPaintReadFailed")
            }
        }
        return MLSearchFirstPaintAccess(
            data: data, state: state,
            isCurrent: { [weak self] in
                await self?.firstPaintLeaseIsCurrent(generation: generation, state: state) == true
            },
            save: { [weak self] payload in
                guard let self else { throw CancellationError() }
                try await self.saveFirstPaint(payload, generation: generation, state: state)
            }
        )
    }

    /// A first-paint record exists only for a model that was activated: the scheduler writes it after a completed
    /// result, which needs a model session. A selection that never activated (`activatedRevision == nil`) changes
    /// without a journal and without removing the record, because no record can exist for it, and a lease for it
    /// refuses the write of a result that a session did not compute. A switch that returns to an earlier state
    /// (A to B to A on the same revision) makes the state equal again; the switch cleanup bumps the generation
    /// so an earlier lease stays retired.
    private func firstPaintState() -> MLSearchFirstPaintState {
        MLSearchFirstPaintState(
            isEnabled: persistent.isEnabled, selectedModelID: persistent.selectedModelID,
            activatedRevision: persistent.activatedRevision, activatedDescriptor: persistent.activatedDescriptor)
    }

    private func firstPaintLeaseIsAllowed() -> Bool {
        started && !isShutDown && !Task.isCancelled && operation != .unknown && persistent.pendingOperation == nil
    }

    private func firstPaintLeaseIsCurrent(generation: UInt64, state: MLSearchFirstPaintState) -> Bool {
        generation == firstPaintGeneration && state == firstPaintState() && firstPaintLeaseIsAllowed()
    }

    private func saveFirstPaint(_ data: Data, generation: UInt64, state: MLSearchFirstPaintState) throws {
        try Task.checkCancellation()
        guard firstPaintLeaseIsCurrent(generation: generation, state: state), let cache = deps.suggestionCache
        else { throw MLSmartSearchQueryError.staleEpoch }
        try cache.saveFirstPaint(data)
    }

    private func suggestionCacheIdentity() -> MLSearchSuggestionCacheIdentity? {
        guard started, !isShutDown, !Task.isCancelled, operation != .unknown, persistent.pendingOperation == nil else {
            return nil
        }
        guard persistent.isEnabled && persistent.selectedModelID != nil else {
            return MLSearchSuggestionCacheIdentity(
                descriptor: nil, modelRevision: nil, indexGeneration: nil, visualSearchEnabled: false)
        }
        guard session != nil, let activeModel, activeModel.entry.id == persistent.selectedModelID,
            let store = deps.storeProvider.openStore()
        else { return nil }
        let generation = store.generation(for: activeModel.entry.descriptor)
        return MLSearchSuggestionCacheIdentity(
            descriptor: activeModel.entry.descriptor, modelRevision: activeModel.record.revision,
            indexGeneration: generation, visualSearchEnabled: true)
    }

    private func suggestionCacheLeaseIsCurrent(
        identity: MLSearchSuggestionCacheIdentity, generation: UInt64
    ) -> Bool {
        generation == sessionGeneration && identity == suggestionCacheIdentity()
    }

    private func saveSuggestionCache(
        _ data: Data, identity: MLSearchSuggestionCacheIdentity, generation: UInt64
    ) throws {
        try Task.checkCancellation()
        guard suggestionCacheLeaseIsCurrent(identity: identity, generation: generation),
            let cache = deps.suggestionCache
        else { throw MLSmartSearchQueryError.staleEpoch }
        try cache.save(data, identity: identity)
    }

    /// Snapshot stream; yields the current state immediately, then every transition.
    public func snapshots() -> AsyncStream<MLSmartSearchSnapshot> {
        AsyncStream { continuation in
            let id = UUID()
            observers[id] = continuation
            continuation.yield(makeSnapshot())
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeObserver(id) }
            }
        }
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    private func emit() {
        observeStorageWhileBlocked()
        let snapshot = makeSnapshot()
        for continuation in observers.values {
            continuation.yield(snapshot)
        }
    }

    private func makeSnapshot() -> MLSmartSearchSnapshot {
        let state: MLSmartSearchIndexingState
        if !persistent.isEnabled {
            state = .idle
        } else if let failure = nativeRetry?.failure ?? semanticRetry?.failure {
            state = .failed(failure)
        } else if case .ready = indexingState, hasUnknownWork {
            state = .waiting(aggregateProgress())
        } else {
            state = indexingState
        }
        let servesVisualQueries = persistent.isEnabled && session != nil && lastCoverage.indexed > 0
        var snapshot = MLSmartSearchSnapshot(
            isSupported: deps.featureAvailability == .available,
            isEnabled: persistent.isEnabled,
            removal: operation == .unknown ? .unknown : persistent.pendingOperation == .purge ? .pending : .none,
            switching: persistent.pendingOperation != nil,
            hasRestoredState: started && operation != .unknown,
            smartCollections: persistent.isEnabled && persistent.pendingOperation != .purge ? smartCollections : [],
            selectedModelID: persistent.selectedModelID,
            phase: phase,
            online: deps.runtime.snapshot().network.isReachable,
            installedModelBytes: activeModel?.record.installedByteCount ?? 0,
            hasActivatedModel: persistent.activatedRevision != nil,
            isStartPending: pendingRecommendedEnable != nil,
            startIntent: startIntentSequence,
            hasVerifiedCatalog: isCatalogVerified,
            mlFeature: catalog.mlFeature(.smartSearch),
            availableModels: catalog.selectableEntries(
                allowsDeveloperModels: deps.allowsDeveloperModels, keeping: persistent.selectedModelID),
            isSearchAvailable: servesVisualQueries
                || (persistent.isEnabled && nativeSearch != nil && (lastNativeProgress?.completed ?? 0) > 0),
            indexingState: state,
            // A journaled model change or purge retires the session before it closes.
            visualSession: servesVisualQueries && persistent.pendingOperation == nil ? sessionGeneration : nil
        )
        snapshot.nativeResultsGeneration = lastNativeProgress?.generation
        snapshot.hasEnqueuedInventory = enqueuedInventory != nil
        snapshot.faceIntent = faceIntent
        snapshot.faceRecognitionEnabled = persistent.faceRecognitionEnabled == true
        snapshot.faceSaveFailed = faceSaveFailed
        snapshot.faceAccess = faceSession
        return snapshot
    }

    // MARK: - Startup / recovery

    /// Restore persisted state, finish any journaled operation, and resume work. Idempotent.
    public func start() async {
        guard !isShutDown, !started || operation == .unknown else { return }
        started = true
        guard deps.featureAvailability == .available else {
            phase = .disabled
            emit()
            resumeStateRestoreWaiters()
            return
        }
        await restoreAndResume()
    }

    private func restoreAndResume() async {
        do {
            let stored = try deps.stateStore.load()
            persistent = stored ?? .init()
            operation = nil
            resumeStateRestoreWaiters()
        } catch {
            operation = .unknown
            phase = .failed(.init(kind: .storage, isRetryable: false, debugDescription: String(describing: error)))
            resumeStateRestoreWaiters()
            emit()
            return
        }
        if persistent.pendingOperation == .purge {
            operation = .purge(saved: true)
            await performPurge()
            return
        }
        // Publish the saved choice before any work can suspend.
        restoreFaceRecognition()
        phase = persistent.isEnabled ? .selectingModel : .disabled
        indexingState = persistent.isEnabled && nativeStartPending ? .waiting(aggregateProgress()) : .idle
        emit()
        let generation = begin(.catalog)
        if persistent.isEnabled {
            await activateNativeSearch()
            guard selectionIsCurrent(generation) else { return }
            startIndexingLoopIfAvailable()
            startCatalogRefreshLoopIfNeeded()
            await prepare(intent: .automatic, refresh: true)
        } else {
            // While off only Settings may start a network request.
            if let cached = await deps.catalogProvider.cachedCatalog(), !isSuperseded(generation), !isCatalogVerified {
                catalog = cached
                isCatalogVerified = true
                emit()
            }
            if !isSuperseded(generation) { operation = nil }
        }
    }

    private func resumeStateRestoreWaiters() {
        let waiters = stateRestoreWaiters
        stateRestoreWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Resume the saved intent before considering a fresh activation.
    private func prepare(intent: LibraryWorkIntent, refresh: Bool = false, localOnly: Bool = false) async {
        let generation = activationGeneration
        var local = localOnly
        if refresh {
            let success = await readCatalog(required: true)
            guard selectionIsCurrent(generation) else { return }
            if !success {
                guard persistent.pendingOperation == nil, !Task.isCancelled else { return }
                local = true
            }
        }
        if case .switchModel(let from, let to) = persistent.pendingOperation {
            phase = .switchingModel(to: to)
            emit()
            guard
                await completeSwitchCleanup(
                    from: from, to: to, descriptor: persistent.activatedDescriptor, expectedGeneration: generation)
            else { return }
        }
        guard selectionIsCurrent(generation), !Task.isCancelled else { return }
        guard let id = persistent.selectedModelID else {
            if !local { enterModelSelection() }
            return
        }
        operation = .model(id)
        await activateSelectedModel(intent: intent, localOnly: local)
    }

    /// Stops new work, awaits active tasks, releases model resources, and closes storage.
    /// Call this before account purge or sign-out so no task retains files in the search root.
    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true
        storageRecoveryTask?.cancel()
        storageRecoveryTask = nil
        revokeFaceRecognition()
        resumeStateRestoreWaiters()
        begin(nil)
        recommendedStartTask?.cancel()
        await stoppingFaces?.value
        await stopActivations()
        await stopCatalogRefreshLoop()
        await stopIndexing()
        await teardownSession()
        await shutdownNativeSearch()
        deps.storeProvider.closeStore()
        for continuation in observers.values {
            continuation.finish()
        }
        observers = [:]
    }

    // MARK: - Intents

    /// Saving this preference never starts Smart Search.
    func setFaceRecognition(_ enabled: Bool, intent: UInt64) async {
        guard intent > faceIntent else { return }
        let missedTap = intent > faceIntent &+ 1
        faceIntent = intent
        guard restoredEnablement != nil, deps.featureAvailability == .available else {
            emit()
            return
        }
        // A later on may arrive before the preceding off. Never reuse that earlier permission.
        if !enabled || missedTap { revokeFaceRecognition() }
        let saved = persistState(faceRecognition: enabled)
        if let stop = stoppingFaces {
            emit()
            await stop.value
            guard intent == faceIntent else { return }
            stoppingFaces = nil
        }
        guard saved, restoredEnablement != nil else { return }
        if enabled {
            restoreFaceRecognition()
            if allowsPeople { await deps.faces?.open() }
            guard intent == faceIntent, restoredEnablement != nil else { return }
        }
        emit()
        kick()
        if allowsSearch { startIndexingLoopIfAvailable() }
    }

    private func restoreFaceRecognition() {
        guard allowsSearch, !faceSaveFailed, persistent.faceRecognitionEnabled == true else { return }
        deps.faces?.access.enable()
        faceWorkPending = true
    }

    private func revokeFaceRecognition() {
        let work = deps.faces?.access.revoke()
        peopleInventoryCache = nil
        peopleRevision = MLNameRevision()
        revokeAllPeopleAccess()
        guard let faces = deps.faces, let work else { return }
        lastFaceStep = nil
        faceWorkPending = false
        switch indexingState {
        case .idle, .failed: break
        case .indexing, .waiting, .ready:
            let progress = aggregateProgress()
            indexingState = progress.isComplete ? .ready(progress) : .waiting(progress)
        }
        stoppingFaces = Task {
            await work.closeAdmissionAndJoin()
            await faces.stopRecognition()
        }
    }

    /// Turns Smart Search on with the model that suits the device language, without asking first. The model
    /// list loads first when needed. The person can choose another model at once, also while the first one
    /// downloads. Returns at once whether the switch-on was accepted; `isStartPending` shows it until Smart
    /// Search is on, the model list failed, or no model suits.
    @discardableResult
    public func enableRecommended(preferredLanguages: [String], intent: UInt64) -> Bool {
        guard intent > startIntentSequence else { return false }
        startIntentSequence = intent
        stopWaitingRecommendedStart()
        guard started, !isShutDown, deps.featureAvailability == .available, !persistent.isEnabled,
            persistent.pendingOperation == nil, operation != .unknown, isNotPaused
        else {
            // The snapshot carries the applied intent, so the host stops showing the refused switch-on.
            emit()
            return false
        }
        begin(.catalog)
        pendingRecommendedEnable = preferredLanguages
        emit()
        recommendedStartTask = Task { await self.startRecommended(intent: intent) }
        return true
    }

    /// Turning the switch off before Smart Search started drops that start.
    public func cancelRecommendedEnable(intent: UInt64) {
        guard intent > startIntentSequence else { return }
        startIntentSequence = intent
        let wasPending = pendingRecommendedEnable != nil
        stopWaitingRecommendedStart()
        pendingRecommendedEnable = nil
        if wasPending, !persistent.isEnabled {
            begin(nil)
            phase = .disabled
        }
        emit()
    }

    /// A newer intent stops a switch-on that still waits for the model list, so its late failure cannot
    /// overwrite a newer state. A start past the list owns a download and keeps running.
    private func stopWaitingRecommendedStart() {
        guard pendingRecommendedEnable != nil else { return }
        recommendedStartTask?.cancel()
    }

    /// Waits for a switch-on that `enableRecommended` accepted, including its first model activation.
    func awaitRecommendedStart() async {
        await recommendedStartTask?.value
    }

    private func startRecommended(intent: UInt64, work: LibraryWorkIntent = .userInitiated) async {
        guard let preferredLanguages = pendingRecommendedEnable else { return }
        // The built-in catalog has no download plans, so a fresh signed catalog is required once.
        guard intent == startIntentSequence, !Task.isCancelled else { return }
        let catalogIsFresh =
            lastCatalogRefreshAt.map { $0.duration(to: .now) < configuration.catalogRefreshInterval } ?? false
        if !catalogIsFresh {
            // A failed list stays visible with a retry that resumes this switch-on.
            guard await readCatalog(required: true) else { return }
        }
        // A cancelled start belongs to an intent or Retry that replaced it, even when its list request succeeded.
        guard !isShutDown, !Task.isCancelled, !persistent.isEnabled, startIntentSequence == intent,
            pendingRecommendedEnable != nil
        else { return }
        pendingRecommendedEnable = nil
        guard isNotPaused else {
            phase = .disabled
            emit()
            return
        }
        let choices = catalog.selectableEntries(allowsDeveloperModels: deps.allowsDeveloperModels)
            .filter { $0.releaseTrack == .production }
        guard
            let model = MLModelRecommendation.recommendedModel(
                among: choices, preferredLanguages: preferredLanguages)
        else {
            phase = .disabled
            emit()
            return
        }
        await enable(with: model.id, intent: work)
    }

    /// Turns Smart Search on with the chosen model: native analysis starts at once, and the model
    /// downloads, installs and indexes afterwards. When Smart Search is already on, this switches
    /// to `id` instead.
    public func enable(with id: MLModelID, intent: LibraryWorkIntent = .userInitiated) async {
        guard started, !isShutDown, deps.featureAvailability == .available else { return }
        guard !persistent.isEnabled else {
            await select(id, intent: intent)
            return
        }
        guard persistent.pendingOperation == nil, operation != .unknown, isNotPaused,
            let target = catalog.entry(for: id), isSelectable(target)
        else { return }
        // A failed first write leaves the switch off. Only a new tap can start the search.
        guard persistState(.init(isEnabled: true, selectedModelID: id)) else { return }
        restoreFaceRecognition()
        begin(.model(id))
        blockedRuntimeFailure = nil
        startCatalogRefreshLoopIfNeeded()
        // Publish the intent before native setup can suspend. Settings must never look idle
        // while the first download is about to start.
        phase =
            target.isDownloadable
            ? .downloading(MLModelTransferProgress(bytesReceived: 0, totalBytes: target.downloadPlan?.totalByteCount))
            : .notInstalled(downloadable: false)
        emit()
        let generation = activationGeneration
        await activateNativeSearch(intent: intent)
        guard selectionIsCurrent(generation) else { return }
        startIndexingLoopIfAvailable()
        if target.isDownloadable, canPrepare(intent), installedRecord(for: target) == nil {
            guard await downloadAndInstall(target, expectedGeneration: generation, intent: intent) != nil,
                selectionIsCurrent(generation)
            else { return }
        }
        await activateSelectedModel(intent: intent)
    }

    /// Turns Smart Search off and deletes every model, index and derived artifact on this device.
    public func disableAndPurge() async {
        guard !isShutDown else { return }
        await performPurge()
    }

    /// Select a model. The same selection is a no-op; another model runs the transactional switch,
    /// retires the old epoch, activates the new model, and starts a clean reindex.
    public func select(_ id: MLModelID, intent: LibraryWorkIntent = .userInitiated) async {
        // A journaled switch whose cleanup failed must finish first (Retry); a choice now would overwrite it.
        guard !isShutDown, persistent.isEnabled, persistent.pendingOperation == nil, id != persistent.selectedModelID,
            let target = catalog.entry(for: id), isSelectable(target)
        else { return }

        let selectionGeneration = begin(.model(id))
        phase = .switchingModel(to: id)
        emit()
        blockedRuntimeFailure = nil
        await retireSupersededDownloads(keeping: selectionGeneration)
        guard selectionIsCurrent(selectionGeneration) else { return }

        let previousID = persistent.selectedModelID
        let startsWithoutActiveModel = persistent.activatedRevision == nil || previousID == nil
        var next = persistent
        next.selectedModelID = id
        next.activatedRevision = nil
        if startsWithoutActiveModel {
            next.activatedDescriptor = nil
            guard persistState(next) else { return }
        }
        guard canPrepare(intent) else {
            deferPreparation()
            return
        }
        if installedRecord(for: target) == nil {
            guard target.isDownloadable else {
                if startsWithoutActiveModel {
                    // The replaced selection never activated: no index to remove, only its files.
                    if let previousID, previousID != id, let previousEntry = catalog.entry(for: previousID) {
                        await deps.installer.uninstall(previousEntry)
                    }
                    guard selectionIsCurrent(selectionGeneration) else { return }
                    phase = .notInstalled(downloadable: false)
                    emit()
                    startIndexingLoopIfAvailable()
                    return
                }
                // Keep the current model active.
                phase = .failed(
                    MLSmartSearchFailure(
                        kind: .download,
                        isRetryable: false,
                        debugDescription: "no hosted artifact for \(id.rawValue)"
                    ))
                emit()
                return
            }
            guard await downloadAndInstall(target, expectedGeneration: selectionGeneration, intent: intent) != nil
            else { return }
        }

        guard selectionIsCurrent(selectionGeneration) else { return }

        // Keep the active descriptor until the switch commits.
        next.pendingOperation = .switchModel(from: previousID, to: id)
        guard persistState(next) else { return }
        phase = .switchingModel(to: id)
        emit()
        // Retire the old epoch, commit the journal, then activate the new epoch from a clean slate.
        // Keep this ordered and idempotent so it also serves crash recovery.
        await stopActivations()
        guard selectionIsCurrent(selectionGeneration) else { return }
        await stopIndexing()
        guard selectionIsCurrent(selectionGeneration) else { return }
        await teardownSession()
        guard selectionIsCurrent(selectionGeneration) else { return }
        await prepare(intent: intent)
        #if DEBUG
            await selectionCompletionGate?()
        #endif
    }

    private func enterModelSelection() {
        operation = nil
        phase = .selectingModel
        emit()
        startIndexingLoopIfAvailable()
    }

    private func selectionIsCurrent(_ generation: UInt64) -> Bool {
        !isShutDown && persistent.isEnabled && activationGeneration == generation
    }

    public func retry() async {
        guard makeSnapshot().canRetry else { return }
        await resume(intent: .userInitiated)
    }

    private func resume(intent: LibraryWorkIntent) async {
        guard !isShutDown, !Task.isCancelled else { return }
        if persistent.pendingOperation == .purge {
            if case .failed = phase { await performPurge() }
            return
        }
        if operation == .unknown {
            await restoreAndResume()
            return
        }
        guard !phase.isBusy, activationTasks.isEmpty, hostedDownloads.isEmpty, catalogRead == nil else { return }
        guard case .failed(let failure) = phase else { return }
        if pendingRecommendedEnable != nil {
            begin(.catalog)
            await startRecommended(intent: startIntentSequence, work: intent)
            return
        }
        if case .model(let id) = operation, id != persistent.selectedModelID, persistent.pendingOperation == nil {
            await select(id, intent: intent)
            return
        }
        if failure.kind == .storage || failure.kind == .insufficientStorage, persistent.pendingOperation == nil,
            !persistState()
        {
            return
        }
        begin(operation)
        if failure.kind == .insufficientStorage, failure.requiredBytes != nil {
            phase = .preparingModel
            emit()
        }
        startCatalogRefreshLoopIfNeeded()
        await prepare(intent: intent, refresh: failure.kind == .catalog)
    }

    #if DEBUG
        /// Test seam: runs after a developer artifact copy returns and before its result is applied.
        private var developerInstallContinuationGate: (@Sendable () async -> Void)?

        func setDeveloperInstallContinuationGate(_ gate: (@Sendable () async -> Void)?) {
            developerInstallContinuationGate = gate
        }

        /// Test seam: holds selection ownership after activation while the index may finish.
        private var selectionCompletionGate: (@Sendable () async -> Void)?

        func setSelectionCompletionGate(_ gate: (@Sendable () async -> Void)?) {
            selectionCompletionGate = gate
        }
    #endif

    /// Install a developer-provided local model artifact for `id` (developer environments
    /// only). The artifact is hashed, staged and installed with the same guarantees as a
    /// download.
    public func installDeveloperModel(from artifactDirectory: URL, for id: MLModelID) async {
        // A journaled switch whose cleanup failed finishes first; its failure and Retry stay visible.
        guard !isShutDown,
            deps.allowsDeveloperModels,
            persistent.isEnabled,
            persistent.pendingOperation == nil,
            let entry = catalog.entry(for: id)
        else { return }
        let generation = begin(.importing(id))
        await retireSupersededDownloads(keeping: generation)
        guard selectionIsCurrent(generation) else { return }
        phase = .installing
        emit()
        let installResult: Result<MLModelInstallRecord, any Error>
        do {
            installResult = .success(
                try await deps.installer.installFromLocalArtifact(entry, artifactDirectory: artifactDirectory))
        } catch {
            installResult = .failure(error)
        }
        #if DEBUG
            await developerInstallContinuationGate?()
        #endif
        // The copy runs outside this actor. Turning Smart Search off meanwhile supersedes the install:
        // it must neither re-enable Smart Search nor leave an orphaned model.
        guard !isShutDown, persistent.isEnabled, persistent.pendingOperation != .purge
        else {
            // Uninstall is idempotent. A running purge may already have passed its own delete.
            if case .success = installResult, !isShutDown {
                await deps.installer.uninstall(entry)
            }
            return
        }
        guard selectionIsCurrent(generation) else { return }
        if case .failure(let error) = installResult {
            phase = .failed(
                MLSmartSearchFailure(
                    kind: .installation,
                    isRetryable: false,
                    debugDescription: String(describing: error)
                ))
            emit()
            return
        }
        if persistent.selectedModelID == id {
            operation = .model(id)
            blockedRuntimeFailure = nil
            await activateSelectedModel(intent: .userInitiated)
        } else {
            await select(id)
        }
    }

    /// The host's library changed (new or deleted assets): schedule an indexing catch-up.
    public func noteLibraryChanged() {
        libraryGeneration &+= 1
        peopleInventoryCache = nil
        peopleRevision = MLNameRevision()
        lastFaceStep = nil
        inventoryKnown = false
        faceWorkPending = true
        notifyPeople()
        enqueuedInventory = nil
        if !smartCollections.isEmpty { emit() }
        kick()
    }

    public func noteConditionsChanged() async {
        kick()
        await wake()
    }

    private func observeStorageWhileBlocked() {
        guard case .failed(let failure) = phase, failure.kind == .insufficientStorage,
            failure.requiredBytes != nil, !isShutDown
        else {
            storageRecoveryTask?.cancel()
            storageRecoveryTask = nil
            return
        }
        guard storageRecoveryTask == nil else { return }
        let samples = deps.runtime.storageCapacitySamples()
        storageRecoveryTask = Task { [weak self] in
            defer { samples.finish() }
            for await available in samples.stream {
                guard let self, !Task.isCancelled else { return }
                if await self.resumeAfterStorageSample(available, finish: samples.finish) { return }
            }
        }
    }

    private func resumeAfterStorageSample(_ available: Int64, finish: @Sendable () -> Void) async -> Bool {
        guard !Task.isCancelled, case .failed(let failure) = phase, failure.kind == .insufficientStorage,
            let required = failure.requiredBytes, available >= required,
            canPrepare(.automatic), canTransfer(.automatic)
        else { return false }
        finish()
        storageRecoveryTask = nil
        await resume(intent: .automatic)
        observeStorageWhileBlocked()
        return true
    }

    public func observeConnectionInSettings() async {
        var last = deps.runtime.snapshot()
        for await update in deps.runtime.updates() where update.network != last.network {
            let previous = last
            last = update
            guard !Task.isCancelled else { return }
            if !previous.network.isReachable && update.network.isReachable
                || !previous.permitsAutomaticModelTransfer && update.permitsAutomaticModelTransfer
            {
                Task { await noteSettingsVisible() }
            } else if case .failed = phase {
                emit()
            }
        }
    }

    public func noteSettingsVisible() async {
        if !started {
            await start()
            guard !persistent.isEnabled, operation == nil else { return }
        }
        await wake(settings: true)
    }

    private func wake(settings: Bool = false) async {
        guard started, !isShutDown, !Task.isCancelled else { return }
        if operation == .unknown || persistent.pendingOperation == .purge {
            await resume(intent: .automatic)
            return
        }
        if nativeStartPending, nativeRetry == nil, persistent.isEnabled, persistent.pendingOperation == nil,
            activationTasks.isEmpty, canPrepare(.automatic)
        {
            await activateNativeSearch()
        }
        guard deps.featureAvailability == .available, catalogRead == nil else { return }
        if case .failed(let failure) = phase, persistent.isEnabled || pendingRecommendedEnable != nil,
            failure.isRetryable || failure.kind == .storage
        {
            emit()
            // A file that failed verification waits for a tap. Only the catalog fetch below may replace it.
            if failure.kind != .verification {
                guard canPrepare(.automatic), !failure.needsNetwork || canTransfer(.automatic) else { return }
                await resume(intent: .automatic)
                return
            }
        }
        if case .notInstalled(downloadable: true) = phase, case .model(let id) = operation,
            persistent.isEnabled, activationTasks.isEmpty, hostedDownloads.isEmpty, canPrepare(.automatic)
        {
            if id != persistent.selectedModelID {
                await select(id, intent: .automatic)
            } else {
                begin(operation)
                await prepare(intent: .automatic)
            }
            return
        }
        if settings, persistent.isEnabled, !phase.isBusy, session == nil, isCatalogVerified,
            persistent.pendingOperation == nil, activationTasks.isEmpty, hostedDownloads.isEmpty,
            canPrepare(.automatic),
            case .notInstalled = phase
        {
            begin(operation)
            await prepare(intent: .automatic, localOnly: true)
            guard case .notInstalled = phase else { return }
        }
        await refreshCatalogIfDue(whileOff: settings)
    }

    /// Platform hosts grant execution time, not a second indexer. Closing the opportunity joins
    /// the current quantum without disabling Smart Search or discarding its durable progress.
    public func setIndexingExecutionAllowed(_ allowed: Bool) async {
        guard !isShutDown else { return }
        indexingExecutionIsAllowed = allowed
        if !allowed {
            indexTask?.cancel()
            await stopActivations()
            await stopIndexing()
        }
        // A foreground transition may arrive while the cancelled quantum is draining.
        if indexingExecutionIsAllowed {
            if phase == .notInstalled(downloadable: true) || phase.failure != nil {
                await wake()
                startIndexingLoopIfAvailable()
            } else if persistent.isEnabled, activationTasks.isEmpty, hostedDownloads.isEmpty, catalogRead == nil,
                persistent.pendingOperation == nil, !phase.isBusy || phase == .preparingModel,
                phase == .preparingModel || (session == nil && nativeSearch == nil)
                    || (persistent.selectedModelID != nil && session == nil)
            {
                let generation = activationGeneration
                _ = beginActivation { [self] in await prepareSelectedModel(generation: generation) }
            } else {
                startIndexingLoopIfAvailable()
            }
        } else if persistent.isEnabled {
            indexingState = .waiting(aggregateProgress())
            emit()
        }
    }

    /// Waits for the shared loop to catch up or yield to policy/input availability. Requests
    /// coalesce on that loop; cancellation removes only this waiter, never another owner's work.
    public func performBackgroundCatchUp() async -> MLBackgroundProcessingResult {
        guard !isShutDown, !Task.isCancelled else { return .cancelled }
        guard restoredEnablement != nil, persistent.pendingOperation == nil else { return .deferred }
        guard persistent.isEnabled else { return .complete }
        guard indexingExecutionIsAllowed, hasIndexWork || !activationTasks.isEmpty else { return .deferred }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                backgroundPassWaiters[id] = continuation
                kick()
                startIndexingLoopIfAvailable()
            }
        } onCancel: {
            Task { await self.cancelBackgroundPass(id) }
        }
    }

    private func cancelBackgroundPass(_ id: UUID) {
        backgroundPassWaiters.removeValue(forKey: id)?.resume(returning: .cancelled)
    }

    private func finishBackgroundPasses(_ result: MLBackgroundProcessingResult) {
        let waiters = backgroundPassWaiters.values
        backgroundPassWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: result) }
    }

    /// Release the derived-resource caches and, through the session, the prompt-embedding cache and the model
    /// residency under memory pressure.
    public func releaseMemory() async {
        lastSimilarPhotos = nil
        peopleInventoryCache = nil
        await deps.releaseDerivedResources()
        await deps.faces?.releaseMemory()
        await session?.releaseMemory()
    }

    // MARK: - Search

    /// Epoch-guarded semantic query against the active model.
    public func search(
        _ text: String,
        limit: Int = 50
    ) async throws -> MLSearchResults {
        let (results, inventory) = try await guardedQuery { session, _ in
            try await session.search(text, limit: limit, shouldContinue: { true })
        }
        let missing = inventory.missingUIDs(in: results.results.lazy.map(\.uid))
        return MLSearchResults(
            descriptor: results.descriptor,
            queryText: results.queryText,
            results: results.results.filter { !missing.contains($0.uid) },
            durationMs: results.durationMs
        )
    }

    /// The photos most similar to `uid` that `isEligible` accepts, best first. It runs as interactive work like a
    /// typed search, because the coordinator holds all other work back while a photo is on screen. It ends with an error
    /// when critical pressure or a suspension begins.
    public func similarPhotoUIDs(
        to uid: PhotoUID, limit: Int = MLSemanticSearchEngine.similarPhotosLimit,
        isEligible: @escaping @Sendable (PhotoUID) -> Bool
    ) async throws -> [PhotoUID] {
        try await guardedQuery { session, isAdmitted in
            try await session.similarPhotoUIDs(
                to: uid, limit: limit, isEligible: isEligible, shouldContinue: isAdmitted)
        }.answer
    }

    func similarPhotoUIDs(to uid: PhotoUID, in library: TimelineSnapshot) async throws -> [PhotoUID] {
        let query = suggestionCacheIdentity().flatMap { index in
            index.indexGeneration.flatMap { generation in
                generation == 0
                    ? nil
                    : SimilarPhotosQuery(
                        uid: uid, library: library.identity, session: sessionGeneration, index: index)
            }
        }
        let isEligible: @Sendable (PhotoUID) -> Bool = { library.index(of: $0) != nil }
        let cached = lastSimilarPhotos.flatMap { $0.query == query ? $0.answer : nil }
        let restart = ViewerQueryRestart()
        let answer = try await viewerSimilarPhotos(to: uid, isEligible: isEligible, cached: cached, restart: restart)
        try Task.checkCancellation()
        if let query, suggestionCacheLeaseIsCurrent(identity: query.index, generation: query.session) {
            lastSimilarPhotos = (query, answer)
        } else if cached != nil {
            // The index changed while admission was suspended. Read the current index through the same gate.
            return try await viewerSimilarPhotos(to: uid, isEligible: isEligible, cached: nil, restart: restart)
        }
        return answer
    }

    private func viewerSimilarPhotos(
        to uid: PhotoUID, isEligible: @escaping @Sendable (PhotoUID) -> Bool,
        cached: [PhotoUID]?, restart: ViewerQueryRestart
    ) async throws -> [PhotoUID] {
        try await guardedQuery(viewerRestart: restart) { session, isAdmitted in
            try Task.checkCancellation()
            guard isAdmitted() else { throw CancellationError() }
            if let cached { return cached }
            return try await session.similarPhotoUIDs(
                to: uid, limit: MLSemanticSearchEngine.similarPhotosLimit,
                isEligible: isEligible, shouldContinue: isAdmitted)
        }.answer
    }

    /// One restart for the whole viewer lookup, including a fall back from a stale cached answer.
    private final class ViewerQueryRestart {
        var isAvailable = true
    }

    private struct QueryAdmissionInterrupted: Error {}

    private final class QueryAdmissionLoss: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded = false

        var occurred: Bool { lock.withLock { recorded } }

        func record() {
            lock.withLock { recorded = true }
        }
    }

    /// Runs one query that a person waits for, and returns it with the library inventory after it. Results from a
    /// superseded model generation are discarded, never returned. `run` also gets a check whether the coordinator would
    /// still admit the query; the lease itself would yield to the photo on screen.
    private func guardedQuery<Answer: Sendable>(
        viewerRestart: ViewerQueryRestart? = nil,
        _ run: @escaping @Sendable (any MLSmartSearchSession, @escaping @Sendable () -> Bool) async throws -> Answer
    ) async throws -> (answer: Answer, inventory: MLAssetInventorySnapshot) {
        guard !isShutDown, persistent.isEnabled, let session, lastCoverage.indexed > 0 else {
            throw MLSmartSearchQueryError.unavailable
        }
        let generation = sessionGeneration
        let initialInventory = await deps.assetsProvider()
        guard generation == sessionGeneration, !isShutDown else {
            throw MLSmartSearchQueryError.staleEpoch
        }
        let request = LibraryWorkRequest(workload: .mlInference, intent: .interactive, memoryClass: .small)
        let isViewerQuery = viewerRestart != nil
        let runtimeGeneration = deps.runtime.snapshot().generation
        let policy = LibraryResourcePolicy()
        func requestAnswer(canRestart: Bool) async throws -> Answer {
            try await deps.resourceCoordinator.withHeavyPermit(request) { lease in
                if isViewerQuery, lease.currentRuntimeSnapshot().generation != runtimeGeneration {
                    throw MLSmartSearchQueryError.staleEpoch
                }
                let admissionLoss = QueryAdmissionLoss()
                do {
                    return try await run(session) {
                        let snapshot = lease.currentRuntimeSnapshot()
                        let admitted = policy.budget(for: request, snapshot: snapshot).isAdmitted
                        if canRestart, !admitted { admissionLoss.record() }
                        return admitted && (!isViewerQuery || snapshot.generation == runtimeGeneration)
                    }
                } catch is CancellationError where canRestart && !Task.isCancelled && admissionLoss.occurred {
                    throw QueryAdmissionInterrupted()
                }
            }
        }
        let answer: Answer
        do {
            answer = try await requestAnswer(canRestart: viewerRestart?.isAvailable == true)
        } catch is QueryAdmissionInterrupted {
            viewerRestart?.isAvailable = false
            try Task.checkCancellation()
            guard generation == sessionGeneration, !isShutDown, deps.runtime.snapshot().generation == runtimeGeneration
            else { throw MLSmartSearchQueryError.staleEpoch }
            // The coordinator admits the replacement scan. A second interruption ends this viewer request.
            answer = try await requestAnswer(canRestart: false)
        }
        guard generation == sessionGeneration else {
            throw MLSmartSearchQueryError.staleEpoch
        }
        let currentInventory = await deps.assetsProvider()
        guard generation == sessionGeneration, !isShutDown,
            currentInventory.sourceEpoch == initialInventory.sourceEpoch,
            !isViewerQuery || deps.runtime.snapshot().generation == runtimeGeneration
        else { throw MLSmartSearchQueryError.staleEpoch }
        return (answer, currentInventory)
    }

    /// Suggestion prompts share one scan of the active index. The sensitive gate needs a complete result.
    public func searchSuggestionEvidence(forSelectedSuggestion: Bool = false) async throws -> MLSearchBatchResults {
        guard !isShutDown, persistent.isEnabled, let session, lastCoverage.indexed > 0 else {
            throw MLSmartSearchQueryError.unavailable
        }
        let generation = sessionGeneration
        let initialInventory = await deps.assetsProvider()
        guard generation == sessionGeneration, !isShutDown, initialInventory.isAuthoritative else {
            throw MLSmartSearchQueryError.staleEpoch
        }
        let prompts = MLSearchConceptCatalog.suggestionPrompts
        let results = try await deps.resourceCoordinator.withHeavyPermit(
            LibraryWorkRequest(
                workload: .mlInference, intent: forSelectedSuggestion ? .interactive : .automatic,
                memoryClass: .small)
        ) { lease in
            try await session.searchBatch(prompts, limit: 400, shouldContinue: { lease.shouldContinue() })
        }
        let inventory = await deps.assetsProvider()
        guard generation == sessionGeneration, !isShutDown,
            inventory == initialInventory
        else { throw MLSmartSearchQueryError.staleEpoch }
        let missing = inventory.missingUIDs(in: results.results.lazy.flatMap { $0.results.lazy.map(\.uid) })
        return MLSearchBatchResults(
            results: results.results.map { result in
                MLSearchResults(
                    descriptor: result.descriptor, queryText: result.queryText,
                    results: result.results.filter { !missing.contains($0.uid) }, durationMs: result.durationMs)
            },
            scannedUIDs: results.scannedUIDs.intersection(inventory.uids))
    }

    /// Number of assets the active model can answer for; 0 when Smart Search is off or not ready.
    public func semanticIndexedAssetCount() -> Int {
        guard !isShutDown, persistent.isEnabled, session != nil else { return 0 }
        return lastCoverage.indexed
    }

    /// The photos of a collection so far. Throws when the answer is unknown.
    public func smartCollectionContent(for id: SmartCollectionID) async throws -> SmartCollectionContent {
        guard let nativeSearch, smartCollections.contains(id) else { return .loading }
        let inventory = enqueuedInventory
        let generation = libraryGeneration
        let results = try await nativeSearch.smartCollectionResults(for: id)
        let current = await deps.assetsProvider()
        let coversLibrary = inventory == current && generation == libraryGeneration && enqueuedInventory == inventory
        return .photos(
            results?.uids ?? [], isComplete: coversLibrary && (results?.isComplete ?? current.uids.isEmpty))
    }

    public func availableSearchScopes() async -> [MLSearchScope] {
        var backends = deps.advertisedNativeSearchBackends
        if persistent.isEnabled, session != nil, lastCoverage.indexed > 0 {
            backends.insert(.semantic)
        }
        if let nativeSearch {
            backends.formUnion(await nativeSearch.availableBackends())
        }
        // Advertised backends describe device capability, not the index contents. The OCR scope is
        // offered only after the current library's text index holds at least one committed entry.
        if await nativeSearch?.hasIndexedTextEntries() != true {
            backends.subtract([.recognizedText, .documentText])
        }
        return MLSearchScopePolicy.availableScopes(for: backends)
    }

    /// Shared query path for every host. Independent score spaces are fused by stable rank only;
    /// semantic similarity and token-match counts are never added or compared.
    public func searchUIDs(
        _ text: String,
        scope: MLSearchScope = .all,
        limit: Int = 50
    ) async throws -> [PhotoUID] {
        try await queryMatches(text, scope: scope, limit: limit).current.rankedUIDs
    }

    func nameMatches(for text: String, ordinary: PhotoSearchMatches) async throws -> MLQueryMatches {
        let names = try await readNames(for: text)
        return MLQueryMatches(matches: ordinary.including(people: names.photos), names: names.revision)
    }

    private func readNames(for text: String) async throws -> (photos: [PhotoUID], revision: MLNameRevision) {
        try await readPeople { store, inventory, _, _, revision in
            let people = inventory.isAuthoritativeForFaces ? try store.photos(ofPeopleNamed: text) : []
            return (inventory.faceUIDs(matching: people), revision)
        }
    }

    func queryMatches(
        _ text: String, scope: MLSearchScope, limit: Int, includeNames: Bool = true
    ) async throws -> MLQueryMatches {
        guard !isShutDown, persistent.isEnabled, limit > 0 else {
            throw MLSmartSearchQueryError.unavailable
        }
        let generation = sessionGeneration
        let permission = faceSession
        let initialInventory = await deps.assetsProvider()
        guard generation == sessionGeneration, !isShutDown else {
            throw MLSmartSearchQueryError.staleEpoch
        }
        let semanticRequested = scope == .all || scope == .semantic
        let nativeRequested = scope == .all || scope == .text || scope == .documents || scope == .barcodes
        var semanticUIDs: [PhotoUID] = []
        var nativeUIDs: [PhotoUID] = []
        var hasBackend = false

        var semanticFailure: (any Error)?
        if semanticRequested, session != nil, lastCoverage.indexed > 0 {
            do {
                semanticUIDs = try await search(text, limit: limit).results.map(\.uid)
                hasBackend = true
            } catch {
                guard scope == .all, !(error is CancellationError),
                    error as? MLSmartSearchQueryError != .staleEpoch
                else { throw error }
                semanticFailure = error
            }
        }
        if nativeRequested, let nativeSearch {
            let backends = await nativeSearch.availableBackends()
            let scopedBackends: Set<MLSearchBackend> =
                switch scope {
                case .all: backends
                case .text: [.recognizedText, .documentText]
                case .documents: [.documentText]
                case .barcodes: [.barcodePayload]
                case .semantic, .similar: []
                }
            if !backends.isDisjoint(with: scopedBackends) {
                hasBackend = true
                nativeUIDs = await nativeSearch.search(text, scope: scope, limit: limit)
            }
        }
        let names =
            includeNames && scope == .all && permission?.work.isClosed == false
            ? try? await readNames(for: text) : nil
        let currentInventory = await deps.assetsProvider()
        guard generation == sessionGeneration, allowsSearch,
            currentInventory.sourceEpoch == initialInventory.sourceEpoch
        else { throw MLSmartSearchQueryError.staleEpoch }
        try Task.checkCancellation()
        // A name finds every active photo of its person in library order, beyond the ranked candidate limit.
        let people =
            names.flatMap {
                $0.revision.valid ? currentInventory.faceUIDs(matching: Set($0.photos)) : nil
            } ?? []
        if let semanticFailure, people.isEmpty && nativeUIDs.isEmpty { throw semanticFailure }
        // A picked person can still be searched by filename when no ranking model is configured.
        guard hasBackend || !people.isEmpty || (!includeNames && scope == .all && persistent.selectedModelID == nil)
        else {
            throw MLSmartSearchQueryError.unavailable
        }
        let ranked =
            scope == .all
            ? MLSearchRankFusion.interleaved([semanticUIDs, nativeUIDs], limit: limit)
            : Array((semanticRequested ? semanticUIDs : nativeUIDs).prefix(limit))
        let missing = currentInventory.missingUIDs(in: ranked)
        let ordinary = PhotoSearchMatches(rankedUIDs: ranked.filter { !missing.contains($0) })
        return MLQueryMatches(
            matches: ordinary.including(people: people), names: people.isEmpty ? nil : names?.revision)
    }

    func pickedPersonMatches(
        _ person: FacePersonID, words: String, scope: MLSearchScope, limit: Int,
        ordinary: PhotoSearchMatches? = nil, retaining previous: MLPeopleQueryFilter? = nil
    ) async throws -> MLQueryMatches? {
        guard let permission = faceSession else { return nil }
        let inventory = await deps.assetsProvider()
        guard !permission.work.isClosed else { return nil }
        guard inventory.isAuthoritativeForFaces else { throw MLPeopleMembershipPending() }
        let detail: PeopleRead<PersonPhotos>
        do {
            detail = try await personDetail(person, includingEmpty: previous?.permitsRetaining(person) == true)
        } catch FaceStoreError.changed {
            throw MLPeopleMembershipPending()
        }
        if detail.isRevoked { return nil }
        guard detail.isAuthoritative, let membership = detail.current else { throw MLPeopleMembershipPending() }
        guard membership.person != nil else { return nil }

        let ranked =
            words.isEmpty || ordinary != nil
            ? nil : try? await queryMatches(words, scope: scope, limit: limit, includeNames: false)
        let matches = ordinary ?? ranked?.current ?? PhotoSearchMatches(rankedUIDs: [])
        let current = await deps.assetsProvider()
        guard allowsPeople, inventory == current, detail.current != nil else { throw MLPeopleMembershipPending() }
        return MLQueryMatches(matches: matches, names: nil, person: .init(terms: words, membership: detail))
    }

    // MARK: - Activation

    /// Own the complete preparation, stale-result disposal and publication, not just the
    /// framework load. Shutdown/purge can then join without leaving a late open store/model.
    private func beginActivation(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task {
            await operation()
            activationTasks.removeValue(forKey: id)
            guard activationTasks.isEmpty else { return }
            kick()
            if !Task.isCancelled { startIndexingLoopIfAvailable() }
            if indexTask == nil {
                finishBackgroundPasses(Task.isCancelled ? .cancelled : .deferred)
            }
        }
        activationTasks[id] = task
        return task
    }

    private func awaitActivation(_ operation: @escaping @Sendable () async -> Void) async {
        guard !isShutDown, !Task.isCancelled else { return }
        let task = beginActivation(operation)
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func stopActivations() async {
        let tasks = Array(activationTasks.values)
        for task in tasks { task.cancel() }
        for download in hostedDownloads.values { download.owner.cancel() }
        // Installer children are deliberately coalesced, not cancelled by a single caller.
        // This lifecycle-wide stop owns every installation, so cancel them before joining callers.
        await deps.installer.cancelAllInstalls()
        await deps.faces?.cancelInstallation()
        for task in tasks { await task.value }
    }

    /// The signed catalog does not pause Smart Search. A pause stops a new activation and a model download; it never
    /// stops a running index and never deletes data.
    private var isNotPaused: Bool {
        catalog.mlFeature(.smartSearch) == .available
    }

    /// A model may be chosen now in this environment: developer environments see every entry; release
    /// environments require the production track AND a product-usable license. Retired models are never chosen anew.
    private func isSelectable(_ entry: MLModelCatalogEntry) -> Bool {
        !entry.isRetired && canKeepUsing(entry)
    }

    /// The selected model keeps working in this environment, also after the catalog retired it.
    private func canKeepUsing(_ entry: MLModelCatalogEntry) -> Bool {
        catalog.isUsable(entry, allowsDeveloperModels: deps.allowsDeveloperModels)
    }

    /// Native Apple analysis is the zero-download baseline. It is activated independently from
    /// semantic model selection so OCR/barcode search can index and serve on its own.
    private func activateNativeSearch(intent: LibraryWorkIntent = .automatic) async {
        await awaitActivation { [self] in await prepareNativeSearch(intent: intent) }
    }

    private func prepareNativeSearch(intent: LibraryWorkIntent = .automatic) async {
        guard !isShutDown, !Task.isCancelled, persistent.isEnabled else { return }
        // Names are readable at once, also before a model or an indexing permit exists.
        let generation = activationGeneration
        if allowsPeople { await deps.faces?.open() }
        guard selectionIsCurrent(generation), !Task.isCancelled, nativeSearch == nil, !openingNative,
            nativeRetry == nil, let nativeSearchFactory = deps.nativeSearchFactory, canPrepare(intent)
        else { return }
        openingNative = true
        defer { openingNative = false }
        let created: (any MLNativeSearchServing)?
        do {
            created = try await deps.resourceCoordinator.withHeavyPermit(
                LibraryWorkRequest(workload: .mlModelLoading, intent: intent, memoryClass: .medium)
            ) { _ in await nativeSearchFactory() }
        } catch { return }
        guard selectionIsCurrent(generation), !Task.isCancelled else {
            await created?.shutdown()
            return
        }
        guard let created else {
            nativeRetry = storageFailure("native analysis store unavailable")
            emit()
            return
        }
        let createdProgress = await created.progress()
        let createdCeiling = await created.maximumConcurrentAssets()
        let createdCollections = await created.smartCollections()
        guard selectionIsCurrent(generation), !Task.isCancelled else {
            await created.shutdown()
            return
        }
        nativeSearch = created
        smartCollections = createdCollections
        lastNativeProgress = createdProgress
        nativeParallelismRamp = MLNativeParallelismRamp(ceiling: createdCeiling, profile: deps.indexingCapacityProfile)
        nativeIndexedLibraryGeneration = nil
        enqueuedInventory = nil
        indexingState = .indexing(aggregateProgress())
        // Publish restored OCR availability before catalog or semantic startup can suspend.
        emit()
    }

    private var hasIndexWork: Bool {
        session != nil || nativeSearch != nil || deps.faces != nil || nativeRetry != nil
    }

    private func startIndexingLoopIfAvailable() {
        guard !isShutDown, indexingExecutionIsAllowed, indexTask == nil, activationTasks.isEmpty,
            persistent.pendingOperation == nil, phase != .preparingModel, hasIndexWork
        else { return }
        startIndexingLoop()
    }

    private func isCurrent(_ token: ActivationToken) -> Bool {
        !Task.isCancelled && selectionIsCurrent(token.generation) && persistent.selectedModelID == token.entry.id
            && catalog.entry(for: token.entry.id) == token.entry
    }

    private func installedRecord(for entry: MLModelCatalogEntry) -> MLModelInstallRecord? {
        if let plan = entry.downloadPlan {
            return deps.installer.installedRecord(for: entry, revision: plan.revision)
        }
        return deps.installer.anyInstalledRecord(for: entry)
    }

    private func canPrepare(_ intent: LibraryWorkIntent) -> Bool {
        intent == .userInitiated || (indexingExecutionIsAllowed && deps.governor.permitsPreparation(in: deps.runtime))
    }

    private func deferPreparation() {
        phase = .notInstalled(downloadable: true)
        emit()
    }

    private func canTransfer(_ intent: LibraryWorkIntent) -> Bool {
        let runtime = deps.runtime.snapshot()
        return runtime.network.isReachable && (intent == .userInitiated || runtime.permitsAutomaticModelTransfer)
    }

    private func activateSelectedModel(intent: LibraryWorkIntent, localOnly: Bool = false) async {
        let generation = activationGeneration
        await awaitActivation { [self] in
            await prepareSelectedModel(intent: intent, localOnly: localOnly, generation: generation)
        }
    }

    private func prepareSelectedModel(
        intent: LibraryWorkIntent = .automatic, localOnly: Bool = false, generation: UInt64
    ) async {
        guard selectionIsCurrent(generation), !Task.isCancelled, persistent.pendingOperation == nil else { return }
        await prepareNativeSearch(intent: intent)
        guard selectionIsCurrent(generation), !Task.isCancelled else { return }
        guard let selectedID = persistent.selectedModelID, let entry = catalog.entry(for: selectedID),
            canKeepUsing(entry)
        else {
            if !localOnly { enterModelSelection() }
            return
        }
        let token = ActivationToken(generation: generation, entry: entry)
        let previousModel = activeModel?.entry.id == selectedID ? activeModel : nil
        guard canPrepare(intent) else {
            if !localOnly { deferPreparation() }
            return
        }
        var record = installedRecord(for: entry)
        if record == nil, localOnly { return }
        if record == nil, entry.downloadPlan != nil {
            record = await downloadAndInstall(
                entry, preserving: previousModel, expectedGeneration: token.generation, intent: intent)
        }
        guard isCurrent(token) else { return }
        guard let record else {
            if !entry.isDownloadable {
                phase = .notInstalled(downloadable: false)
                emit()
                startIndexingLoopIfAvailable()
            }
            return
        }

        // Model preparation can compile and load Core ML resources. Stop indexing first, but keep
        // the current session alive until the replacement has passed runtime validation.
        await stopIndexing()
        guard isCurrent(token) else { return }
        phase = .preparingModel
        emit()

        guard let store = deps.storeProvider.openStore() else {
            phase = .failed(
                MLSmartSearchFailure(kind: .storage, isRetryable: true, debugDescription: "index store unavailable"))
            emit()
            startIndexingLoopIfAvailable()
            return
        }
        guard isCurrent(token) else { return }

        let installed = MLInstalledModel(
            entry: entry,
            record: record,
            installDirectory: deps.layout.installDirectory(for: entry.id, revision: record.revision),
            runtimeCacheDirectory: deps.layout.runtimeCacheDirectory(
                for: entry.id,
                revision: record.revision
            )
        )
        if let blocked = blockedRuntimeFailure, blocked.modelID == selectedID, blocked.revision == record.revision {
            settle(
                .failed(
                    .init(
                        kind: .modelLoad, isRetryable: blocked.failure.isRetryable,
                        debugDescription: blocked.failure.debugDescription)), preserving: previousModel)
            return
        }
        let governor = deps.governor
        let runtimeProvider = deps.runtimeProvider
        do {
            let newSession = try await deps.resourceCoordinator.withHeavyPermit(
                LibraryWorkRequest(workload: .mlModelLoading, intent: intent, memoryClass: .large)
            ) { _ in
                try await runtimeProvider.makeSession(
                    model: installed,
                    store: store,
                    shouldContinueIndexing: { governor.permitsIndexing() }
                )
            }
            guard isCurrent(token) else {
                await newSession.shutdown()
                return
            }
            let previousRevision = persistent.activatedRevision
            let previousDescriptor = previousModel?.entry.descriptor ?? persistent.activatedDescriptor
            let indexInvalidated =
                previousRevision != nil
                && (previousRevision != record.revision || previousDescriptor != entry.descriptor)
            if indexInvalidated, let previousDescriptor {
                guard store.removeAll(for: previousDescriptor) else {
                    await newSession.shutdown()
                    guard isCurrent(token) else { return }
                    phase = .failed(
                        MLSmartSearchFailure(
                            kind: .storage,
                            isRetryable: true,
                            debugDescription: "index epoch cleanup failed"
                        ))
                    emit()
                    return
                }
                resetSemanticState()
                // Saved rows of the earlier revision or descriptor passed its sensitive-photo check, not this one.
                // The search state names both, so every earlier lease ends here and a record that this removal
                // fails to delete is never read: its state is not the state of the new activation.
                do {
                    try deps.suggestionCache?.removeFirstPaint()
                } catch {
                    PhotoDiagnostics.shared.increment("ml.suggestions.firstPaintRemoveFailed")
                }
            }
            var activated = persistent
            activated.activatedRevision = record.revision
            activated.activatedDescriptor = entry.descriptor
            guard persistState(activated) else {
                await newSession.shutdown()
                if isCurrent(token) { startIndexingLoopIfAvailable() }
                return
            }

            let previousSession = session
            session = newSession
            activeModel = installed
            blockedRuntimeFailure = nil
            sessionGeneration &+= 1
            if let previousSession {
                await previousSession.shutdown()
            }
            guard isCurrent(token) else { return }
            if previousRevision != nil, previousRevision != record.revision {
                await deps.installer.removeInstalledRevisions(
                    of: entry.id,
                    keeping: record.revision
                )
            }
            guard isCurrent(token) else { return }
            operation = nil
            phase = .waiting(lastCoverage)
            indexingState = .waiting(aggregateProgress())
            emit()
            startIndexingLoop()
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(token) else { return }
            let failure = error as? MLRuntimeFailure
            if let failure, failure.isPermanent {
                blockedRuntimeFailure = .init(modelID: selectedID, revision: record.revision, failure: failure)
            }
            settle(
                .failed(
                    .init(
                        kind: .modelLoad, isRetryable: failure?.isRetryable ?? true,
                        debugDescription: failure?.debugDescription ?? String(describing: error))),
                preserving: previousModel)
        }
    }

    /// An automatic update may leave an older revision of the same model serving.
    private func settle(_ outcome: MLSmartSearchPhase, preserving previous: MLInstalledModel?) {
        if previous != nil { operation = nil }
        phase = previous == nil ? outcome : .ready(lastCoverage)
        emit()
        startIndexingLoopIfAvailable()
    }

    private func retireSupersededDownloads(keeping generation: UInt64) async {
        let superseded = hostedDownloads.values.filter { $0.generation != generation }
        for download in superseded { download.owner.cancel() }
        for download in superseded { _ = await download.owner.result }
    }

    private func isSuperseded(_ expectedGeneration: UInt64) -> Bool {
        isShutDown || activationGeneration != expectedGeneration
    }

    /// Download + verify + install `entry`. Returns the record, or `nil` after reporting a
    /// failure phase.
    private func downloadAndInstall(
        _ entry: MLModelCatalogEntry,
        preserving previousModel: MLInstalledModel? = nil,
        expectedGeneration: UInt64, intent: LibraryWorkIntent
    ) async -> MLModelInstallRecord? {
        guard selectionIsCurrent(expectedGeneration) else { return nil }
        guard isNotPaused else {
            settle(.notInstalled(downloadable: false), preserving: previousModel)
            return nil
        }
        let destination = MLModelInstaller.InstallDestinationKey(
            modelID: entry.id, revision: entry.downloadPlan?.revision ?? "")
        if intent == .userInitiated { rejectedDownloads[destination] = nil }
        if let failure = rejectedDownloads[destination] {
            settle(.failed(failure), preserving: previousModel)
            return nil
        }
        guard canPrepare(intent), canTransfer(intent) else {
            if !deps.runtime.snapshot().network.isReachable {
                phase = .failed(.init(kind: .download, isRetryable: true, debugDescription: "offline"))
                emit()
            } else {
                deferPreparation()
            }
            return nil
        }
        phase = .downloading(MLModelTransferProgress(bytesReceived: 0, totalBytes: entry.downloadPlan?.totalByteCount))
        lastEmittedDownloadFraction = -1
        emit()
        let id = UUID()
        let owner = Task<MLModelInstallRecord, Error> { [self, installer = deps.installer] in
            guard !Task.isCancelled, self.selectionIsCurrent(expectedGeneration), self.canPrepare(intent),
                self.canTransfer(intent)
            else { throw CancellationError() }
            return try await installer.install(entry) { [weak self] progress in
                guard let self else { return }
                await self.noteDownloadProgress(progress, expectedGeneration: expectedGeneration)
            }
        }
        hostedDownloads[id] = (expectedGeneration, owner)
        defer { hostedDownloads[id] = nil }
        do {
            let record = try await withTaskCancellationHandler {
                try await owner.value
            } onCancel: {
                owner.cancel()
            }
            try Task.checkCancellation()
            if isSuperseded(expectedGeneration) { return nil }
            phase = .installing
            emit()
            return record
        } catch {
            guard selectionIsCurrent(expectedGeneration) else { return nil }
            let outcome: MLSmartSearchPhase
            if MLModelInstallError.isCancellation(error) {
                outcome = .notInstalled(downloadable: entry.isDownloadable)
            } else {
                let failure = Self.installFailure(error)
                if failure.kind == .verification { rejectedDownloads[destination] = failure }
                outcome = .failed(failure)
            }
            settle(outcome, preserving: previousModel)
            return nil
        }
    }

    private static func installFailure(_ error: any Error) -> MLSmartSearchFailure {
        guard let install = error as? MLModelInstallError else {
            return .init(
                kind: DeviceStorage.isOutOfSpace(error) ? .insufficientStorage : .download,
                isRetryable: true, debugDescription: String(describing: error))
        }
        let kind: MLSmartSearchFailure.Kind
        var requiredBytes: Int64?
        switch install {
        case .insufficientStorage(let required, _):
            kind = .insufficientStorage
            requiredBytes = required
        case .checksumMismatch, .sizeMismatch: kind = .verification
        case .cancelled: kind = .download
        default: kind = .installation
        }
        let policy = FailurePolicy.resolve(
            install.failureCause, situation: .awaitedByPerson, safety: .safeRead, retriesExhausted: true)
        return .init(
            kind: kind, isRetryable: policy.retry != .never, debugDescription: String(describing: error),
            requiredBytes: requiredBytes)
    }

    private func noteDownloadProgress(
        _ progress: MLModelTransferProgress,
        expectedGeneration: UInt64
    ) {
        if isSuperseded(expectedGeneration) { return }
        guard case .downloading = phase else { return }
        let fraction = progress.fraction ?? 0
        if fraction >= 1 {
            phase = .verifying
            emit()
            return
        }
        // Coalesce: only whole steps reach observers, so UI never storms.
        guard fraction - lastEmittedDownloadFraction >= configuration.downloadProgressStep else { return }
        lastEmittedDownloadFraction = fraction
        phase = .downloading(progress)
        emit()
    }

    private func acceptsIndexEvent(
        _ progress: MLIndexProgress,
        generation: UInt64,
        passID: UUID
    ) -> Bool {
        guard operation == nil else { return false }
        guard generation == sessionGeneration, passID == activeIndexPassID else { return false }
        guard let activeModel, progress.descriptor == activeModel.entry.descriptor else { return false }
        switch phase {
        case .preparingModel, .indexing, .waiting, .ready:
            return true
        default:
            // Purge, model switching and failures own their visible phase until settled.
            return false
        }
    }

    private func noteEmbeddingProduced(
        _ progress: MLIndexProgress,
        generation: UInt64,
        passID: UUID
    ) {
        guard acceptsIndexEvent(progress, generation: generation, passID: passID) else { return }
        acceptedIndexProgressSettled = progress.settled
        publishIndexProgress(progress)
    }

    private func noteIndexProgress(
        _ progress: MLIndexProgress,
        generation: UInt64,
        passID: UUID
    ) {
        guard acceptsIndexEvent(progress, generation: generation, passID: passID) else { return }
        guard case .indexing = phase else { return }
        guard progress.settled >= acceptedIndexProgressSettled else { return }
        acceptedIndexProgressSettled = progress.settled
        publishIndexProgress(progress)
    }

    private func publishIndexProgress(_ progress: MLIndexProgress) {
        lastCoverage = MLIndexCoverage(
            total: progress.totalAssets,
            indexed: progress.indexed + progress.alreadyIndexed,
            permanentlyUnindexable: progress.permanentFailure
        )
        phase = .indexing(progress)
        indexingState = .indexing(aggregateProgress())
        emit()
    }

    // MARK: - Indexing loop

    private func startIndexingLoop() {
        guard !isShutDown, persistent.isEnabled, indexingExecutionIsAllowed else { return }
        indexTask?.cancel()
        semanticRetry = nil
        let generation = sessionGeneration
        let id = UUID()
        indexTaskID = id
        indexTask = Task {
            await runIndexingLoop(generation: generation)
            if indexTaskID == id {
                indexTask = nil
                indexTaskID = nil
                activeIndexPassID = nil
                acceptedIndexProgressSettled = 0
                if !backgroundPassIsAwaitingActivation {
                    finishBackgroundPasses(Task.isCancelled ? .cancelled : .deferred)
                }
            }
        }
    }

    private var pendingSearchPasses: (semantic: Bool, native: Bool) {
        (
            session != nil && (!lastCoverage.isComplete || semanticIndexedLibraryGeneration != libraryGeneration),
            nativeSearch != nil
                && (lastNativeProgress?.isComplete != true || nativeIndexedLibraryGeneration != libraryGeneration)
        )
    }

    private func runIndexingLoop(generation: UInt64) async {
        var scheduledLibraryGeneration: UInt64?
        var scheduledInventory = MLAssetInventorySnapshot.hydrating
        var scheduledAssets: [PhotoUID] = []
        var scheduledNativeAssets: [MLPipelineAssetRevision]?
        // Allow one immediate resume per input. A second interruption parks only the affected stage.
        var faceRetry: Retry?
        var nativeInput: PhotoUID?
        var semanticInput: PhotoUID?
        while !Task.isCancelled, !isShutDown,
            generation == sessionGeneration,
            indexingExecutionIsAllowed,
            persistent.isEnabled,
            hasIndexWork
        {
            let observedKickGeneration = kickGeneration
            func recheck(_ interrupted: PhotoUID?, after previous: PhotoUID?) -> Retry? {
                guard let interrupted, interrupted == previous else { return nil }
                return retryAfterWake(observedKickGeneration, delay: configuration.closedGateRecheckDelay)
            }
            let now = configuration.retryNow()
            if nativeRetry?.isDue(now, observedKickGeneration) == true {
                nativeRetry = nil
                if nativeStartPending {
                    await prepareNativeSearch()
                    continue
                }
            }
            if semanticRetry?.isDue(now, observedKickGeneration) == true { semanticRetry = nil }
            let observedLibraryGeneration = libraryGeneration
            let (semanticNeedsPass, nativeNeedsPass) = pendingSearchPasses

            let permission = faceSession
            let faceModel = permission == nil ? nil : catalog.faceModel
            if faceModel == nil { lastFaceStep = nil }
            var analyzeFaces = false
            var faceRest: Duration?
            let faceInventory = deps.faces == nil ? .hydrating : await deps.assetsProvider()
            func currentFaces() -> Bool {
                permission == faceSession && faceTurnIsCurrent(generation, observedLibraryGeneration, faceModel)
            }
            guard currentFaces() else { continue }
            let need = await deps.faces?.need(
                model: faceModel, allowsInstallation: isNotPaused, permitsWork: indexingExecutionIsAllowed,
                library: observedLibraryGeneration, inventory: faceInventory,
                closedGateDelay: configuration.closedGateRecheckDelay,
                admitted: { [deps, indexTask] in
                    permission?.work.isClosed == false && indexTask?.isCancelled == false
                        && deps.governor.permitsPreparation(in: deps.runtime)
                },
                installed: { [weak self] in await self?.kick() })
            guard currentFaces() else { continue }
            faceWorkPending = true
            switch need {
            case .analysis:
                if let faceRetry, !faceRetry.isDue(now, observedKickGeneration) {
                    faceRest = now.duration(to: faceRetry.deadline)
                } else {
                    analyzeFaces = true
                }
            case .rest(let rest): faceRest = rest
            case .deferred(let rest, let step):
                faceRest = rest
                if let step { lastFaceStep = step }
                faceWorkPending = false
            case .removal:
                await deps.faces?.removeMissingPhotos(
                    from: faceInventory, library: observedLibraryGeneration, current: deps.assetsProvider)
                guard currentFaces() else { continue }
                faceRest = .zero
            case .nothing, nil: faceWorkPending = false
            }
            if analyzeFaces, let faceModel, let permission {
                let interrupted = lastFaceStep?.interrupted
                do {
                    try await permission.work.withAdmission { [self] in
                        try await runFaceStep(
                            model: faceModel, inventory: faceInventory, generation: generation,
                            library: observedLibraryGeneration)
                    }
                } catch  where permission.work.isClosed && !Task.isCancelled {
                    continue
                } catch { return }
                guard currentFaces() else { continue }
                faceRetry = recheck(lastFaceStep?.interrupted, after: interrupted)
            }
            func current() -> Bool { indexingTurnIsCurrent(generation, observedLibraryGeneration) }
            if !semanticNeedsPass, !nativeNeedsPass, !analyzeFaces {
                if faceRest == .zero { continue }
                let inventory = await deps.assetsProvider()
                guard current() else { continue }
                inventoryKnown = inventory.isAuthoritative
                let aggregate = aggregateProgress()
                indexingState = aggregate.isComplete ? .ready(aggregate) : .waiting(aggregate)
                if session != nil {
                    updatePhaseFromIndexLoop(aggregate.isComplete ? .ready(lastCoverage) : .waiting(lastCoverage))
                }
                emit()
                await waitForKick(timeout: faceRest, since: observedKickGeneration)
                continue
            }

            guard deps.governor.permitsIndexing() else {
                if let activeModel {
                    refreshCoverageFromStoreCount(descriptor: activeModel.entry.descriptor)
                    updatePhaseFromIndexLoop(.waiting(lastCoverage))
                }
                if let nativeSearch {
                    let progress = await nativeSearch.progress()
                    guard current() else { continue }
                    lastNativeProgress = progress
                }
                indexingState = .waiting(aggregateProgress())
                emit()
                if faceRest == .zero { continue }
                await waitForKick(timeout: configuration.closedGateRecheckDelay, since: observedKickGeneration)
                continue
            }

            if scheduledLibraryGeneration != observedLibraryGeneration {
                let inventory = await deps.assetsProvider()
                guard current() else { continue }
                inventoryKnown = inventory.isAuthoritative
                scheduledInventory = inventory
                scheduledAssets = inventory.uids
                // A partial inventory may add vectors but cannot authorize deletion. Its writes are not
                // represented by the last authoritative delta baseline, so the next complete inventory
                // must re-establish that baseline from the store exactly once.
                if !inventory.isAuthoritative {
                    semanticReconciliationBaseline = nil
                }
                scheduledNativeAssets = nil
                scheduledLibraryGeneration = observedLibraryGeneration
                nativeInput = nil
                semanticInput = nil
            }
            guard generation == sessionGeneration else { return }

            // Native and semantic workloads remain serial.
            let nativeOutcome: MLDerivedPipelinePassOutcome?
            var nativeLeaseDecision: LibraryWorkContinuationDecision?
            if nativeNeedsPass, nativeRetry == nil, let nativeSearch {
                let assets: [MLPipelineAssetRevision]
                if let scheduledNativeAssets {
                    assets = scheduledNativeAssets
                } else {
                    assets = scheduledAssets.compactMap { uid in
                        try? MLPipelineAssetRevision(
                            uid: uid,
                            sourceRevision: "uid-v1:\(uid.volumeID):\(uid.nodeID)"
                        )
                    }
                    scheduledNativeAssets = assets
                }
                let expectedInventory = scheduledInventory
                let allowsDestructiveReconciliation = expectedInventory.isAuthoritative
                let assetsProvider = deps.assetsProvider
                do {
                    let maximumAssets = min(
                        configuration.nativeAnalysisQuantumAssets,
                        deps.indexingCapacityProfile.nativeQuantumAssets
                    )
                    let governor = deps.governor
                    let requestedParallelism = nativeParallelismRamp.currentParallelism
                    let previousSettled = lastNativeProgress?.settled ?? 0
                    let permitRequestedAt = ContinuousClock.now
                    let permitted = try await deps.resourceCoordinator.withHeavyPermit(
                        LibraryWorkRequest(
                            workload: .mlIndexing,
                            intent: .automatic,
                            memoryClass: .medium,
                            demand: LibraryWorkDemand(
                                maximumInternalParallelism: requestedParallelism,
                                maximumItemsPerQuantum: maximumAssets,
                                maximumWallTime: deps.indexingCapacityProfile.automaticTimeSlice
                            )
                        )
                    ) { lease in
                        let startedAt = ContinuousClock.now
                        let runtimeBefore = lease.currentRuntimeSnapshot()
                        let limit = min(maximumAssets, lease.budget.maxItemsPerQuantum)
                        let outcome = await nativeSearch.indexQuantum(
                            assets: assets,
                            libraryGeneration: observedLibraryGeneration,
                            allowsDestructiveReconciliation: allowsDestructiveReconciliation,
                            destructiveReconciliationIsAuthorized: {
                                let current = await assetsProvider()
                                return current.isAuthoritative && current == expectedInventory
                            },
                            maximumAssets: limit,
                            maximumConcurrentAssets: lease.budget.internalParallelism,
                            shouldContinue: {
                                governor.permitsIndexing() && lease.shouldContinue()
                            },
                            observer: MLDerivedPipelineObserver { [weak self] progress in
                                await self?.noteNativeIndexProgress(progress, generation: generation)
                            }
                        )
                        let decision = lease.continuationDecision()
                        Self.emitIndexQuantum(
                            pipeline: "native",
                            parallelism: lease.budget.internalParallelism,
                            assetLimit: limit,
                            processed: max(0, outcome.progress.settled - previousSettled),
                            duration: startedAt.duration(to: ContinuousClock.now),
                            wait: permitRequestedAt.duration(to: startedAt),
                            policyReason: lease.budget.reason,
                            yieldReason: Self.yieldReason(
                                decision,
                                completedReason: String(describing: outcome.reason)
                            ),
                            rampStep: requestedParallelism,
                            runtimeBefore: runtimeBefore,
                            runtimeAfter: lease.currentRuntimeSnapshot()
                        )
                        return (outcome, decision)
                    }
                    nativeOutcome = permitted.0
                    nativeLeaseDecision = permitted.1
                } catch {
                    return
                }
            } else {
                nativeOutcome = nil
            }
            guard generation == sessionGeneration, !Task.isCancelled else { return }

            if let nativeOutcome {
                nativeParallelismRamp.note(
                    nativeQuantumDisposition(
                        outcome: nativeOutcome,
                        leaseDecision: nativeLeaseDecision
                    )
                )
                if nativeOutcome.reason == .storageFailure {
                    nativeRetry = storageFailure("native analysis store unavailable")
                } else {
                    do {
                        let unavailable: Set<PhotoUID> =
                            nativeOutcome.progress.permanentFailure == 0
                            ? [] : try await nativeSearch?.unavailableAssetUIDs() ?? []
                        guard current() else { continue }
                        nativeUnavailableAssetUIDs = unavailable
                        if scheduledInventory.isAuthoritative { enqueuedInventory = scheduledInventory }
                        lastNativeProgress = nativeOutcome.progress
                        // Request cancellation already has its own per-artifact retry in the native runner.
                        let releasedImage = nativeOutcome.cancelledRequest == nil ? nativeOutcome.interrupted : nil
                        nativeRetry = recheck(releasedImage, after: nativeInput)
                        nativeInput = releasedImage
                        if nativeOutcome.reason == .drained, nativeOutcome.progress.isComplete {
                            nativeIndexedLibraryGeneration = observedLibraryGeneration
                        } else if nativeOutcome.reason == .retryPending {
                            nativeRetry = retryAfterWake(observedKickGeneration)
                        }
                    } catch {
                        guard current() else { continue }
                        nativeRetry = storageFailure("native analysis suppression state unavailable")
                    }
                }
            }

            var semanticOutcome: MLIndexPassOutcome?
            var semanticReconciliationFailed = false
            var semanticLeaseDecision: LibraryWorkContinuationDecision?
            if semanticNeedsPass, semanticRetry == nil,
                let session,
                let activeModel,
                deps.governor.permitsIndexing(),
                !Task.isCancelled
            {
                let passID = UUID()
                activeIndexPassID = passID
                acceptedIndexProgressSettled = 0
                let observer = MLIndexPassObserver(
                    embeddingProduced: { [weak self] progress in
                        await self?.noteEmbeddingProduced(progress, generation: generation, passID: passID)
                    },
                    progressUpdated: { [weak self] progress in
                        await self?.noteIndexProgress(progress, generation: generation, passID: passID)
                    }
                )
                let assets = scheduledAssets
                let governor = deps.governor
                let maximumAssets = min(
                    configuration.semanticQuantumAssets,
                    deps.indexingCapacityProfile.semanticQuantumAssets
                )
                let outcome: MLIndexPassOutcome
                do {
                    let permitRequestedAt = ContinuousClock.now
                    let permitted = try await deps.resourceCoordinator.withHeavyPermit(
                        LibraryWorkRequest(
                            workload: .mlIndexing,
                            intent: .automatic,
                            memoryClass: .large,
                            demand: LibraryWorkDemand(
                                maximumInternalParallelism: 1,
                                maximumItemsPerQuantum: maximumAssets,
                                maximumWallTime: deps.indexingCapacityProfile.automaticTimeSlice
                            )
                        )
                    ) { lease in
                        let startedAt = ContinuousClock.now
                        let runtimeBefore = lease.currentRuntimeSnapshot()
                        let limit = min(maximumAssets, lease.budget.maxItemsPerQuantum)
                        let outcome = await session.indexQuantum(
                            assets,
                            libraryGeneration: observedLibraryGeneration,
                            maximumAssets: limit,
                            shouldContinue: {
                                governor.permitsIndexing() && lease.shouldContinue()
                            },
                            observer: observer
                        )
                        let decision = lease.continuationDecision()
                        Self.emitIndexQuantum(
                            pipeline: "semantic",
                            parallelism: 1,
                            assetLimit: limit,
                            processed: outcome.report.total,
                            duration: startedAt.duration(to: ContinuousClock.now),
                            wait: permitRequestedAt.duration(to: startedAt),
                            policyReason: lease.budget.reason,
                            yieldReason: Self.yieldReason(
                                decision,
                                completedReason: outcome.ranToCompletion
                                    ? "completed"
                                    : outcome.report.total >= limit
                                        ? "workQuantumCompleted"
                                        : "policySuspended"
                            ),
                            rampStep: 1,
                            runtimeBefore: runtimeBefore,
                            runtimeAfter: lease.currentRuntimeSnapshot()
                        )
                        return (outcome, decision)
                    }
                    outcome = permitted.0
                    semanticLeaseDecision = permitted.1
                } catch {
                    return
                }
                semanticOutcome = outcome
                if activeIndexPassID == passID { activeIndexPassID = nil }
                acceptedIndexProgressSettled = 0
                guard generation == sessionGeneration, !Task.isCancelled else { return }
                if case .failed = outcome.progress.phase {
                    semanticRetry = storageFailure("semantic index store unavailable")
                    continue
                }
                // The set only suppresses assets with a terminal failure, and each of them is a permanent failure
                // that the pass counts (planned rows plus the ones it persisted). A zero count therefore means an
                // empty set. The two library-wide store queries run once per library generation.
                if outcome.progress.permanentFailure == 0 {
                    semanticUnavailableAssetUIDs = []
                } else if semanticUnavailableLibraryGeneration == observedLibraryGeneration {
                    semanticUnavailableAssetUIDs.formUnion(outcome.newPermanentFailures)
                } else {
                    do {
                        let unavailableAssetUIDs = try await session.permanentlyUnavailableAssetUIDs(scheduledAssets)
                        guard generation == sessionGeneration, !Task.isCancelled else { return }
                        semanticUnavailableAssetUIDs = unavailableAssetUIDs
                    } catch {
                        guard generation == sessionGeneration, !Task.isCancelled else { return }
                        semanticRetry = storageFailure("semantic suppression state unavailable")
                        continue
                    }
                }
                semanticUnavailableLibraryGeneration = observedLibraryGeneration
                lastCoverage = outcome.coverage
                semanticRetry = recheck(outcome.interrupted, after: semanticInput)
                semanticInput = outcome.interrupted
                if outcome.ranToCompletion {
                    if !lastCoverage.isComplete { semanticRetry = retryAfterWake(observedKickGeneration) }
                    let currentInventory = await deps.assetsProvider()
                    guard generation == sessionGeneration, !Task.isCancelled else { return }
                    if scheduledInventory.isAuthoritative,
                        currentInventory.isAuthoritative,
                        currentInventory == scheduledInventory
                    {
                        semanticReconciliationFailed = !reconcileSemanticInventory(
                            scheduledInventory,
                            descriptor: activeModel.entry.descriptor
                        )
                    }
                    if !semanticReconciliationFailed {
                        semanticIndexedLibraryGeneration = observedLibraryGeneration
                    }
                }
            }
            guard generation == sessionGeneration, !Task.isCancelled else { return }

            if semanticReconciliationFailed {
                semanticRetry = storageFailure("semantic reconciliation store unavailable")
                continue
            }

            if (!semanticNeedsPass
                || semanticIndexedLibraryGeneration == observedLibraryGeneration && lastCoverage.isComplete)
                && (!nativeNeedsPass
                    || nativeIndexedLibraryGeneration == observedLibraryGeneration
                        && lastNativeProgress?.isComplete == true)
            {
                continue
            }
            if faceRest == .zero { continue }
            if deps.governor.permitsIndexing(),
                analyzeFaces
                    || nativeOutcome?.reason == .workQuantumCompleted
                    || nativeOutcome?.interrupted != nil
                    || Self.didYield(nativeLeaseDecision)
                    || semanticOutcome.map({
                        !$0.ranToCompletion
                            && ($0.interrupted != nil || Self.didYield(semanticLeaseDecision) || $0.report.total > 0)
                    }) == true
            {
                indexingState = .indexing(aggregateProgress())
                emit()
                // A fair work quantum ended. Re-evaluate priorities immediately rather than
                // presenting a retry wait or sleeping for the transient-failure interval.
                continue
            } else {
                indexingState = .waiting(aggregateProgress())
                if semanticOutcome != nil { updatePhaseFromIndexLoop(.waiting(lastCoverage)) }
                emit()
                let delay =
                    deps.governor.permitsIndexing()
                    ? configuration.indexRetryDelay : configuration.closedGateRecheckDelay
                await waitForKick(timeout: min(delay, faceRest ?? delay), since: observedKickGeneration)
            }
        }
    }

    /// One turn of the face pass.
    private func runFaceStep(
        model: MLModelCatalogEntry, inventory: MLAssetInventorySnapshot, generation: UInt64, library: UInt64
    ) async throws {
        guard let faces = deps.faces else { return }
        let governor = deps.governor
        let maximumPhotos = min(
            configuration.nativeAnalysisQuantumAssets, deps.indexingCapacityProfile.nativeQuantumAssets)
        let current = deps.assetsProvider
        let step = try await deps.resourceCoordinator.withHeavyPermit(
            LibraryWorkRequest(
                workload: .mlIndexing, intent: .automatic, memoryClass: .medium,
                demand: LibraryWorkDemand(
                    maximumInternalParallelism: 1, maximumItemsPerQuantum: maximumPhotos,
                    maximumWallTime: deps.indexingCapacityProfile.automaticTimeSlice))
        ) { lease in
            let limit = min(maximumPhotos, lease.budget.maxItemsPerQuantum)
            return try await faces.runStep(
                model: model, inventory: inventory, libraryGeneration: library, maximumPhotos: limit,
                isCurrent: { [self] in
                    guard await current() == inventory else { return false }
                    return await faceTurnIsCurrent(generation, library, model)
                },
                shouldContinue: { governor.permitsIndexing() && lease.shouldContinue() })
        }
        guard faceTurnIsCurrent(generation, library, model), step != lastFaceStep else { return }
        lastFaceStep = step
        notifyPeople()
    }

    private func indexingTurnIsCurrent(_ generation: UInt64, _ library: UInt64) -> Bool {
        !Task.isCancelled && !isShutDown && indexingExecutionIsAllowed && persistent.isEnabled
            && generation == sessionGeneration && library == libraryGeneration
    }

    private func faceTurnIsCurrent(_ generation: UInt64, _ library: UInt64, _ model: MLModelCatalogEntry?) -> Bool {
        indexingTurnIsCurrent(generation, library) && model == (allowsPeople ? catalog.faceModel : nil)
    }

    /// Keep a storage failure visible while the independent face pass continues.
    private func storageFailure(_ description: String) -> Retry {
        Retry(
            deadline: configuration.retryNow() + configuration.indexRetryDelay,
            failure: .init(kind: .storage, isRetryable: false, debugDescription: description), wake: nil)
    }

    private func retryAfterWake(_ wake: UInt64, delay: Duration? = nil) -> Retry {
        Retry(deadline: configuration.retryNow() + (delay ?? configuration.indexRetryDelay), failure: nil, wake: wake)
    }

    private func nativeQuantumDisposition(
        outcome: MLDerivedPipelinePassOutcome,
        leaseDecision: LibraryWorkContinuationDecision?
    ) -> MLIndexingQuantumDisposition {
        if case .yield(let reason) = leaseDecision {
            return reason == .timeSliceCompleted ? .clean : .resourceYield
        }
        switch outcome.reason {
        case .drained, .workQuantumCompleted:
            return .clean
        case .inputReleased, .policySuspended, .cancelled:
            return .resourceYield
        case .retryPending, .storageFailure:
            return .neutralFailure
        }
    }

    nonisolated private static func emitIndexQuantum(
        pipeline: String,
        parallelism: Int,
        assetLimit: Int,
        processed: Int,
        duration: Duration,
        wait: Duration,
        policyReason: LibraryWorkPolicyReason,
        yieldReason: String,
        rampStep: Int,
        runtimeBefore: LibraryRuntimeSnapshot,
        runtimeAfter: LibraryRuntimeSnapshot
    ) {
        let fields = [
            "pipeline": pipeline,
            "parallelism": "\(parallelism)",
            "assetLimit": "\(assetLimit)",
            "processed": "\(processed)",
            "durationMs": "\(milliseconds(duration))",
            "waitMs": "\(milliseconds(wait))",
            "policyReason": policyReason.rawValue,
            "yieldReason": yieldReason,
            "rampStep": "\(rampStep)",
            "thermalBefore": String(describing: runtimeBefore.thermalLevel),
            "thermalAfter": String(describing: runtimeAfter.thermalLevel),
            "memoryBefore": String(describing: runtimeBefore.memoryBudgetTier),
            "memoryAfter": String(describing: runtimeAfter.memoryBudgetTier),
        ]
        PhotoDiagnostics.shared.emitSupport("MLIndexQuantum", fields)
        PhotoDiagnostics.shared.emitDebug("MLIndexQuantum", fields)
    }

    nonisolated private static func yieldReason(
        _ decision: LibraryWorkContinuationDecision,
        completedReason: String
    ) -> String {
        if case .yield(let reason) = decision { return reason.rawValue }
        return completedReason
    }

    nonisolated private static func didYield(
        _ decision: LibraryWorkContinuationDecision?
    ) -> Bool {
        if case .yield = decision { return true }
        return false
    }

    nonisolated private static func milliseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0, components.attoseconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds)
        let milliseconds = UInt64(components.attoseconds / 1_000_000_000_000_000)
        let (wholeSeconds, overflow) = seconds.multipliedReportingOverflow(by: 1_000)
        guard !overflow else { return UInt64.max }
        let (total, additionOverflow) = wholeSeconds.addingReportingOverflow(milliseconds)
        return additionOverflow ? UInt64.max : total
    }

    private func noteNativeIndexProgress(
        _ progress: MLDerivedPipelineProgress,
        generation: UInt64
    ) {
        guard generation == sessionGeneration, !Task.isCancelled else { return }
        if let current = lastNativeProgress,
            progress.generation < current.generation
                || (progress.generation == current.generation && progress.settled < current.settled)
        {
            return
        }
        lastNativeProgress = progress
        indexingState = .indexing(aggregateProgress())
        emit()
    }

    private var nativeStartPending: Bool { nativeSearch == nil && deps.nativeSearchFactory != nil }

    private var hasUnknownWork: Bool {
        !inventoryKnown || nativeStartPending || (allowsPeople && faceWorkPending)
            || (session == nil && nativeSearch == nil && lastFaceStep == nil)
    }

    private func aggregateProgress() -> MLSmartSearchAggregateProgress {
        let semanticIsActive = persistent.selectedModelID != nil && session != nil
        let semanticTotal = semanticIsActive ? lastCoverage.total : 0
        let semanticSettled =
            !semanticIsActive
            ? 0
            : min(lastCoverage.total, lastCoverage.indexed + lastCoverage.permanentlyUnindexable)
        let semanticUnavailable = semanticIsActive ? lastCoverage.permanentlyUnindexable : 0
        let nativeTotal = nativeSearch == nil ? 0 : (lastNativeProgress?.total ?? 0)
        let nativeSettled = nativeSearch == nil ? 0 : (lastNativeProgress?.settled ?? 0)
        let nativeUnavailable = nativeSearch == nil ? 0 : (lastNativeProgress?.unavailableAssets ?? 0)
        let faceTotal = lastFaceStep?.photos ?? 0
        let semanticUIDs = semanticIsActive ? semanticUnavailableAssetUIDs : []
        let nativeUIDs = nativeSearch == nil ? [] : nativeUnavailableAssetUIDs
        let (larger, smaller) =
            semanticUIDs.count >= nativeUIDs.count ? (semanticUIDs, nativeUIDs) : (nativeUIDs, semanticUIDs)
        let unavailableCount = larger.count + smaller.count(where: { !larger.contains($0) })
        let total = semanticTotal + nativeTotal + faceTotal
        let settled = semanticSettled + nativeSettled + faceTotal - (lastFaceStep?.remaining ?? 0)
        // The last progress report can precede reconciliation, including when a switch removes the face count.
        let pending = pendingSearchPasses
        return MLSmartSearchAggregateProgress(
            totalWorkUnits: total,
            settledWorkUnits: settled,
            permanentlyUnavailableAssets: max(
                unavailableCount,
                max(semanticUnavailable, nativeUnavailable)
            ),
            deferredWorkUnits: (nativeSearch == nil ? 0 : (lastNativeProgress?.retryPending ?? 0))
                + (lastFaceStep?.deferred ?? 0),
            hasUnknownWork: hasUnknownWork || (settled == total && (pending.semantic || pending.native))
        )
    }

    /// Phase writes from the index loop are suppressed while a switch or purge is staging
    /// its own phases.
    private func updatePhaseFromIndexLoop(_ newPhase: MLSmartSearchPhase) {
        guard operation == nil, !phase.isBusy else { return }
        if case .failed = phase { return }
        phase = newPhase
    }

    /// Reconcile only from a snapshot that stayed authoritative for the completed pass. The first
    /// pass for a descriptor/source epoch scans persisted keys once; later passes delete the exact
    /// delta from the last committed inventory.
    private func reconcileSemanticInventory(
        _ current: MLAssetInventorySnapshot,
        descriptor: MLModelDescriptor
    ) -> Bool {
        guard current.isAuthoritative, let store = deps.storeProvider.openStore() else { return false }

        let previousUIDs: [PhotoUID]?
        if let baseline = semanticReconciliationBaseline,
            baseline.descriptor == descriptor,
            inventoriesShareOrderedEpoch(baseline.inventory, current)
        {
            previousUIDs = baseline.inventory.uids
        } else {
            previousUIDs = nil
        }

        guard
            store.reconcileTrackedUIDs(
                currentAuthoritativeUIDs: current.uids,
                previousAuthoritativeUIDs: previousUIDs,
                descriptor: descriptor
            )
        else { return false }
        semanticReconciliationBaseline = (descriptor, current)
        return true
    }

    private func inventoriesShareOrderedEpoch(
        _ previous: MLAssetInventorySnapshot,
        _ current: MLAssetInventorySnapshot
    ) -> Bool {
        guard previous.isAuthoritative,
            previous.sourceEpoch == current.sourceEpoch
        else { return false }
        switch (previous.sourceRevision, current.sourceRevision) {
        case (.none, .none):
            return true
        case (.some(let previous), .some(let current)):
            return current >= previous
        default:
            return false
        }
    }

    private func refreshCoverageFromStoreCount(descriptor: MLModelDescriptor) {
        guard let store = deps.storeProvider.openStore() else { return }
        let indexed = store.count(for: descriptor)
        lastCoverage = MLIndexCoverage(
            total: max(lastCoverage.total, indexed),
            indexed: indexed,
            permanentlyUnindexable: lastCoverage.permanentlyUnindexable
        )
    }

    // MARK: - Kick / wait

    package func kick() {
        kickGeneration &+= 1
        for id in Array(kickWaiters.keys) { resumeKickWaiter(id) }
    }

    private func waitForKick(timeout: Duration?, since observedGeneration: UInt64) async {
        guard kickGeneration == observedGeneration else { return }
        let now = configuration.retryNow()
        let timeout = [
            timeout, nativeRetry.map { now.duration(to: $0.deadline) },
            semanticRetry.map { now.duration(to: $0.deadline) },
        ].compactMap { $0 }.min()
        if !backgroundPassIsAwaitingActivation {
            if case .ready = indexingState, nativeRetry?.failure == nil, semanticRetry?.failure == nil {
                finishBackgroundPasses(.complete)
            } else {
                finishBackgroundPasses(.deferred)
            }
        }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled {
                    continuation.resume()
                    return
                }
                kickWaiters[id] = continuation
                if let timeout {
                    kickTimeoutTasks[id] = Task { [weak self] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        await self?.resumeKickWaiter(id)
                    }
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.resumeKickWaiter(id) }
        }
    }

    private func resumeKickWaiter(_ id: UUID) {
        kickTimeoutTasks.removeValue(forKey: id)?.cancel()
        guard let waiter = kickWaiters.removeValue(forKey: id) else { return }
        waiter.resume()
    }

    // MARK: - Teardown / purge

    private var backgroundPassIsAwaitingActivation: Bool {
        !isShutDown && persistent.isEnabled && indexingExecutionIsAllowed && !activationTasks.isEmpty
    }

    private func stopIndexing() async {
        let task = indexTask
        let id = indexTaskID
        task?.cancel()
        // Resume any parked loop so cancellation lands at the next boundary.
        kick()
        _ = await task?.value
        guard indexTaskID == id else { return }
        indexTask = nil
        indexTaskID = nil
        activeIndexPassID = nil
        acceptedIndexProgressSettled = 0
        semanticRetry = nil
        if !backgroundPassIsAwaitingActivation { finishBackgroundPasses(.cancelled) }
    }

    private func resetSemanticState() {
        lastCoverage = MLIndexCoverage(total: 0, indexed: 0, permanentlyUnindexable: 0)
        semanticUnavailableAssetUIDs = []
        semanticUnavailableLibraryGeneration = nil
        semanticIndexedLibraryGeneration = nil
        semanticReconciliationBaseline = nil
    }

    private func teardownSession() async {
        lastSimilarPhotos = nil
        sessionGeneration &+= 1
        activeIndexPassID = nil
        acceptedIndexProgressSettled = 0
        await session?.shutdown()
        session = nil
        activeModel = nil
        resetSemanticState()
    }

    private func shutdownNativeSearch() async {
        await nativeSearch?.shutdown()
        await deps.faces?.close()
        lastFaceStep = nil
        await deps.releaseDerivedResources()
        nativeSearch = nil
        smartCollections = []
        enqueuedInventory = nil
        nativeRetry = nil
        nativeParallelismRamp = MLNativeParallelismRamp(ceiling: 1, profile: deps.indexingCapacityProfile)
        lastNativeProgress = nil
        nativeUnavailableAssetUIDs = []
        nativeIndexedLibraryGeneration = nil
    }

    /// Restart and live switches retire the saved descriptor before clearing the journal.
    private func completeSwitchCleanup(
        from: MLModelID?,
        to: MLModelID,
        descriptor: MLModelDescriptor?,
        expectedGeneration: UInt64
    ) async -> Bool {
        guard selectionIsCurrent(expectedGeneration) else { return false }
        if let from {
            if let descriptor {
                guard let store = deps.storeProvider.openStore(),
                    store.removeAll(for: descriptor)
                else {
                    phase = .failed(
                        MLSmartSearchFailure(
                            kind: .storage,
                            isRetryable: true,
                            debugDescription: "model switch cleanup failed"
                        ))
                    emit()
                    return false
                }
            }
            if let previousEntry = catalog.entry(for: from) {
                await deps.installer.uninstall(previousEntry)
            }
        }
        guard selectionIsCurrent(expectedGeneration) else { return false }
        // A switch that returns to the earlier model on the same revision makes the search state equal again.
        firstPaintGeneration &+= 1
        do {
            try deps.suggestionCache?.remove()
        } catch {
            phase = .failed(.init(writing: error))
            emit()
            return false
        }
        return persistState(.init(isEnabled: true, selectedModelID: to))
    }

    /// Full disable: stop everything, close every handle, delete every Smart Search artifact,
    /// return to the clean disabled state. Idempotent and journaled (a crash mid-purge
    /// completes on next start).
    private func performPurge() async {
        guard phase != .deleting else { return }
        firstPaintGeneration &+= 1
        begin(operation)
        recommendedStartTask?.cancel()
        pendingRecommendedEnable = nil
        revokeFaceRecognition()
        persistent.pendingOperation = .purge
        persistent.isEnabled = false
        let root = deps.layout.rootDirectory
        let journal = Result {
            if operation != .purge(saved: true) {
                operation = .purge(saved: false)
                try LocalFileRemoval.requireDirectoryIfPresent(at: root)
                try deps.stateStore.save(persistent)
                operation = .purge(saved: true)
            }
        }
        phase = .deleting
        indexingState = .idle
        emit()
        await stoppingFaces?.value
        stoppingFaces = nil
        await stopActivations()
        await stopCatalogRefreshLoop()
        await stopIndexing()
        await teardownSession()
        await shutdownNativeSearch()
        deps.storeProvider.closeStore()

        // Delete the marker last so an interrupted purge always resumes.
        do {
            try journal.get()
            try LocalFileRemoval.removeContents(of: root, keeping: [MLModelInstallLayout.stateFileName])
            try LocalFileRemoval.removeItemIfPresent(root)
        } catch {
            phase = .failed(
                MLSmartSearchFailure(
                    kind: .storage,
                    isRetryable: Self.canRetryRemoval(error),
                    debugDescription: "purge failed: \(String(describing: error))"
                ))
            emit()
            return
        }

        operation = nil
        persistent = MLSmartSearchPersistentState()
        faceSaveFailed = false
        blockedRuntimeFailure = nil
        phase = .disabled
        indexingState = .idle
        emit()
    }

    /// Interruption and contention can clear immediately. Other failures wait for a change in conditions.
    private static func canRetryRemoval(_ error: any Error) -> Bool {
        if let code = (error as? POSIXError)?.code { return [.EINTR, .EAGAIN, .EBUSY].contains(code) }
        guard let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? any Error else { return false }
        return canRetryRemoval(cause)
    }

    /// Publish a replacement only after its complete state has committed.
    private func persistState(_ replacement: MLSmartSearchPersistentState? = nil, faceRecognition: Bool? = nil) -> Bool
    {
        do {
            // A model switch may have captured its replacement before the person changed this choice.
            var next = replacement ?? persistent
            next.faceRecognitionEnabled = faceRecognition ?? persistent.faceRecognitionEnabled
            try deps.stateStore.save(next)
            persistent = next
            if faceRecognition != nil { faceSaveFailed = false }
            return true
        } catch {
            if faceRecognition != nil {
                faceSaveFailed = true
            } else {
                phase = .failed(.init(writing: error))
            }
            emit()
            return false
        }
    }

    /// The caller owns the next step. A background probe cannot replace its error or selection.
    private func readCatalog(required: Bool) async -> Bool {
        guard !isShutDown, !Task.isCancelled, catalogRead == nil, persistent.pendingOperation != .purge else {
            return false
        }
        let generation = activationGeneration
        catalogRead = generation
        defer { if catalogRead == generation { catalogRead = nil } }
        if required {
            phase = .loadingCatalog
            emit()
        }
        do {
            let refreshed = try await deps.catalogProvider.catalog()
            guard !isSuperseded(generation) else { return false }
            let changed = !isCatalogVerified || catalog != refreshed
            catalog = refreshed
            lastCatalogRefreshAt = .now
            isCatalogVerified = true
            if changed {
                emit()
                kick()
            }
            return true
        } catch {
            guard !isSuperseded(generation) else { return false }
            if required {
                phase = .failed(.init(kind: .catalog, isRetryable: true, debugDescription: String(describing: error)))
                emit()
            } else {
                PhotoDiagnostics.shared.emit("MLCatalogRefresh", ["errorKind": "provider"], throttleSeconds: 60)
            }
            return false
        }
    }

    private func refreshCatalogIfDue(whileOff: Bool) async {
        guard persistent.pendingOperation == nil, persistent.isEnabled || whileOff,
            pendingRecommendedEnable == nil,
            lastCatalogRefreshAt.map({ $0.duration(to: .now) >= configuration.catalogRefreshInterval }) ?? true
        else { return }
        let previous = catalog
        let owner = activationGeneration
        guard await readCatalog(required: false), selectionIsCurrent(owner), persistent.pendingOperation == nil,
            let id = persistent.selectedModelID, let entry = catalog.entry(for: id), canKeepUsing(entry)
        else { return }
        let old = previous.entry(for: id)
        let changed = old?.descriptor != entry.descriptor || old?.downloadPlan != entry.downloadPlan
        if !changed, case .model(let target) = operation, target != id,
            previous.entry(for: target) != catalog.entry(for: target)
        {
            if let next = catalog.entry(for: target), isSelectable(next) {
                await select(target, intent: .automatic)
            } else {
                let generation = begin(nil)
                await retireSupersededDownloads(keeping: generation)
                guard selectionIsCurrent(generation) else { return }
                phase = .waiting(lastCoverage)
                emit()
                kick()
            }
            return
        }
        if let activeModel, activeModel.entry.id == id, activeModel.entry.descriptor == entry.descriptor,
            entry.downloadPlan == nil || activeModel.entry.downloadPlan == entry.downloadPlan
        {
            return
        }
        guard changed || (!phase.isBusy && activationTasks.isEmpty && hostedDownloads.isEmpty && entry.isDownloadable)
        else { return }
        let generation = begin(.model(id))
        await retireSupersededDownloads(keeping: generation)
        guard selectionIsCurrent(generation) else { return }
        await prepare(intent: .automatic)
    }

    private func startCatalogRefreshLoopIfNeeded() {
        guard !isShutDown, !Task.isCancelled, catalogRefreshTask == nil,
            configuration.catalogRefreshInterval > .zero
        else { return }
        let interval = configuration.catalogRefreshInterval
        catalogRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.wake()
            }
        }
    }

    private func stopCatalogRefreshLoop() async {
        let task = catalogRefreshTask
        catalogRefreshTask = nil
        task?.cancel()
        _ = await task?.value
    }
}
