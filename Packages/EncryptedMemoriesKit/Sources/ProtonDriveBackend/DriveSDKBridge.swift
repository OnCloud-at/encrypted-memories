import AVFoundation
import AlbumCore
import Foundation
import PhotosCore
import ProtonAuth
import ProtonDriveSDK
import Synchronization
import UniformTypeIdentifiers
import UploadCore

private typealias LibraryPhotoTag = PhotosCore.PhotoTag

/// The accumulated entries of one in-flight authoritative listing, with the inputs of its provisional
/// projection. A reference type on purpose: each page appends to `entries` in place, so the accumulated
/// array is never copied per page. Only the owning bridge actor touches it while the listing runs.
private final class ProvisionalListingInventory {
    let generation: UInt64
    var entries: [PhotosListEntry]
    let volumeID: String
    let mediaTypeEvidence: [String: String]
    let remoteChanges: TimelineRemoteEventChanges?
    let readAt: Date

    init(
        generation: UInt64, volumeID: String, mediaTypeEvidence: [String: String],
        remoteChanges: TimelineRemoteEventChanges?, readAt: Date
    ) {
        self.generation = generation
        self.entries = []
        self.volumeID = volumeID
        self.mediaTypeEvidence = mediaTypeEvidence
        self.remoteChanges = remoteChanges
        self.readAt = readAt
    }
}

/// Bridges the feature modules to the Proton Drive SDK. Owns the `EncryptedMemoriesClient`, wires in
/// our HTTP + account clients, resolves the photos root, and adapts SDK types to `PhotosCore`.
///
/// Everything SDK-specific is isolated here so feature modules stay SDK-agnostic and new SDK
/// capabilities (albums, sharing, upload) can be added without touching the UI layer.
actor DriveSDKBridge: PhotosRepository, LibraryChangeTokenProvider, ThumbnailProvider, ThumbnailBatchLoader,
    PriorityThumbnailBatchLoader, FullMediaProvider, OriginalByteStreamProvider, OriginalFileProvider,
    VideoStreamProvider, PhotoMetadataPageProvider, BurstGroupProvider, PhotoLibraryProvider, FavoritesProvider,
    PhotoLibrarySaving, TrashProvider, EditedPhotoOriginalProviding, PhotoNameSearchProvider
{
    private let photosClient: EncryptedMemoriesClient
    private let uploadClientUID: String
    private let uploadClientLedger: UploadClientUIDLedger?
    private let driveSession: DriveSession
    private let requestGovernor: ProtonRequestGovernor
    private nonisolated let workMeasurements: SupportWorkMeasurements
    private let expensiveUploadAccess: ExpensiveUploadAccess
    private let relatedFileOperations: RelatedFileOperations
    /// Keeps uploads that avoid expensive networks apart from uploads that may use them, so `expensiveUploadAccess`
    /// always describes every running upload.
    private nonisolated let uploadNetworkAdmission = UploadNetworkAdmission()
    private nonisolated let sharedAlbumSnapshotCache = SDKSharedAlbumSnapshotCache()
    private nonisolated let presentationNodeReads = SDKPresentationNodeReads()
    private nonisolated let rootMaterialResolver = PhotosRootMaterialResolver()
    private var photosRoot: SDKNodeUid?
    private var photosShareID: String?
    /// App-owned SQLite timeline metadata store (`library-v1.sqlite`, PhotosCore). The bridge is
    /// the macOS adapter: it chooses the path + desktop SQLite tuning and injects both; schema and
    /// save/load logic live in Core.
    private let timelineStore: TimelineMetadataStore?
    private let timelineOrderStore: TimelineOrderMetadataStore?
    /// Holds the timeline metadata pass while the first full remote index build of this launch runs.
    private nonisolated let firstIndexBuildGate: TimelineMetadataStartGate
    /// The duplicate service of this account. Shutdown ends its remote index build before the account's stores close.
    private nonisolated let uploadDedupeService = Mutex<ProtonUploadDedupeService?>(nil)
    private let metadataReconciliation: TimelineMetadataReconciliation
    /// Drive key-derivation + block decryption for video streaming (built once at sign-in).
    private let crypto: DriveCrypto
    private let photosVolumeBootstrap: PhotosVolumeBootstrapService
    private var streamSource: PhotoVideoStreamSource?
    /// Reused by burst viewer opens after the timeline enrichment already paid for the server listing.
    /// A timeline refresh replaces it atomically; a lookup miss fetches once to cover a newly-arrived burst.
    private var burstCatalogEntries: [PhotosListEntry]?
    private var burstCatalogLookup: [String: [String]] = [:]
    /// The related files of a series that the viewer checked for a frame type, so a reopen reads no metadata again.
    private var burstFrameVerdicts = BurstFrameVerdicts()
    /// The related files of every photo of the last authoritative listing, by main link ID. Nil until such a listing;
    /// the SDK cache path keeps related files only for series.
    private var relatedLinkIDsByMain: [String: [String]]?
    /// The answer of `editedOriginal(of:)` for each photo in this session, "no original" included. The bridge lives for
    /// one signed-in session, so a sign-out or another account starts empty.
    private var editedOriginals: [String: PhotoItem?] = [:]
    /// The photos of `editedOriginals` whose related files the revert refuses, so they only show the original.
    private var showOnlyOriginals: Set<String> = []
    /// The types of related files that chose the motion of a Live Photo, so a refresh reads no metadata again.
    private var livePhotoMotionLinks = LivePhotoMotionLinks()
    /// Account-scoped single flight for authoritative enumeration. Actor reentrancy alone does not serialize
    /// work across awaits; without this, foreground lifecycle, upload refresh and a second Mac window can all
    /// enumerate the same 20k-item library concurrently.
    private var timelineLoadTask: (generation: UInt64, task: Task<TimelineLoadSnapshot, any Error>)?
    private let timelineLoadWaiters = SharedInFlightOperations<UInt64, TimelineLoadSnapshot>()
    private struct TimelineProvisionalObserver {
        let generation: UInt64
        let demand: ProvisionalTimelineDemand
        let continuation: AsyncStream<ProvisionalTimelineSnapshot>.Continuation
    }

    private var timelineProvisionalObservers: [UUID: TimelineProvisionalObserver] = [:]
    private var timelineProvisionalSnapshot: (generation: UInt64, value: ProvisionalTimelineSnapshot)?
    /// The accumulated entries of the in-flight authoritative listing of one generation, with the inputs
    /// of its provisional projection. A reference type, so every page appends in place instead of copying the
    /// accumulated array; the bridge holds the only reference while the listing runs.
    private var timelineProvisionalInventory: ProvisionalListingInventory?
    #if DEBUG
        /// Counts the provisional projections this session built, observed pages and late-observer joins alike.
        /// Tests read it through `@testable` to compare build counts on the same input.
        private(set) var timelineProvisionalProjectionBuilds: UInt64 = 0
        var timelineProvisionalStateForTesting: (inventory: AnyObject?, hasSnapshot: Bool, generation: UInt64?) {
            (timelineProvisionalInventory, timelineProvisionalSnapshot != nil, timelineProvisionalInventory?.generation)
        }
    #endif
    /// What the last persisted load was built from. A later load for the same server cursor whose local revisions
    /// differ is rebuilt from the local store instead of a listing (`TimelineLocalRebuild`).
    private var timelineLoadBasis: TimelineLoadBasis?
    private var timelineLoadGeneration: UInt64 = 0
    /// The media type and order of photos that a detail read resolved. Saving them raises a local revision, which would
    /// void a running library load, so they wait here until it ends. The location crawl resolves about two photos a
    /// second, so a load of some minutes holds some hundred of them.
    private var resolvedPhotoDetails: [PhotoUID: (order: TimelineOrderMetadata?, mimeType: String?)] = [:]
    private var timelineLocalMutationGeneration: UInt64 = 0
    private var mediaTypeCheckpointGeneration: UInt64 = 0
    private var continuityRequiredInMemory = false
    private let probeMarkerURL: URL
    private var databaseProbePending: Bool
    private let recoveryFallbackURL: URL
    private let qualificationReservationURL: URL
    private var interruptedContinuityProbe: Bool
    private var activeContinuityProbes = 0
    /// Three-pass quiet-window proof for a full Photos listing after event history becomes unusable. This state
    /// is intentionally memory-only; a relaunch restarts proof instead of trusting a partially observed window.
    private var continuityRecovery = TimelineContinuityRecoveryCoordinator()
    /// The clock of the quiet window of the continuity recovery.
    private var continuityNow: @Sendable () -> ContinuousClock.Instant = { .now }
    /// Primary uploads returned by the SDK but not yet observed in an authoritative photos listing.
    private var pendingUploadedNodeIDs = Set<String>()
    private var isShutDown = false
    /// The time of a Photos listing: its start and the checks of that listing against the photos trashed here. A test
    /// sets its own clock.
    private var now: @Sendable () -> Date = { Date() }
    #if DEBUG
        private var beforeTimelineLoadFinishForTesting: (@Sendable (UInt64) async -> Void)?
        private var afterSDKEventEnumerationForTesting: (@Sendable () async -> Void)?
        private var sdkTimelineItemsForTesting: [PhotoTimelineItem]?
        private var beforeTimelineTaskCancellationForTesting: (@Sendable () -> Void)?
    #endif
    private nonisolated let shutdownGate = JoinedShutdownGate()
    /// Receives the identities of a listing that no source inventory contains, currently the volume trash.
    /// The library source coordinator authorizes their thumbnails; without it every tile stays black.
    private nonisolated let identitiesOutsideInventoryObserver = IdentitiesOutsideInventoryObserver()
    /// The last Recently Deleted listing on disk, so the route opens offline and its thumbnails survive a launch.
    private let recentlyDeletedStore: RecentlyDeletedListingStore
    /// The sealed file names of the library, which search matches.
    private nonisolated let photoNames: PhotoNameStore?
    private nonisolated let photoNameBackfill = PhotoNameBackfillQueue()
    /// Event names to forget when a validated inventory can be saved.
    private var pendingNameForgets = Set<PhotoUID>()
    private var librarySupport = LibrarySyncSupportSnapshot()
    private var recentlyDeleted: RecentlyDeletedIdentities
    /// Low-priority trash listing after the library lost photos, so photos trashed elsewhere get their
    /// thumbnails before the route opens. One task per bridge.
    private var trashListingTask: Task<Void, Never>?
    /// The check of the event delta after a listing (`runEventDeltaCheck`). One at a time.
    private var eventDeltaCheckTask: Task<Void, Never>?
    /// Set by a disagreeing check, also when its state could not be saved: no check starts again in this session.
    private var eventDeltaOff = false
    /// The state of the check that could not be written, for the next load to write again.
    private var eventDeltaStatePending: String?
    /// Replaces the write of the state of the check in a test.
    private var eventDeltaQualificationWrite: ((String) -> Bool)?
    #if DEBUG
        /// The request priorities that the check read details with, for a test.
        nonisolated let eventDeltaCheckObservation = EventDeltaCheckObservation()
    #endif
    /// Replaces the write of the count of updates in a test.
    private var eventDeltaCadenceWrite: (@Sendable (String) -> Bool)?
    /// A least size that the library counts for the update. Zero except in a test, which runs the update on a small
    /// library.
    private var eventDeltaLibrarySizeFloor = 0
    /// Orders identity reports: the coordinator applies only a report newer than the last one it applied, so a
    /// report that an actor hop delayed cannot replace a newer list.
    private var recentlyDeletedReportSequence: UInt64 = 0

    /// Set by a timeline save that removed photos; a trash listing then follows the load.
    private var timelineLostPhotos = false
    /// Bytes this session uploaded, and the part of them that the latest account refresh already contains: the
    /// uploads recorded before that refresh started. The capacity check subtracts the rest from the account quota.
    private var uploadedBytes: Int64 = 0
    private var uploadedBytesInQuota: Int64 = 0
    /// Automatic callers share only a running refresh for the same uploaded-byte snapshot in this session.
    nonisolated let accountInfoRefreshes = SharedInFlightOperations<Int64, Void>()
    private var quotaRefresh: Task<Void, any Error>?
    private var lastQuotaRefreshAt: ContinuousClock.Instant?
    /// Where the per-account upload-identity manifest lives (next to `library-v1.sqlite`, so the
    /// sign-out purge covers it) and the platform SQLite tuning it opens with. Module-internal:
    /// the facade derives the account data directory + store policy for the backup sync stores
    /// (same directory, same purge coverage).
    let uploadManifestURL: URL
    let uploadManifestPolicy: LibraryDatabasePolicy
    private nonisolated let seriesRestoreReplay: TrashedSeriesRestoreReplay
    private nonisolated let seriesRestoreFlights = SharedInFlightOperations<Set<PhotoUID>, Void>()
    /// Only complete Restore discovery grants this cache authority. Display listings never populate it.
    private var checkedSeriesRestoreCandidates: [PhotoUID: [PhotoUID]]?

    /// Keeps local decisions and recovery duties for the signed-in account.
    static func purgeMetadataForScopeRecovery(
        uid: String, policy: ProtonDriveBackendPolicy, purgeCaches: () -> Bool = { true }
    ) -> Bool {
        let directory = LibraryDatabaseLocation.accountDirectory(uid: uid, in: policy.libraryDatabaseBaseDirectory)
        let name = PendingBackupManifestStore.databaseFileName
        func databaseFiles(_ name: String) -> Set<String> {
            [name, name + "-journal", name + "-wal", name + "-shm"]
        }
        let pendingFamily = databaseFiles(name)
        var kept = pendingFamily.union(databaseFiles(TrashedSeriesRestoreJournal.fileName))
        do {
            let files = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
            let journal = ExactDuplicateMergeJournalFileStore(accountDataDirectory: directory)
            kept.formUnion(try journal.filesToKeepForScopeRecovery())
            let edits: Set<String> = [
                EditReplacementJournalFileStore.fileName, EditReplacementJournalFileStore.logFileName,
            ]
            if !files.isDisjoint(with: edits) {
                do {
                    // As before, purge a damaged log so pending merges still have a working journal.
                    if let store = try EditReplacementJournalFileStore.open(directory) {
                        try store.retainLocalChoicesForScopeRecovery()
                        kept.formUnion(edits)
                    }
                } catch { return false }
            }
            let family = files.intersection(pendingFamily)
            if !family.isEmpty {
                // An unreadable database or an orphan sidecar does not prove that the local exclusions are absent.
                let url = directory.appendingPathComponent(name)
                guard
                    PendingBackupManifestStore.retainLocalExclusionsForScopeRecovery(
                        at: url, policy: policy.libraryDatabasePolicy, allowEmpty: family == [name])
                else { return false }
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // There are no local exclusions if the account directory does not exist.
        } catch {
            return false
        }
        let caches = purgeCaches()
        let sdkStore = SDKMetadataStore.purgeMetadataCompletely(in: policy.sdkCacheDirectory, uid: uid)
        let accountDirectory = LibraryDatabaseLocation.purgeScopeRecoveryAccountData(
            uid: uid, in: policy.libraryDatabaseBaseDirectory, keeping: kept)
        return caches && sdkStore && accountDirectory
    }

    /// Dependencies built by sign-in before the bridge starts serving the account.
    struct PreparedSession: Sendable {
        let photosClient: EncryptedMemoriesClient
        let uploadClientUID: String
        let driveSession: DriveSession
        let requestGovernor: ProtonRequestGovernor
        let expensiveUploadAccess: ExpensiveUploadAccess
        let timelineStore: TimelineMetadataStore?
        let timelineStoreURL: URL
        let timelineOrderStore: TimelineOrderMetadataStore?
        let firstIndexBuildGate: TimelineMetadataStartGate
        let metadataReconciliation: TimelineMetadataReconciliation
        let crypto: DriveCrypto
        let photosVolumeBootstrap: PhotosVolumeBootstrapService
        let recentlyDeletedStore: RecentlyDeletedListingStore
        let photoNames: PhotoNameStore?
        let recentlyDeleted: RecentlyDeletedIdentities
        let uploadManifestURL: URL
        let uploadManifestPolicy: LibraryDatabasePolicy
        /// This installation's upload client identities of the account; nil without a stable user ID.
        var uploadClientLedger: UploadClientUIDLedger? = nil
    }

    /// Existing uploads keep detailed Debug logging. Related-file copies never format private details.
    struct UploadLogging: Sendable {
        var logFileDetails = true
        var log: @Sendable (String) -> Void = DebugLog.log

        func cancellationCleanupFailed(filename: String, error: any Error) {
            guard logFileDetails else { return }
            log("[Upload] cancellation cleanup failed file=\(filename) err=\(error)")
        }

        func completed(nodeID: String, filename: String) {
            guard logFileDetails else { return }
            log("[Upload] completed node=\(nodeID.prefix(8))… file=\(filename)")
        }

        func failed(filename: String, error: any Error) {
            guard logFileDetails else { return }
            log("[Upload] FAILED file=\(filename) err=\(error)")
        }
    }

    /// SDK operations used by related-file copies. Production and prepared sessions use the same boundary.
    struct RelatedFileOperations: Sendable {
        var transfer = ExactDuplicateRelatedFileTransfer()
        var source: @Sendable (isolated DriveSDKBridge, PhotoUID) async throws -> ExactDuplicateRelatedFileSource = {
            bridge, uid in
            try await SDKPhotoMetadataReader.relatedFileSource(for: uid, client: bridge.photosClient)
        }
        var stream:
            @Sendable (
                isolated DriveSDKBridge, PhotoUID, Bool, @escaping ExactDuplicateRelatedFileTransfer.ByteConsumer
            ) async throws -> Void = { bridge, uid, allowsExpensiveNetwork, consume in
                let source = try await bridge.fileSource()
                try await source.streamOriginalBytes(
                    uid: uid, allowsExpensiveNetwork: allowsExpensiveNetwork, keepsBlocks: false, onChunk: consume,
                    onProgress: { _ in })
            }
        var uploadTransport:
            @Sendable (isolated DriveSDKBridge, PhotoUploadRequest, UploadLogging) async throws -> PhotoUID = {
                bridge, request, logging in
                let report = RelatedFileTransferProgress.report
                let size = request.fileSize
                return try await bridge.uploadImpl(
                    request, logging: logging,
                    onProgress: { if $0.phase == .uploading { report?(Int64(Double(size) * $0.fraction), size) } })
            }
        var log: @Sendable (String) -> Void = DebugLog.log

        func upload(_ bridge: isolated DriveSDKBridge, _ request: PhotoUploadRequest) async throws -> PhotoUID {
            do {
                return try await uploadTransport(bridge, request, UploadLogging(logFileDetails: false, log: log))
            } catch {
                if let signal = ProtonFailureClassifier.relatedTransferSignal(error) { throw signal }
                if DeviceStorage.isOutOfSpace(DriveSDKBridge.originalTransferError(from: error)) {
                    throw ExactDuplicateRelatedFileTransferError.copyFailed(.capacity)
                }
                throw error
            }
        }

        static let sdk = Self()
    }

    init(
        prepared: PreparedSession, relatedFileOperations: RelatedFileOperations = .sdk,
        seriesRestoreRetry: BackupRetryPolicy = .init(baseDelay: 60, maxDelay: 900),
        checkedSeriesRestoreCandidates: [PhotoUID: [PhotoUID]]? = nil
    ) {
        self.photosClient = prepared.photosClient
        self.uploadClientUID = prepared.uploadClientUID
        self.uploadClientLedger = prepared.uploadClientLedger
        self.driveSession = prepared.driveSession
        self.requestGovernor = prepared.requestGovernor
        self.workMeasurements = prepared.requestGovernor.workMeasurements
        self.expensiveUploadAccess = prepared.expensiveUploadAccess
        self.timelineStore = prepared.timelineStore
        let probeMarker = prepared.timelineStoreURL.appendingPathExtension("continuity-probe")
        probeMarkerURL = probeMarker
        recoveryFallbackURL = prepared.timelineStoreURL.appendingPathExtension("continuity-pending")
        qualificationReservationURL = prepared.timelineStoreURL.appendingPathExtension("qualification-pending")
        let storedProbePending = (prepared.timelineStore?.continuityProbeState() ?? .absent) != .absent
        databaseProbePending = storedProbePending
        interruptedContinuityProbe =
            storedProbePending || TimelineMetadataStore.recoveryMarker(at: probeMarker) != .absent
        self.timelineOrderStore = prepared.timelineOrderStore
        self.firstIndexBuildGate = prepared.firstIndexBuildGate
        self.metadataReconciliation = prepared.metadataReconciliation
        self.crypto = prepared.crypto
        self.photosVolumeBootstrap = prepared.photosVolumeBootstrap
        self.recentlyDeletedStore = prepared.recentlyDeletedStore
        self.photoNames = prepared.photoNames
        self.recentlyDeleted = prepared.recentlyDeleted
        self.uploadManifestURL = prepared.uploadManifestURL
        self.uploadManifestPolicy = prepared.uploadManifestPolicy
        self.relatedFileOperations = relatedFileOperations
        self.checkedSeriesRestoreCandidates = checkedSeriesRestoreCandidates
        self.seriesRestoreReplay = TrashedSeriesRestoreReplay(
            url: prepared.uploadManifestURL.deletingLastPathComponent()
                .appendingPathComponent(TrashedSeriesRestoreJournal.fileName),
            policy: prepared.uploadManifestPolicy, retry: seriesRestoreRetry)
    }

    init(
        session: ProtonSession,
        store: SessionKeychainStore,
        policy: ProtonDriveBackendPolicy,
        deviceIdentityStore: DeviceIdentityKeychainStore = DeviceIdentityKeychainStore()
    ) async throws {
        let requestGovernor = ProtonRequestGovernor()
        let expensiveUploadAccess = ExpensiveUploadAccess()
        await MainActor.run {
            AccountInfo.shared.beginSession(accountUID: session.uid)
        }
        let driveSession = DriveSession(
            session: session,
            store: store,
            config: .externalDriveEncryptedMemories,
            accountCacheDirectory: policy.sdkCacheDirectory,
            requestGovernor: requestGovernor
        )

        DebugLog.log("bridge: fetching account data…")
        // Build the account client (fetch + decrypt the user's keys) up front. If the network is unavailable
        // (cold offline launch), fall back to the encrypted account cache persisted on a previous online launch,
        // so the library still opens (read-only, on cached data) instead of failing the whole signed-in UI.
        let account: AccountData
        do {
            account = try await driveSession.fetchAccountData()
            DebugLog.log(
                "bridge: account ok - \(account.addresses.count) addresses, \(account.userKeys.count) user keys")
        } catch {
            guard let cached = await driveSession.cachedAccountData() else { throw error }
            account = cached
            DebugLog.log("bridge: OFFLINE - using cached account data (\(cached.addresses.count) addresses)")
        }
        let crypto = DriveCrypto(account: account, keyPassword: session.keyPassword)
        let accountClient = crypto.accountClient(addresses: account.addresses)
        DebugLog.log("bridge: account client built (\(accountClient.unlockedByKeyID.count) unlocked keys)")
        let photosVolumeBootstrap = PhotosVolumeBootstrapService(session: driveSession, crypto: crypto)

        let caches = policy.sdkCacheDirectory
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        // Persisted timeline (per account) for instant startup. The store lives in PhotosCore at
        // Application Support/EncryptedMemories/<uid>/library-v1.sqlite (backup-excluded, re-derivable).
        let libraryDirectory = LibraryDatabaseLocation.prepareAccountDirectory(
            uid: session.uid,
            in: policy.libraryDatabaseBaseDirectory
        )
        let timelineStoreURL = libraryDirectory.appendingPathComponent(LibraryDatabaseLocation.databaseFileName)
        let timelineStore = TimelineMetadataStore(url: timelineStoreURL, policy: policy.libraryDatabasePolicy)
        let firstIndexBuildGate = TimelineMetadataStartGate()
        let metadataReconciliation = TimelineMetadataReconciliation(startGate: firstIndexBuildGate)
        let timelineOrderStore = TimelineOrderMetadataStore(
            url: libraryDirectory.appendingPathComponent(TimelineOrderMetadataStore.databaseFileName),
            policy: policy.libraryDatabasePolicy)
        let uploadManifestURL = libraryDirectory.appendingPathComponent(UploadIdentityManifestStore.databaseFileName)
        let recentlyDeletedStore = RecentlyDeletedListingStore(
            directory: libraryDirectory,
            accountUID: session.uid,
            keyPassword: session.keyPassword
        )
        let photoNames = PhotoNameStore(
            directory: libraryDirectory, accountUID: session.uid, keyPassword: session.keyPassword,
            policy: policy.libraryDatabasePolicy)
        Task { @MainActor in photoNames?.registerForMemoryPressure(.shared) }
        // The seeding read answers found, absent or unknown. Unknown starts the session with an empty state in
        // memory, like absent, with three differences: the store blocks every save of this session, so the
        // unreadable file stays for a later launch instead of being overwritten with the state of an empty session;
        // the read and each blocked save count in the diagnostics; and the trash counts as unknown until a listing
        // applies, so the thumbnail cache does not sweep the thumbnails of photos in the trash by an empty report.
        // A photo trashed here shortly before the launch can still show in the library until the listing lag ends.
        let recentlyDeleted = RecentlyDeletedIdentities(seededFrom: recentlyDeletedStore.seeding())
        // Keep the optional native SDK cache in memory. SDK 0.31.1 only frees the managed client handle;
        // it does not deterministically dispose its SQLite repository. A persistent native cache can therefore
        // still own WAL files after shutdown and makes the required same-process sign-out purge unsafe.
        // The app-owned encrypted account cache and timeline store provide offline and warm-launch persistence.
        let uploadClientUID = UploadClientIdentity.make(
            accountUID: session.uid,
            deviceIdentifier: deviceIdentityStore.loadOrCreate()
        )
        // Recorded before the first upload of this sign-in, so a later sign-in can recognize this sign-in's drafts.
        // Without a stable user ID nothing is recorded and no earlier draft counts as this installation's work.
        let uploadClientLedger = account.userID.map {
            UploadClientUIDLedger(
                storage: UploadClientLedgerKeychainStorage(store: UploadClientLedgerKeychainStore(userID: $0)))
        }
        if let uploadClientLedger {
            uploadClientLedger.record(uploadClientUID)
        } else {
            PhotoDiagnostics.shared.increment("upload.clientLedger.noUserID")
        }
        let uploadBufferSize = UploadTransportBufferPolicy.bufferSize()
        let config = ProtonDriveClientConfiguration(
            baseURL: "https://drive-api.proton.me/",  // trailing slash required by the C# core
            clientUID: uploadClientUID,
            httpTransferBufferSize: uploadBufferSize,
            boundStreamsCreator: {
                try UploadTransportBufferPolicy.makeBoundStreams(bufferSize: uploadBufferSize)
            }
        )
        let photosClient = try await EncryptedMemoriesClient(
            configuration: config,
            httpClient: SDKHttpClient(
                driveSession: driveSession, requestGovernor: requestGovernor,
                expensiveUploadAccess: expensiveUploadAccess),
            accountClient: accountClient,
            logCallback: { _ in },
            featureFlagProviderCallback: { _, completion in completion(false) },
            recordMetricEventCallback: { _ in }
        )
        self.init(
            prepared: PreparedSession(
                photosClient: photosClient,
                uploadClientUID: uploadClientUID,
                driveSession: driveSession,
                requestGovernor: requestGovernor,
                expensiveUploadAccess: expensiveUploadAccess,
                timelineStore: timelineStore,
                timelineStoreURL: timelineStoreURL,
                timelineOrderStore: timelineOrderStore,
                firstIndexBuildGate: firstIndexBuildGate,
                metadataReconciliation: metadataReconciliation,
                crypto: crypto,
                photosVolumeBootstrap: photosVolumeBootstrap,
                recentlyDeletedStore: recentlyDeletedStore,
                photoNames: photoNames,
                recentlyDeleted: recentlyDeleted,
                uploadManifestURL: uploadManifestURL,
                uploadManifestPolicy: policy.libraryDatabasePolicy,
                uploadClientLedger: uploadClientLedger),
            relatedFileOperations: .sdk)
        SupportDiagnosticsSources.shared.registerLibrary(self)
        SupportDiagnosticsSources.shared.registerRequests(requestGovernor)
        SupportDiagnosticsSources.shared.registerWorkMeasurements(workMeasurements)
        DebugLog.log("bridge: EncryptedMemoriesClient created ✓")
    }

    /// Ends account-scoped work and closes every SQLite owner before sign-out removes the account
    /// directory. Actor isolation orders this behind any operation currently using the stores.
    func shutdown() async {
        if !isShutDown {
            isShutDown = true
            SupportDiagnosticsSources.shared.unregisterLibrary(self)
            SupportDiagnosticsSources.shared.unregisterRequests(requestGovernor)
            SupportDiagnosticsSources.shared.unregisterWorkMeasurements(workMeasurements)
            workMeasurements.close()
            timelineLoadGeneration &+= 1
            shutdownGate.closeAdmission()
            timelineLoadTask?.task.cancel()
            metadataReconciliation.retire()
            trashListingTask?.cancel()
            eventDeltaCheckTask?.cancel()
            quotaRefresh?.cancel()
            photoNameBackfill.close()
        }
        await rootMaterialResolver.shutdown()
        await shutdownGate.run { [weak self] in
            await self?.performShutdown()
        }
    }

    #if DEBUG
        func finishTimelineLoadForTesting(generation: UInt64) async {
            await finishTimelineLoad(generation: generation)
        }

        func setTimelineLoadHooksForTesting(
            beforeFinish: (@Sendable (UInt64) async -> Void)?,
            beforeCancellation: (@Sendable () -> Void)?
        ) {
            beforeTimelineLoadFinishForTesting = beforeFinish
            beforeTimelineTaskCancellationForTesting = beforeCancellation
        }

        func afterSDKEventEnumeration(_ hook: @escaping @Sendable () async -> Void) {
            afterSDKEventEnumerationForTesting = hook
        }

        func setSDKTimelineItemsForTesting(_ items: [PhotoTimelineItem]) {
            sdkTimelineItemsForTesting = items
        }

        func setClockForTesting(_ clock: @escaping @Sendable () -> Date) {
            now = clock
        }
    #endif

    nonisolated func requestCause(_ cause: ProtonRequestCause) -> ProtonRequestCauseBinding {
        ProtonRequestCauseBinding(scopes: requestGovernor.causes, cause: cause)
    }

    /// Every entry point names the work it does, so the request counts of the support report can tell the
    /// features apart. The cause does not change what or when the bridge requests.
    private nonisolated func withOpenSession<T: Sendable>(
        cause: ProtonRequestCause,
        replacing: Bool = false,
        _ operation: @escaping @Sendable (isolated DriveSDKBridge) async throws -> T
    ) async throws -> T {
        try await requestGovernor.causes.run(cause, replacing: replacing) {
            try await shutdownGate.withAdmission { [self] in
                try await operation(self)
            }
        }
    }

    private func performShutdown() async {
        await seriesRestoreFlights.invalidateAndJoin()
        await seriesRestoreReplay.shutdown()
        // Admission is closed and every published operation has settled before this teardown runs.
        // Drain cache-owned SDK tasks now, including flights orphaned by admission cancellation.
        await sharedAlbumSnapshotCache.invalidateAll()
        await presentationNodeReads.invalidateAndJoin()
        await accountInfoRefreshes.invalidateAndJoin()
        await streamSource?.shutdown()

        let timelineTask = timelineLoadTask?.task
        endTimelineLoad()
        #if DEBUG
            beforeTimelineTaskCancellationForTesting?()
        #endif
        timelineTask?.cancel()

        metadataReconciliation.retire()
        let trashTask = trashListingTask
        trashListingTask = nil
        trashTask?.cancel()
        let eventDeltaTask = eventDeltaCheckTask
        eventDeltaCheckTask = nil
        eventDeltaTask?.cancel()

        _ = await timelineTask?.result
        timelineProvisionalSnapshot = nil
        timelineProvisionalInventory = nil
        await timelineLoadWaiters.invalidateAndJoin()
        await metadataReconciliation.waitForCurrentPass()
        await trashTask?.value
        await eventDeltaTask?.value
        // A cancelled waiter no longer waits for the remote index build; end the build before the identity stores
        // close after this shutdown. Releasing the service also ends its reference back to this bridge.
        let dedupeService = uploadDedupeService.withLock { service in
            defer { service = nil }
            return service
        }
        await dedupeService?.shutdown()
        await photoNameBackfill.wait()
        timelineOrderStore?.close()
        timelineStore?.close()
        photoNames?.close()
        await photosClient.shutdown()
    }

    // MARK: - PhotosRepository

    // Async like the requirement: a direct call would otherwise reach the empty default of the protocol.
    func personAwaitsLibrary() async { continuityRecovery.listAtOnce() }

    nonisolated var isPreparingLibraryMetadata: Bool {
        metadataReconciliation.hasPass || photoNameBackfill.isRunning
    }

    func waitForLibraryMetadata() async {
        await metadataReconciliation.waitForCurrentPassOrCancellation()
        if !Task.isCancelled { await photoNameBackfill.waitOrCancellation() }
    }

    func loadTimeline() async throws -> [TimelineSection] {
        try await withOpenSession(cause: .timelineFull) { bridge in
            try await bridge.loadTimelineSnapshotImpl().sections
        }
    }

    nonisolated func wholeLibraryTransportFailureCause(for error: any Error) -> FailureCause? {
        requestFailure(error)
    }

    func loadTimelineSnapshot() async throws -> TimelineLoadSnapshot {
        try await withOpenSession(cause: .timelineFull) { bridge in
            try await bridge.loadTimelineSnapshotImpl()
        }
    }

    func loadTimelineSnapshot(
        onProvisional: @escaping @Sendable (ProvisionalTimelineSnapshot) async -> Void
    ) async throws -> TimelineLoadSnapshot {
        try await loadTimelineSnapshot(demand: ProvisionalTimelineDemand(), onProvisional: onProvisional)
    }

    func loadTimelineSnapshot(
        demand: ProvisionalTimelineDemand,
        onProvisional: @escaping @Sendable (ProvisionalTimelineSnapshot) async -> Void
    ) async throws -> TimelineLoadSnapshot {
        try await withOpenSession(cause: .timelineFull) { bridge in
            try await bridge.loadTimelineSnapshotImpl(demand: demand, onProvisional: onProvisional)
        }
    }

    private func loadTimelineSnapshotImpl(
        demand: ProvisionalTimelineDemand,
        onProvisional: @escaping @Sendable (ProvisionalTimelineSnapshot) async -> Void
    ) async throws -> TimelineLoadSnapshot {
        try Task.checkCancellation()
        guard demand.isActive else { return try await loadTimelineSnapshotImpl() }
        let generation = timelineLoadTask?.generation ?? (timelineLoadGeneration &+ 1)
        let id = UUID()
        let (stream, continuation) = AsyncStream<ProvisionalTimelineSnapshot>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        timelineProvisionalObservers[id] = TimelineProvisionalObserver(
            generation: generation, demand: demand, continuation: continuation)
        if let current = timelineProvisionalSnapshot, current.generation == generation {
            continuation.yield(current.value)
        } else if let inventory = timelineProvisionalInventory, inventory.generation == generation,
            !inventory.entries.isEmpty
        {
            // A late observer joins a listing that no observer has needed yet: project the accumulated
            // inventory once, so this publication also serves later observers of the same generation. An
            // inventory without entries has nothing to show; the first page that adds entries publishes.
            let provisional = makeProvisionalProjection(from: inventory)
            timelineProvisionalSnapshot = (generation, provisional)
            continuation.yield(provisional)
        }
        let delivery = Task {
            for await snapshot in stream {
                guard !Task.isCancelled, demand.isActive else { return }
                await onProvisional(snapshot)
            }
        }
        return try await withTaskCancellationHandler {
            do {
                let completed = try await loadTimelineSnapshotImpl()
                timelineProvisionalObservers[id] = nil
                continuation.finish()
                await delivery.value
                try Task.checkCancellation()
                return completed
            } catch {
                timelineProvisionalObservers[id] = nil
                continuation.finish()
                delivery.cancel()
                await delivery.value
                throw error
            }
        } onCancel: {
            continuation.finish()
            delivery.cancel()
        }
    }

    private func loadTimelineSnapshotImpl() async throws -> TimelineLoadSnapshot {
        guard !isShutDown else { throw CancellationError() }
        if let timelineLoadTask {
            return try await timelineLoadWaiters.run(timelineLoadTask.generation) {
                try await timelineLoadTask.task.value
            }
        }

        timelineLoadGeneration &+= 1
        let generation = timelineLoadGeneration
        timelineProvisionalSnapshot = nil
        timelineProvisionalInventory = nil
        let task = Task {
            do {
                var retries = 0
                while true {
                    do {
                        let snapshot = try await self.performTimelineLoad(
                            generation: generation, forceFullListing: retries == 2)
                        await self.finishTimelineLoad(generation: generation)
                        return snapshot
                    } catch is TimelineLocalInventoryChanged where retries < 2 {
                        try self.checkTimelineLoad(generation: generation)
                        self.timelineProvisionalSnapshot = nil
                        self.timelineProvisionalInventory = nil
                        retries += 1
                    }
                }
            } catch {
                await self.finishTimelineLoad(generation: generation)
                throw error
            }
        }
        timelineLoadTask = (generation, task)
        return try await timelineLoadWaiters.run(generation) { try await task.value }
    }

    private func finishTimelineLoad(generation: UInt64) async {
        #if DEBUG
            await beforeTimelineLoadFinishForTesting?(generation)
        #endif
        guard timelineLoadTask?.generation == generation else { return }
        endTimelineLoad()
        timelineProvisionalSnapshot = nil
        timelineProvisionalInventory = nil
    }

    /// Ends the load, whatever its result, and saves what detail reads resolved meanwhile.
    private func endTimelineLoad() {
        timelineLoadTask = nil
        saveResolvedPhotoDetails()
    }

    func photoDetailsResolved(for uid: PhotoUID, order: TimelineOrderMetadata?, mimeType: String?) {
        // A second read of the photo during one load may lack what the first one had.
        let earlier = resolvedPhotoDetails[uid]
        resolvedPhotoDetails[uid] = (order ?? earlier?.order, mimeType ?? earlier?.mimeType)
        if timelineLoadTask == nil { saveResolvedPhotoDetails() }
    }

    /// Each store saves the details and its raised revision together. An exit of the app before this saves neither, and
    /// the media-type reconciliation reads these photos again.
    private func saveResolvedPhotoDetails() {
        let details = resolvedPhotoDetails
        guard !details.isEmpty else { return }
        resolvedPhotoDetails = [:]
        let mimeTypes = details.compactMapValues { $0.mimeType }
        if let timelineOrderStore,
            !timelineOrderStore.recordResolvedMetadata(
                details.compactMapValues { $0.order }, classifiedUIDs: Set(mimeTypes.keys))
        {
            timelineOrderStore.rebuildUnlessBusy()
            DebugLog.log("timeline: could not persist order resolved by viewer")
        }
        if timelineStore?.recordMediaTypeEvidence(mimeTypes).succeeded == false {
            DebugLog.log("timeline: could not persist media type resolved by viewer")
        }
    }

    /// Publishes the accumulated inventory of the running listing, but only when an observer of this
    /// generation needs it: an unobserved refresh accumulates entries without building any projection.
    private func publishProvisionalTimeline(generation: UInt64) throws {
        try checkTimelineLoad(generation: generation)
        guard let inventory = timelineProvisionalInventory, inventory.generation == generation else { return }
        let observers = timelineProvisionalObservers.values.filter { $0.generation == generation && $0.demand.isActive }
        guard !observers.isEmpty else {
            // The inventory advanced without an observer. Do not let its older snapshot hide the accumulated
            // entries when a later observer joins; the join branch rebuilds once from the inventory instead.
            if timelineProvisionalSnapshot?.generation == generation {
                timelineProvisionalSnapshot = nil
            }
            return
        }
        // An observed listing publishes every page, including one whose filtering left nothing: the current
        // display, the replay for late observers and the preview rights then retract together.
        let provisional = makeProvisionalProjection(from: inventory)
        timelineProvisionalSnapshot = (generation, provisional)
        for observer in observers {
            observer.continuation.yield(provisional)
        }
    }

    /// Filters the accumulated entries of one in-flight listing the way the final inventory does and builds
    /// their provisional projection. Duplicate link IDs count once; photos that events removed or that a
    /// lagging listing still returns stay out.
    private func makeProvisionalProjection(from inventory: ProvisionalListingInventory) -> ProvisionalTimelineSnapshot {
        #if DEBUG
            timelineProvisionalProjectionBuilds &+= 1
        #endif
        let removed = inventory.remoteChanges?.removed ?? []
        var seen = Set<String>()
        var known = inventory.entries.filter {
            !removed.contains($0.linkID) && seen.insert($0.linkID).inserted
        }
        if recentlyDeleted.hasPhotosAwaitingLibrary {
            let listing = LibraryListingRead(
                listed: Set(known.map { PhotoUID(volumeID: inventory.volumeID, nodeID: $0.linkID) }),
                restoredElsewhere: Set(
                    (inventory.remoteChanges?.active ?? []).map { PhotoUID(volumeID: inventory.volumeID, nodeID: $0) }),
                readAt: inventory.readAt)
            let lagging = recentlyDeleted.lagging(in: listing, now: now())
            known.removeAll { lagging.contains(PhotoUID(volumeID: inventory.volumeID, nodeID: $0.linkID)) }
        }
        return ProvisionalTimelineSnapshot(
            sections: Self.group(
                known, volumeID: inventory.volumeID,
                mediaTypeOverrides: inventory.mediaTypeEvidence, sectionID: "all"))
    }

    private func performTimelineLoad(
        generation: UInt64, forceFullListing: Bool = false
    ) async throws -> TimelineLoadSnapshot {
        let measurement = workMeasurements.begin(.timelineLoad)
        var measurementOutcome = SupportMeasurementOutcome.failure
        defer {
            measurement?.finish(
                WorkMeasurementOperation.resolveOutcome(recorded: measurementOutcome, taskCancelled: Task.isCancelled))
        }
        var supportSource = LibrarySyncSupportSnapshot.SourcePath.preparation
        do {
            try checkTimelineLoad(generation: generation)
            let root = try await resolvePhotosRoot()
            try checkTimelineLoad(generation: generation)
            // Keep the previous rows + token intact while network work is in flight. The final SQLite save
            // atomically replaces both only after the enumeration is complete and stable; cancellation, process
            // death or a transient endpoint failure therefore cannot poison the next warm launch.
            let cachedValidationToken: String?
            switch timelineStore?.validationTokenState() ?? .absent {
            case .stored(let token): cachedValidationToken = token
            case .absent: cachedValidationToken = nil
            case .unreadable: throw TimelineMetadataReadError.readFailed
            }
            let cachedEventToken = TimelineInventoryValidationTokenPolicy.remoteEventToken(
                from: cachedValidationToken
            )
            let historyEventProbe = try await volumeEventProbe(
                volumeID: root.volumeID,
                cursor: cachedEventToken,
                priority: .userInitiated
            )
            if historyEventProbe.scopeAccessLost { throw DriveEventScopeAccessLostError() }
            var continuityRecoveryRequired = historyEventProbe.requiresAuthoritativeRefresh || needsContinuityProof
            if continuityRecoveryRequired { supportSource = .continuity }
            let startEventToken: String
            if continuityRecoveryRequired {
                try requireContinuityRecovery()
            }
            if continuityRecoveryRequired, let windowCursor = continuityRecovery.state?.cursor {
                // Every pass of a window proves the same range, so it keeps the cursor of the first pass.
                startEventToken = windowCursor
            } else if continuityRecoveryRequired {
                // A continuity event is not a committable cursor. Seed a fresh current cursor, then prove a
                // complete server listing against it over the bounded quiet window below.
                let startEventProbe = try await volumeEventProbe(
                    volumeID: root.volumeID,
                    cursor: nil,
                    priority: .userInitiated
                )
                guard !startEventProbe.requiresAuthoritativeRefresh else {
                    continuityRecovery.reset()
                    throw TimelineContinuityRecoveryPendingError()
                }
                startEventToken = try eventCursor(from: startEventProbe)
            } else {
                startEventToken = try eventCursor(from: historyEventProbe)
            }
            try checkTimelineLoad(generation: generation)
            DebugLog.log("timeline: photos root \(root.volumeID.prefix(8))…/\(root.nodeID.prefix(8))… - enumerating")
            // Read before the evidence below, so a token built from them never claims newer evidence than the sections.
            let revisionsAtStart = try localRevisions()
            let mutationGeneration = timelineLocalMutationGeneration
            let mediaGeneration = mediaTypeCheckpointGeneration
            let mediaTypeRead =
                timelineStore?.mediaTypeEvidenceForDisplay(volumeID: root.volumeID)
                ?? (types: [:], canRefine: true)
            let mediaTypeEvidence = mediaTypeRead.types
            let currentValidationToken = TimelineInventoryValidationTokenPolicy.persistedToken(
                remoteEventToken: startEventToken
            )
            // Nil for a failed evidence read, which is no proof that every upload is listed.
            let unmaterializedEvidenceNodeIDs: Set<String>? =
                timelineStore.map { $0.unmaterializedMediaTypeEvidenceNodeIDs(volumeID: root.volumeID) } ?? []
            let evidenceMayBeUnlisted = unmaterializedEvidenceNodeIDs.map { !$0.isEmpty } ?? true
            var enrichmentComplete = true
            var uncertain = Set<String>()
            // The facts at the start of this load that can make it list the whole library.
            let localConditions = TimelineEventDelta.Conditions(
                hasPendingLocalUploads: !pendingUploadedNodeIDs.isEmpty,
                hasUnmaterializedLocalEvidence: evidenceMayBeUnlisted,
                photosAwaitingLibrary: recentlyDeleted.photosAwaitingLibrary,
                hasRestoredPhotos: recentlyDeleted.hasRestoredPhotos,
                continuityRecoveryRequired: continuityRecoveryRequired)
            // Only the local evidence changed since the last load for this server cursor: rebuild without a listing.
            let localSections = TimelineLocalRebuild.plan(
                TimelineLocalRebuild.Conditions(
                    basis: timelineLoadBasis?.forVolume(
                        root.volumeID, orderRebuild: timelineOrderStore?.rebuildRevision),
                    currentEventToken: startEventToken,
                    currentRevisions: revisionsAtStart,
                    local: localConditions),
                storedValidationToken: { [timelineStore] in timelineStore?.validationToken() },
                motionRuleIsCurrent: { [timelineStore] in
                    timelineStore?.relatedVideosChosen(by: LivePhotoMotionLinks.rule) ?? false
                },
                storedItems: { [timelineStore] in
                    TimelineLocalRebuild.savedItems(in: timelineStore, volumeID: root.volumeID)
                },
                mediaTypeEvidence: { mediaTypeEvidence })
            var source =
                continuityRecoveryRequired || forceFullListing
                ? TimelineInventorySource.authoritativePhotosList
                : TimelineInventorySourcePolicy.decide(
                    cachedEventToken: cachedValidationToken,
                    currentEventToken: currentValidationToken,
                    hasPendingLocalUploads: !pendingUploadedNodeIDs.isEmpty,
                    hasUnmaterializedLocalEvidence: evidenceMayBeUnlisted,
                    canRebuildLocally: localSections != nil
                )
            var sections: [TimelineSection]
            var reconciliationItems: [PhotoItem]
            var burstMemberIDs: [String: [String]]
            var burstEntries: [PhotosListEntry]?
            // A recovery only: this listing and the events since the first listing of its window.
            var continuityPass: (inventory: TimelineContinuityInventory, namedFiles: Set<String>?)?
            // Only while photos trashed here or removed by an event may still appear in a listing.
            var listingRead: LibraryListingRead?
            let listingReadAt = now()
            // Only a complete listing proves that a photo is not in Proton; it started after this moment.
            var listingStartedAt: Date?
            // The events and the Live Photo motions of a listing, for the check of the event delta.
            var listingEventChanges: TimelineRemoteEventChanges?
            var remoteChanges: TimelineRemoteEventChanges?
            var eventDeltaSections: [TimelineSection]?
            var eventDeltaUpdate = EventDeltaUpdate.notRead

            if source == .authoritativePhotosList {
                supportSource = continuityRecoveryRequired ? .continuity : .authoritative
                if !historyEventProbe.requiresAuthoritativeRefresh {
                    remoteChanges = try await remoteEventChanges(
                        since: cachedEventToken,
                        currentEventToken: startEventToken,
                        volumeID: root.volumeID
                    )
                    if remoteChanges == nil {
                        try requireContinuityRecovery()
                        continuityRecoveryRequired = true
                        supportSource = .continuity
                    }
                }
                // This load moves the event cursor past these events, while the next listing can still return the
                // removed files. The waits are saved before the cursor moves, so a relaunch keeps them. A seeding
                // read that answered unknown blocks the save instead, and then the waits stay unknown like the file.
                let removalsChanged =
                    if let remoteChanges {
                        recentlyDeleted.eventsRead(remoteChanges, volumeID: root.volumeID, at: listingReadAt)
                    } else {
                        recentlyDeleted.eventsLost()
                    }
                if removalsChanged { recentlyDeletedStore.save(recentlyDeleted.persisted) }
                if let remoteChanges, let photoNames {
                    let changed = pendingNameForgets.union(
                        remoteChanges.active.union(remoteChanges.removed).map {
                            PhotoUID(volumeID: root.volumeID, nodeID: $0)
                        })
                    pendingNameForgets = photoNames.forget(changed) ? [] : changed
                    if !pendingNameForgets.isEmpty {
                        DebugLog.log("timeline: file names pending invalidation count=\(pendingNameForgets.count)")
                    }
                }
                // The listing of the whole library is the fallback of the update from these events, in every doubt.
                if !forceFullListing, let remoteChanges, let cachedEventToken {
                    eventDeltaUpdate = try await updatedLibraryFromEvents(
                        changes: remoteChanges, cachedEventToken: cachedEventToken, startEventToken: startEventToken,
                        root: root, conditions: localConditions, mediaTypeEvidence: mediaTypeEvidence,
                        mayReadMotions: mediaTypeRead.canRefine)
                    if case .use(let updated) = eventDeltaUpdate {
                        eventDeltaSections = updated
                        source = .eventDelta
                    }
                }
            }

            switch source {
            case .authoritativePhotosList:
                listingStartedAt = listingReadAt
                measurement?.setTimelineSource(.authoritative)
                listingEventChanges = remoteChanges
                var entries: [PhotosListEntry]
                var pagedInventory: ProvisionalListingInventory?
                if continuityRecoveryRequired {
                    entries = try await continuityRecovery.fetchInventory(now: continuityNow()) { [driveSession] in
                        try await driveSession.fetchPhotosList(volumeID: root.volumeID)
                    }
                } else {
                    // The bridge owns the accumulated entries while the listing runs, so each page appends in
                    // place and a late observer projects the inventory once instead of every page rebuilding it.
                    let inventory = ProvisionalListingInventory(
                        generation: generation, volumeID: root.volumeID, mediaTypeEvidence: mediaTypeEvidence,
                        remoteChanges: remoteChanges, readAt: listingReadAt)
                    timelineProvisionalInventory = inventory
                    pagedInventory = inventory
                    try await driveSession.forEachPhotosListPage(volumeID: root.volumeID) { [self] page in
                        inventory.entries.append(contentsOf: page)
                        try publishProvisionalTimeline(generation: generation)
                    }
                    entries = inventory.entries
                    // Post-listing reads can still run. Keep the inventory until finishTimelineLoad so an observer
                    // joining in that window receives one projection of the complete accumulated listing.
                }
                librarySupport.listedPhotoCount = entries.count
                if recentlyDeleted.hasPhotosAwaitingLibrary {
                    // Read before the events below filter the listing: a photo that they leave out must still
                    // wait, as the next listing can return it without that event.
                    listingRead = LibraryListingRead(
                        listed: Set(entries.map { PhotoUID(volumeID: root.volumeID, nodeID: $0.linkID) }),
                        restoredElsewhere: Set(
                            (remoteChanges?.active ?? []).map { PhotoUID(volumeID: root.volumeID, nodeID: $0) }),
                        readAt: listingReadAt)
                }
                // The listing can return a photo for a short time after it moved to the trash, for example the
                // earlier upload that the backup just replaced. The newer events decide.
                let windowChanges =
                    continuityRecoveryRequired
                    ? try await remoteEventChanges(
                        since: startEventToken, currentEventToken: nil, volumeID: root.volumeID) : nil
                let removed = (remoteChanges?.removed ?? []).union(windowChanges?.removed ?? [])
                if !removed.isEmpty {
                    entries.removeAll { removed.contains($0.linkID) }
                    // The inventory takes the filtered array, so the unfiltered listing is not held twice.
                    pagedInventory?.entries = entries
                }
                if continuityRecoveryRequired {
                    continuityPass = (TimelineContinuityInventory(entries: entries), windowChanges?.namedFiles)
                }
                let representedNodeIDs = Set(entries.map(\.linkID)).union(
                    entries.flatMap { $0.relatedPhotos.map(\.linkID) }
                )
                // Files that came during a recovery. The next load reads their events again and waits for them, so they
                // do not stop this one, but a listing without them proves no absence.
                let unlistedInWindow = (windowChanges?.active ?? []).subtracting(representedNodeIDs)
                if !unlistedInWindow.isEmpty { listingStartedAt = nil }
                // A photo that the library has already must not leave it because this listing lags. The window keeps its
                // times, and the next listing decides.
                let known =
                    (timelineStore?.items(
                        for: unlistedInWindow.map { PhotoUID(volumeID: root.volumeID, nodeID: $0) }) ?? [])
                    .map(\.uid.nodeID)
                let required = try await filesTheListingMustShow(Set(known), uncertain: &uncertain)
                guard required.isSubset(of: uncertain) else {
                    throw TimelineContinuityRecoveryPendingError()
                }
                if let expectedRemoteNodeIDs = remoteChanges?.active {
                    let missing = expectedRemoteNodeIDs.subtracting(representedNodeIDs).subtracting(unlistedInWindow)
                    let awaited = try await filesTheListingMustShow(missing, uncertain: &uncertain)
                    guard awaited.isSubset(of: uncertain) else {
                        throw TimelineInventoryVisibilityError.remoteChangesNotVisible(awaited.count)
                    }
                }
                pendingUploadedNodeIDs.subtract(representedNodeIDs)
                let unresolvedEvidenceNodeIDs = (unmaterializedEvidenceNodeIDs ?? []).subtracting(representedNodeIDs)
                // An upload whose photo left the library before a listing showed it, such as an edit that a later
                // edit replaced, never shows; only uploads that can still show hold the load back.
                let unlistedUploads = pendingUploadedNodeIDs.union(unresolvedEvidenceNodeIDs)
                pendingUploadedNodeIDs = try await filesTheListingMustShow(unlistedUploads, uncertain: &uncertain)
                burstMemberIDs = Self.burstMemberLookup(from: entries)
                burstEntries = entries
                let motions = try await livePhotoMotions(
                    of: Self.livePhotos(in: entries), volumeID: root.volumeID, evidence: mediaTypeEvidence,
                    allowMetadataRequests: mediaTypeRead.canRefine)
                sections = Self.group(
                    entries,
                    volumeID: root.volumeID,
                    mediaTypeOverrides: mediaTypeEvidence,
                    motions: motions,
                    sectionID: "all"
                )
                reconciliationItems = sections.flatMap(\.items)
                DebugLog.log("timeline: authoritative photos listing returned \(reconciliationItems.count) items ✓")

            case .localStore:
                supportSource = .localStore
                measurement?.setTimelineSource(.localStore)
                guard let localSections else { throw TimelineLocalRebuildUnavailableError() }
                sections = localSections
                reconciliationItems = localSections.flatMap(\.items)
                // No listing ran: the burst catalog of the last load stays valid for the same server cursor.
                burstMemberIDs = [:]
                burstEntries = nil
                DebugLog.log(
                    "timeline: rebuilt \(reconciliationItems.count) items from the local store; no listing ✓")

            case .eventDelta:
                supportSource = .eventDelta
                measurement?.setTimelineSource(.eventDelta)
                // No listing ran, so the count of the last listing does not describe this load.
                librarySupport.listedPhotoCount = nil
                guard let eventDeltaSections else { throw TimelineEventDeltaUnavailableError() }
                sections = eventDeltaSections
                reconciliationItems = eventDeltaSections.flatMap(\.items)
                // No listing ran: the burst catalog stays valid, because a change that touches a series lists. The
                // related files of the changed photos are not known, so the next read of an edit original asks again.
                burstMemberIDs = [:]
                burstEntries = nil
                DebugLog.log(
                    "timeline: updated the saved library from the volume events; \(reconciliationItems.count) items; "
                        + "no listing ✓")

            case .sdkCache:
                supportSource = .sdkCache
                measurement?.setTimelineSource(.sdkCache)
                let items = try await WorkMeasurementOperation.phase(.enumeration, pass: measurement) { [self] in
                    try await sdkTimelineItems(in: root)
                }
                try checkTimelineLoad(generation: generation)
                librarySupport.listedPhotoCount = items.count
                DebugLog.log("timeline: SDK cache enumerated \(items.count) items ✓")
                let enrichment = await WorkMeasurementOperation.phase(.tags, pass: measurement) {
                    [driveSession, volumeID = root.volumeID] in
                    await TimelineTagEnrichmentLoader.load { tag, onPage in
                        try await driveSession.forEachPhotosListPage(
                            volumeID: volumeID,
                            tag: tag.rawValue,
                            onPage: onPage
                        )
                    }
                }
                try checkTimelineLoad(generation: generation)
                if enrichment.wasCancelled {
                    measurementOutcome = .cancelled
                    throw CancellationError()
                }

                let videoNodeIDs: Set<String>
                if let videos = enrichment.videos.value {
                    videoNodeIDs = videos
                } else {
                    videoNodeIDs = []
                    enrichmentComplete = false
                    if let error = enrichment.videos.errorDescription {
                        DebugLog.log("timeline: video tag enrichment skipped - \(error)")
                    }
                }
                var liveMotions: [String: LivePhotoMotion] = [:]
                if let lives = enrichment.livePhotos.value {
                    liveMotions = try await livePhotoMotions(
                        of: lives, volumeID: root.volumeID, evidence: mediaTypeEvidence,
                        allowMetadataRequests: mediaTypeRead.canRefine)
                } else {
                    enrichmentComplete = false
                    if let error = enrichment.livePhotos.errorDescription {
                        DebugLog.log("timeline: live-photo tag enrichment skipped - \(error)")
                    }
                }
                if let bursts = enrichment.bursts.value {
                    burstMemberIDs = Self.burstMemberLookup(from: bursts)
                    burstEntries = bursts
                } else {
                    burstMemberIDs = [:]
                    burstEntries = nil
                    enrichmentComplete = false
                    if let error = enrichment.bursts.errorDescription {
                        DebugLog.log("timeline: burst tag enrichment skipped - \(error)")
                    }
                }
                sections = Self.group(
                    items,
                    videoNodeIDs: videoNodeIDs,
                    mediaTypeOverrides: mediaTypeEvidence,
                    livePhotoMotions: liveMotions,
                    burstMemberIDs: burstMemberIDs
                )
                reconciliationItems = sections.flatMap(\.items)
                if recentlyDeleted.hasPhotosAwaitingLibrary {
                    listingRead = LibraryListingRead(listed: Set(reconciliationItems.map(\.uid)), readAt: listingReadAt)
                }
            }
            try checkTimelineLoad(generation: generation)
            guard pendingUploadedNodeIDs.isSubset(of: uncertain) else {
                throw TimelineInventoryVisibilityError.pendingUploadsNotVisible(pendingUploadedNodeIDs.count)
            }
            var restoreStateUnresolved = false
            if var read = listingRead {
                let restores = try await checkLocalRestores(in: read, volumeID: root.volumeID)
                read.confirmedLocalRestores = restores.confirmed
                restoreStateUnresolved = restores.unresolved
                listingRead = read
                let lagging = recentlyDeleted.lagging(in: read, now: now())
                if !lagging.isEmpty {
                    DebugLog.log("timeline: left out \(lagging.count) photos that the listing returns after a trash")
                    let kept = Self.removing(lagging, from: sections, burstEntries: burstEntries)
                    sections = kept.sections
                    // The media-type check and the burst catalog must not keep them either.
                    reconciliationItems = sections.flatMap(\.items)
                    if let entries = kept.burstEntries {
                        burstEntries = entries
                        burstMemberIDs = Self.burstMemberLookup(from: entries)
                    }
                }
            }
            if let timelineOrderStore {
                sections = try Self.orderSections(sections, enrich: timelineOrderStore.enrichWithVerifiedRevision)
            }
            var continuityRecoveryQualified = false
            let endEventToken: String
            if continuityRecoveryRequired {
                guard let continuityPass else {
                    continuityRecovery.reset()
                    throw TimelineContinuityRecoveryPendingError()
                }
                continuityRecoveryQualified = try continuityRecovery.qualify(
                    startCursor: startEventToken, inventory: continuityPass.inventory,
                    namedFiles: continuityPass.namedFiles, now: continuityNow())
                endEventToken = startEventToken
            } else if source == .localStore {
                // Nothing was listed, so no event can fall between a listing and a second probe.
                endEventToken = startEventToken
                continuityRecovery.reset()
            } else {
                let endEventProbe = try await volumeEventProbe(
                    volumeID: root.volumeID,
                    cursor: startEventToken,
                    priority: .userInitiated
                )
                endEventToken = try eventCursor(from: endEventProbe)
                // A new continuity loss during enumeration starts a fresh proof window on the next load. Do not
                // return a successful memory-only snapshot because the monitor would consume its probed token.
                guard !endEventProbe.requiresAuthoritativeRefresh else {
                    try requireContinuityRecovery()
                    continuityRecovery.reset()
                    throw TimelineContinuityRecoveryPendingError()
                }
                continuityRecovery.reset()
            }
            try checkTimelineLoad(generation: generation)
            guard pendingUploadedNodeIDs.isSubset(of: uncertain) else {
                throw TimelineInventoryVisibilityError.pendingUploadsNotVisible(pendingUploadedNodeIDs.count)
            }
            let revisionsAtCommit = try localRevisions()
            let projectionChanged =
                mediaGeneration != mediaTypeCheckpointGeneration
                || revisionsAtStart != revisionsAtCommit
            guard mutationGeneration == timelineLocalMutationGeneration,
                !projectionChanged || forceFullListing,
                continuityRecoveryRequired || !needsContinuityProof
            else { throw TimelineLocalInventoryChanged() }
            // Only a listing with a bounded event range has events to check; a continuity recovery has none. The check of
            // the event delta reads the saved library here, before this load replaces it; its requests run after the load
            // ended, so they never hold the load back, and its own probe discards it when the cursor moved.
            retryPendingEventDeltaState()
            var eventDeltaCheck: TimelineEventDeltaCheckInput?
            if let listingEventChanges, let cachedEventToken, let timelineStore, let photosShareID,
                eventDeltaCheckTask == nil, !eventDeltaOff, !eventDeltaUpdate.readTheLinks
            {
                eventDeltaCheck = TimelineEventDeltaCheckInput.prepare(
                    listed: sections.flatMap(\.items), pages: listingEventChanges.pages,
                    cachedEventToken: cachedEventToken, startEventToken: startEventToken,
                    endEventToken: endEventToken,
                    scope: .init(volumeID: root.volumeID, photosShareID: photosShareID, photosRootLinkID: root.nodeID),
                    conditions: localConditions, mediaTypeEvidence: mediaTypeEvidence,
                    mayReadMotions: mediaTypeRead.canRefine,
                    qualification: TimelineEventDeltaQualification(
                        read: eventDeltaQualificationRead(), appVersion: Self.eventDeltaAppVersion),
                    storedValidationToken: { timelineStore.validationToken() },
                    motionRuleIsCurrent: { timelineStore.relatedVideosChosen(by: LivePhotoMotionLinks.rule) },
                    savedItems: { TimelineLocalRebuild.savedItems(in: timelineStore, volumeID: root.volumeID) })
                // The update read these links already: the check compares what it planned, and reads nothing again.
                eventDeltaCheck?.planned = eventDeltaUpdate.planned
            }
            // A forced listing may finish while media types or order change. Show it as provisional.
            let continuityUnproven = continuityRecoveryRequired && !continuityRecoveryQualified
            let inventoryUnproven =
                continuityUnproven || restoreStateUnresolved || projectionChanged || !uncertain.isEmpty
            let commit = TimelineLoadCommitPolicy.decide(
                startEventToken: startEventToken,
                enrichmentComplete: enrichmentComplete,
                continuityProofPending: inventoryUnproven
            )
            if continuityRecoveryQualified, commit.persistedValidationToken == nil, !projectionChanged,
                uncertain.isEmpty
            {
                throw TimelineContinuityRecoveryPendingError()
            }
            var loadPersisted = false
            if let persistedToken = commit.persistedValidationToken {
                try checkTimelineLoad(generation: generation)
                let cacheSaved = try continuityRecovery.persist(
                    recoveryQualified: continuityRecoveryQualified
                ) {
                    writeTimelineCache(
                        sections,
                        validationToken: TimelineInventoryValidationTokenPolicy.persistedToken(
                            remoteEventToken: persistedToken
                        ),
                        completesContinuityRecovery: continuityRecoveryQualified
                    )
                }
                loadPersisted = cacheSaved
                if cacheSaved {
                    if continuityRecoveryQualified {
                        continuityRequiredInMemory = false
                        interruptedContinuityProbe = false
                        clearContinuityProbeMarkerIfIdle()
                    }
                    recordEventDeltaCadence(after: source)
                }
                if source == .authoritativePhotosList, cacheSaved, unmaterializedEvidenceNodeIDs != nil,
                    timelineStore?.pruneUnmaterializedMediaTypeEvidence(volumeID: root.volumeID) == false
                {
                    DebugLog.log("timeline: stale media-type evidence cleanup failed")
                }
            } else {
                DebugLog.log(
                    continuityUnproven
                        ? "timeline: listing shown without saving; the quiet window of the recovery is not complete"
                        : "timeline: usable inventory kept in memory; incomplete enrichment will retry")
            }
            // A listing that the quiet window did not prove must not end a wait for a trashed photo.
            if !inventoryUnproven, let listingRead, recentlyDeleted.libraryAccepted(listingRead, now: now()) {
                recentlyDeletedStore.save(recentlyDeleted.persisted)
            }
            if commit.persistedValidationToken != nil {
                if let burstEntries {
                    burstCatalogEntries = burstEntries
                    burstCatalogLookup = burstMemberIDs
                    if source == .authoritativePhotosList {
                        relatedLinkIDsByMain = Dictionary(grouping: burstEntries, by: \.linkID)
                            .compactMapValues { $0.count == 1 ? $0.first?.relatedLinkIDs : nil }
                        editedOriginals = [:]
                    }
                } else if source == .eventDelta {
                    relatedLinkIDsByMain = nil
                    editedOriginals = [:]
                }
                if mediaTypeRead.canRefine {
                    scheduleMediaTypeReconciliation(
                        items: reconciliationItems,
                        alreadyClassifiedNodeIDs: Set(mediaTypeEvidence.keys)
                    )
                }
            }
            // Read before the awaits below: the media-type reconciliation may publish a newer revision meanwhile,
            // and the token must describe the evidence these sections were grouped with.
            let tokenRevisions = revisionsAtStart
            let validationToken = tokenRevisions.monitorToken(for: commit.monitorBaseline)
            timelineLoadBasis = TimelineLocalRebuild.basis(
                persistedValidationToken: commit.persistedValidationToken, eventToken: commit.monitorBaseline,
                revisions: tokenRevisions, saved: loadPersisted)
            if timelineLostPhotos {
                // Photos left the library, maybe into the trash on another device. List the trash before the caller
                // publishes the smaller library, so the cache sweep keeps the thumbnails of photos now in the trash.
                timelineLostPhotos = false
                do {
                    _ = try await listTrash()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A background listing repeats it; no refresh waits for a failing endpoint again.
                    recentlyDeleted.listingFailed()
                    DebugLog.log("trash: listing after a library change failed - \(error)")
                }
            } else {
                scheduleTrashListing()
            }
            if inventoryUnproven {
                let error: LibrarySyncSupportSnapshot.ErrorKind =
                    continuityUnproven ? .continuityPending : .inventoryVisibility
                librarySupport.lastFailedLoad = .init(timestamp: Date(), sourcePath: supportSource, errorKind: error)
                recordSupportEvent(.libraryLoadFailed, sourcePath: supportSource, errorKind: error)
            } else {
                librarySupport.lastSuccessfulLoad = .init(timestamp: Date(), sourcePath: supportSource)
                // A rebuild lists nothing, so its event carries no count of listed photos.
                recordSupportEvent(
                    .libraryLoadSucceeded, sourcePath: supportSource,
                    count: source == .localStore || source == .eventDelta ? nil : librarySupport.listedPhotoCount)
            }
            measurementOutcome = enrichmentComplete && !inventoryUnproven ? .success : .partial
            if !inventoryUnproven, let eventDeltaCheck { startEventDeltaCheck(eventDeltaCheck) }
            // An unproven listing proves no absence, so it names no start of a complete listing, and the library admits
            // it like the saved library: it can still lag the server, so nothing may be deleted on its evidence.
            return TimelineLoadSnapshot(
                sections: sections, validationToken: validationToken,
                listingStartedAt: inventoryUnproven ? nil : listingStartedAt, isProven: !inventoryUnproven)
        } catch is TimelineLocalInventoryChanged {
            continuityRecovery.reset()
            throw TimelineLocalInventoryChanged()
        } catch is TimelineContinuityRecoveryPendingError {
            librarySupport.lastFailedLoad = .init(
                timestamp: Date(), sourcePath: supportSource, errorKind: .continuityPending)
            recordSupportEvent(
                .libraryLoadFailed, sourcePath: supportSource, errorKind: .continuityPending)
            DebugLog.log("timeline: continuity recovery is still converging")
            throw TimelineContinuityRecoveryPendingError()
        } catch {
            measurementOutcome = UploadError.isCancellation(error) ? .cancelled : .failure
            let errorKind = Self.supportLoadErrorKind(error)
            librarySupport.lastFailedLoad = .init(timestamp: Date(), sourcePath: supportSource, errorKind: errorKind)
            recordSupportEvent(.libraryLoadFailed, sourcePath: supportSource, errorKind: errorKind)
            // A transport error, cancellation, or other invalid observation breaks the quiet window. A future
            // recovery attempt must collect all three qualified full inventories again.
            continuityRecovery.reset()
            DebugLog.log("timeline: FAILED - \(error)")
            throw error
        }
    }

    private var needsContinuityProof: Bool {
        if continuityRequiredInMemory || interruptedContinuityProbe { return true }
        let state = timelineStore?.continuityRecoveryState() ?? .unreadable
        let fallback = TimelineMetadataStore.recoveryMarker(at: recoveryFallbackURL)
        return state != .absent || fallback != .absent
    }

    private func requireContinuityRecovery() throws {
        continuityRequiredInMemory = true
        if let timelineStore, timelineStore.continuityRecoveryState() != .stored("1"),
            !timelineStore.markContinuityRecoveryPending()
        {
            throw TimelineContinuityRecoveryPendingError()
        }
    }

    /// Reserve durable evidence before streaming callbacks. A process exit during the probe requires proof on reopen.
    private func beginContinuityProbe() throws {
        if activeContinuityProbes == 0 {
            do {
                try Data().write(to: probeMarkerURL, options: .atomic)
            } catch {
                guard timelineStore?.setContinuityProbePending(true) == true else {
                    throw TimelineContinuityRecoveryPendingError()
                }
                databaseProbePending = true
            }
        }
        activeContinuityProbes += 1
    }

    private func finishContinuityProbe() {
        activeContinuityProbes -= 1
        clearContinuityProbeMarkerIfIdle()
    }

    private func clearContinuityProbeMarkerIfIdle() {
        guard activeContinuityProbes == 0, !needsContinuityProof else { return }
        TimelineMetadataStore.removeRecoveryMarker(at: probeMarkerURL)
        if databaseProbePending {
            databaseProbePending = timelineStore?.setContinuityProbePending(false) != true
            interruptedContinuityProbe = databaseProbePending
        }
    }

    private func checkTimelineLoad(generation: UInt64) throws {
        try Task.checkCancellation()
        guard !isShutDown, timelineLoadGeneration == generation else {
            throw CancellationError()
        }
    }

    /// Last-known timeline from disk, for instant startup (no spinner). Reads from SQLite - then
    /// `loadTimeline()` refreshes in the background.
    func cachedTimelineSnapshot() -> CachedTimelineSnapshot? {
        guard !isShutDown else { return nil }
        guard let store = timelineStore else { return nil }
        let generation = launchGeneration()
        let cached: CachedTimelineSnapshot
        do {
            guard let snapshot = try store.cachedTimelineSnapshot() else { return nil }
            cached = snapshot
        } catch {
            DebugLog.log("timeline: cached timeline inventory read failed; loading from server")
            return nil
        }
        let rawItems = cached.sections.flatMap(\.items)
        if let evidence = store.mediaTypeEvidence(volumeID: rawItems.first?.uid.volumeID ?? "") {
            scheduleMediaTypeReconciliation(items: rawItems, alreadyClassifiedNodeIDs: Set(evidence.keys))
        } else {
            DebugLog.log(
                "timeline: MIME evidence unavailable; cached photos remain visible without a new metadata pass")
        }
        let items = timelineOrderStore?.enrich(rawItems, rebuildOnReadFailure: !needsContinuityProof) ?? rawItems
        let validationToken = needsContinuityProof ? nil : cached.validationToken
        librarySupport.lastSuccessfulLoad = .init(timestamp: Date(), sourcePath: .cache)
        recordSupportEvent(.libraryLoadSucceeded, sourcePath: .cache, count: items.count)
        DebugLog.log("timeline: served \(items.count) items from SQLite cache ✓")
        let sections =
            items.isEmpty
            ? []
            : [TimelineSection(id: "all", date: items.first?.captureTime ?? .distantPast, title: "", items: items)]
        var snapshot = CachedTimelineSnapshot(sections: sections, validationToken: validationToken)
        if let generation, let validationToken, let volume = snapshot.probeVolumeID {
            snapshot.didAccept = { [weak self] probedVolume, token in
                await self?.acceptCachedTimeline(
                    validationToken, volume: volume, probedVolume: probedVolume, monitorToken: token,
                    generation: generation)
            }
        }
        return snapshot
    }

    /// Rebuilding the order database can put its counter back at zero. A missing store cannot prove a revision.
    private func launchGeneration() -> TimelineLaunchGeneration? {
        guard timelineLoadGeneration == 0, timelineLoadBasis == nil, !needsContinuityProof,
            let order = timelineOrderStore, let revisions = try? localRevisions()
        else { return nil }
        return TimelineLaunchGeneration(
            revisions: revisions, orderRebuild: order.rebuildRevision,
            mutation: timelineLocalMutationGeneration, checkpoint: mediaTypeCheckpointGeneration)
    }

    /// A listing that started since launch owns the next basis, even when it did not persist its result.
    private func acceptCachedTimeline(
        _ stored: String, volume: String, probedVolume: String, monitorToken: String,
        generation: TimelineLaunchGeneration
    ) {
        guard !isShutDown, !Task.isCancelled, timelineStore?.validationToken() == stored else { return }
        guard
            let basis = TimelineLoadBasis.validatedLaunch(
                storedToken: stored, volumeID: volume, probedVolumeID: probedVolume, monitorToken: monitorToken,
                atRead: generation, atAcceptance: launchGeneration())
        else { return }
        timelineLoadBasis = basis
    }

    /// One bounded SDK event probe. A changed cursor tells the shared foreground monitor to perform
    /// an authoritative timeline refresh; unchanged polls never enumerate or decrypt the library.
    func libraryChangeToken() async throws -> String {
        try await withOpenSession(cause: .timelineProbe) { bridge in
            // A pending recovery lists the library whatever the feed answers, so an early probe has no use.
            if bridge.needsContinuityProof {
                try bridge.continuityRecovery.requireListingDue(now: bridge.continuityNow())
            }
            let root = try await bridge.resolvePhotosRoot()
            let cursor = TimelineInventoryValidationTokenPolicy.remoteEventToken(
                from: bridge.timelineStore?.validationToken()
            )
            let probe = try await bridge.volumeEventProbe(
                volumeID: root.volumeID,
                cursor: cursor,
                priority: .background
            )
            if probe.scopeAccessLost { throw DriveEventScopeAccessLostError() }
            let remote: String
            if probe.requiresAuthoritativeRefresh {
                try bridge.requireContinuityRecovery()
                let seed = try await bridge.volumeEventProbe(
                    volumeID: root.volumeID,
                    cursor: nil,
                    priority: .background
                )
                guard !seed.requiresAuthoritativeRefresh else {
                    throw TimelineContinuityRecoveryPendingError()
                }
                remote = try bridge.eventCursor(from: seed)
            } else {
                remote = try bridge.eventCursor(from: probe)
            }
            let token = try bridge.localRevisions().monitorToken(for: remote)
            return bridge.needsContinuityProof ? token + "#continuity=pending" : token
        }
    }

    /// The baseline of a validated launch needs no request. `launchValidationToken` has just probed the volume of the
    /// first saved photo from the validated cursor, the baseline keeps that cursor, and the foreground monitor reads
    /// every event after it with its first poll. Only the local revisions come from this device, as in
    /// `monitorToken`. Access that is lost, a lost continuity, and a failed request of that probe end the launch in
    /// `launchValidationToken` before this runs. Limit: the baseline probe that this replaces asked the volume of the
    /// current photos root. If that volume differs from the saved one (volume recreated or migrated) and only that
    /// probe failed, the old launch refreshed; this one is validated, and the first poll of the monitor meets the error.
    func monitorBaseline(for validationToken: String) async throws -> String {
        try await withOpenSession(cause: .local) { bridge in
            guard let remoteRevision = LibraryChangeMonitorSeedPolicy.remoteRevision(from: validationToken) else {
                return validationToken
            }
            return LibraryChangeMonitorSeedPolicy.baseline(
                validatedRemoteRevision: remoteRevision,
                observedMonitorToken: try bridge.localRevisions().monitorToken(for: remoteRevision))
        }
    }

    func launchValidationToken(for snapshot: CachedTimelineSnapshot) async throws -> String {
        try await withOpenSession(cause: .timelineValidation) { bridge in
            guard !bridge.needsContinuityProof else { throw TimelineContinuityRecoveryPendingError() }
            if let volumeID = snapshot.probeVolumeID {
                let cursor = TimelineInventoryValidationTokenPolicy.remoteEventToken(
                    from: snapshot.validationToken
                )
                let probe = try await bridge.volumeEventProbe(
                    volumeID: volumeID,
                    cursor: cursor,
                    priority: .userInitiated
                )
                if probe.scopeAccessLost { throw DriveEventScopeAccessLostError() }
                if probe.requiresAuthoritativeRefresh { try bridge.requireContinuityRecovery() }
                guard !bridge.needsContinuityProof else { throw TimelineContinuityRecoveryPendingError() }
                let remoteToken = try bridge.eventCursor(from: probe)
                return TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: remoteToken)
            }
            return try await bridge.launchValidationTokenImpl()
        }
    }

    private func launchValidationTokenImpl() async throws -> String {
        let root = try await resolvePhotosRoot()
        let cursor = TimelineInventoryValidationTokenPolicy.remoteEventToken(
            from: timelineStore?.validationToken()
        )
        let probe = try await volumeEventProbe(
            volumeID: root.volumeID,
            cursor: cursor,
            priority: .userInitiated
        )
        if probe.scopeAccessLost { throw DriveEventScopeAccessLostError() }
        if probe.requiresAuthoritativeRefresh { try requireContinuityRecovery() }
        guard !needsContinuityProof else { throw TimelineContinuityRecoveryPendingError() }
        let remoteToken = try eventCursor(from: probe)
        return TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: remoteToken)
    }

    private func sdkTimelineItems(in root: SDKNodeUid) async throws -> [PhotoTimelineItem] {
        #if DEBUG
            if let sdkTimelineItemsForTesting { return sdkTimelineItemsForTesting }
        #endif
        let collector = SDKEnumerationCollector<PhotoTimelineItem>()
        return try await SDKCancellableOperation.run { [photosClient] cancellationToken in
            try await photosClient.enumerateTimeline(
                in: root,
                cancellationToken: cancellationToken,
                onPhotoEnumerated: { result in collector.receive(result) }
            )
            return try collector.collected()
        } cancel: { [photosClient] cancellationToken in
            try? await photosClient.cancelEnumerateTimeline(cancellationToken: cancellationToken)
        }
    }

    private func volumeEventProbe(
        volumeID: String,
        cursor: String?,
        priority: ProtonRequestPriority
    ) async throws -> SDKEventCursorResult {
        try beginContinuityProbe()
        let accumulator = SDKEventCursorAccumulator(cursor: cursor)
        defer {
            if accumulator.observedContinuityLoss { try? requireContinuityRecovery() }
            finishContinuityProbe()
        }
        #if DEBUG
            let afterEnumeration = afterSDKEventEnumerationForTesting
        #endif
        return try await ProtonRequestContext.$priority.withValue(priority) {
            try await SDKCancellableOperation.run { [photosClient] cancellationToken in
                try await photosClient.enumerateEvents(
                    treeEventScopeId: volumeID,
                    cursor: cursor,
                    cancellationToken: cancellationToken,
                    onDriveEventEnumerated: { result in accumulator.receive(result) }
                )
                #if DEBUG
                    await afterEnumeration?()
                #endif
                return try accumulator.result()
            } cancel: { [photosClient] cancellationToken in
                try? await photosClient.cancelEnumerateEvents(cancellationToken: cancellationToken)
            }
        }
    }

    private func eventCursor(from probe: SDKEventCursorResult) throws -> String {
        if probe.scopeAccessLost { throw DriveEventScopeAccessLostError() }
        guard let cursor = probe.cursor else { throw SDKEventCursorError.missingCursor }
        return cursor
    }

    /// An older active event cannot settle a local trash. Read the current link state when both routes return it.
    private func checkLocalRestores(
        in read: LibraryListingRead, volumeID: String
    ) async throws -> (confirmed: Set<PhotoUID>, unresolved: Bool) {
        let candidates = read.listed.intersection(read.restoredElsewhere)
            .intersection(recentlyDeleted.photosTrashedHereAwaitingLibrary)
        var confirmed = Set<PhotoUID>()
        var definitive = Set<PhotoUID>()
        for batch in Self.metadataBatches(candidates.map(\.nodeID).sorted()) {
            do {
                let details = try await driveSession.fetchAlbumPhotoMetadata(volumeID: volumeID, linkIDs: batch)
                let byID = Dictionary(grouping: details, by: \.link.linkID)
                for nodeID in batch {
                    guard let matches = byID[nodeID], matches.count == 1, let link = matches.first?.link,
                        link.type == 2, let state = link.state, state == 1 || state == 2
                    else { continue }
                    let uid = PhotoUID(volumeID: volumeID, nodeID: nodeID)
                    definitive.insert(uid)
                    if state == 1 { confirmed.insert(uid) }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                DebugLog.log("timeline: restore state could not be verified")
            }
        }
        return (confirmed, definitive != candidates)
    }

    private func localRevisions() throws -> TimelineLocalRevisions {
        try TimelineLocalRevisions(
            mediaType: timelineStore?.readMediaTypeEvidenceRevision() ?? 0,
            order: timelineOrderStore?.readRevision() ?? 0)
    }

    /// Returns the files that the events after the cached inventory token made active or removed. The Photos
    /// listing can lag the volume event feed: callers must not commit the new token until the active IDs are
    /// visible, and they drop the removed IDs from the listing. A server-requested full event refresh returns nil
    /// because no usable event evidence remains to validate. A nil `currentEventToken` reads whatever follows the cursor.
    func remoteEventChanges(
        since cachedEventToken: String?,
        currentEventToken: String?,
        volumeID: String
    ) async throws -> TimelineRemoteEventChanges? {
        guard let cachedEventToken,
            !cachedEventToken.isEmpty,
            cachedEventToken != currentEventToken,
            let photosShareID
        else { return TimelineRemoteEventChanges() }

        var eventID = cachedEventToken
        var visited = Set([cachedEventToken])
        var retainedEventCount = 0
        var canCompare = true
        var changes = TimelineRemoteEventChanges()
        var retried = false
        func readPage() async throws -> VolumeEventPage? {
            try Task.checkCancellation()
            let page: VolumeEventPage
            do {
                page = try await driveSession.fetchVolumeEvents(volumeID: volumeID, since: eventID)
            } catch is DecodingError where !retried {
                return nil
            }
            if page.requiresRefresh { return page }
            // Without a newer cursor to reach, a last empty page may repeat the cursor that it was asked for.
            let endsWhereItStarted =
                currentEventToken == nil && page.eventID == eventID && page.events.isEmpty && !page.hasMore
            guard page.isComplete, !visited.contains(page.eventID) || endsWhereItStarted else { return nil }
            if !page.hasMore, let target = currentEventToken, page.eventID != target, !visited.contains(target) {
                return nil
            }
            return page
        }
        // One rejected answer per range can be transient. Never advance the cursor from it.
        while true {
            var answer = try await readPage()
            if answer == nil, !retried {
                retried = true
                answer = try await readPage()
            }
            guard let page = answer, !page.requiresRefresh else { return nil }
            visited.insert(page.eventID)
            TimelineRemoteEventVisibilityPolicy.apply(
                page.events,
                photosShareID: photosShareID,
                to: &changes
            )
            if canCompare {
                retainedEventCount += page.events.count
                if changes.pages.count < TimelineEventDelta.maximumPages,
                    retainedEventCount <= TimelineEventDelta.maximumEvents
                {
                    changes.pages.append(page)
                } else {
                    changes.pages.removeAll()
                    canCompare = false
                }
            }
            eventID = page.eventID
            if !page.hasMore {
                changes.isWholeRange = true
                return changes
            }
        }
    }

    /// The app version and build that the event delta check counts for. A new version checks again from zero.
    static let eventDeltaAppVersion: String = {
        let info = AppBuildInfo()
        return "\(info.version ?? "?") (\(info.build ?? "?"))"
    }()

    /// What the update from the volume events left for this load.
    private enum EventDeltaUpdate {
        /// The update stopped before it read any link: the account is not qualified, the update is off, a listing is
        /// due, or the library is too small or the events too many for the update to save requests.
        case notRead
        /// The update read links and ended in a reason to list, or a read failed. A check would read the same links.
        case listed
        /// The planner gave a library that this load did not use: a kind of change that no check saw, or a count that
        /// could not be written. The check compares it with the listing and reads nothing again.
        case planned([PhotoItem])
        /// The new saved library, built off the actor that owns it.
        case use([TimelineSection])

        var readTheLinks: Bool {
            if case .notRead = self { return false }
            if case .listed = self { return true }
            return false
        }

        var planned: [PhotoItem]? {
            if case .planned(let items) = self { return items }
            return nil
        }
    }

    /// The saved library updated from the events that this load read, or the reason that the whole library is listed.
    /// It lists in every doubt: the checks of this account did not agree often enough or turned it off, the saved
    /// library was listed too long ago or too many updates ago, it is too small for the update to save requests, a
    /// read failed, the planner lists, or a kind of change in the update was never part of an agreeing check. A
    /// cancellation ends the load.
    private func updatedLibraryFromEvents(
        changes: TimelineRemoteEventChanges, cachedEventToken: String, startEventToken: String, root: SDKNodeUid,
        conditions: TimelineEventDelta.Conditions, mediaTypeEvidence: [String: String], mayReadMotions: Bool
    ) async throws -> EventDeltaUpdate {
        guard let timelineStore, let photosShareID else { return .notRead }
        guard !eventDeltaOff else {
            librarySupport.eventDeltaLastFallback = "switchedOff"
            return .notRead
        }
        let qualification = TimelineEventDeltaQualification(
            read: eventDeltaQualificationRead(), appVersion: Self.eventDeltaAppVersion)
        guard let qualification, qualification.allows([]) else {
            librarySupport.eventDeltaLastFallback = "notQualified"
            return .notRead
        }
        guard TimelineEventDeltaCadence.allowsUpdate(stored: timelineStore.eventDeltaCadence(), now: now()) else {
            librarySupport.eventDeltaLastFallback = "listingDue"
            return .notRead
        }
        // A count that cannot be read is zero, so the library is listed.
        guard
            TimelineEventDeltaCadence.savesRequests(
                librarySize: max(timelineStore.count(), eventDeltaLibrarySizeFloor),
                events: changes.pages.reduce(0) { $0 + $1.events.count })
        else {
            librarySupport.eventDeltaLastFallback = "notCheaper"
            return .notRead
        }
        // A check that still runs from the load before would read the same links once more.
        guard eventDeltaCheckTask == nil else {
            librarySupport.eventDeltaLastFallback = "checkRunning"
            return .notRead
        }
        guard
            let input = TimelineEventDeltaCheckInput.prepare(
                listed: [], pages: changes.pages, cachedEventToken: cachedEventToken,
                startEventToken: startEventToken, endEventToken: startEventToken,
                scope: .init(volumeID: root.volumeID, photosShareID: photosShareID, photosRootLinkID: root.nodeID),
                conditions: conditions, mediaTypeEvidence: mediaTypeEvidence, mayReadMotions: mayReadMotions,
                qualification: qualification,
                storedValidationToken: { timelineStore.validationToken() },
                motionRuleIsCurrent: { timelineStore.relatedVideosChosen(by: LivePhotoMotionLinks.rule) },
                savedItems: { TimelineLocalRebuild.savedItems(in: timelineStore, volumeID: root.volumeID) })
        else {
            librarySupport.eventDeltaLastFallback = "notPrepared"
            return .notRead
        }
        do {
            // The planner, the kinds of change and the sections sort the whole library: they run off this actor. The
            // saved library is read here, because its store belongs to this actor.
            let readers = eventDeltaReaders(input)
            let work = Task.detached(priority: .userInitiated) { [requestGovernor] in
                try await requestGovernor.causes.run(.timelineDelta, replacing: true) {
                    try await input.update(readFacts: readers.facts, readMotions: readers.motions)
                }
            }
            let outcome = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            guard case .items(let items, let sections, let kinds) = outcome else {
                if case .fallback(let reason) = outcome { librarySupport.eventDeltaLastFallback = reason }
                return .listed
            }
            guard qualification.allows(kinds) else {
                librarySupport.eventDeltaLastFallback = "kindNotChecked"
                return .planned(items)
            }
            // Both the qualification and the cadence must be writable before the update can replace a listing.
            guard saveEventDeltaState(qualification.stored, retryOnFailure: false) else {
                librarySupport.eventDeltaLastFallback = "qualificationNotSaved"
                return .planned(items)
            }
            let write = eventDeltaCadenceWrite ?? { timelineStore.setEventDeltaCadence($0) }
            guard
                TimelineEventDeltaCadence.claimUpdate(
                    stored: timelineStore.eventDeltaCadence(), now: now(), write: write)
            else {
                librarySupport.eventDeltaLastFallback = "countNotSaved"
                return .planned(items)
            }
            librarySupport.eventDeltaLastFallback = nil
            return .use(sections)
        } catch {
            // A cancellation ends the load, whatever its type: no listing request starts.
            if error is CancellationError || UploadError.isCancellation(error) || Task.isCancelled {
                throw CancellationError()
            }
            DebugLog.log("timeline: update from the volume events failed; listing the library - \(error)")
            librarySupport.eventDeltaLastFallback = "readFailed"
            return .listed
        }
    }

    /// The reads of the update and of its check: the details of links in batches of up to 150, and the videos of
    /// Live Photos with the saved videos holding. The same reads serve both, so the check shows how the update reads.
    private func eventDeltaReaders(
        _ input: TimelineEventDeltaCheckInput
    ) -> (
        facts: @Sendable ([String]) async throws -> [TimelineEventDelta.LinkFacts],
        motions: @Sendable ([String: [String]]) async throws -> [String: LivePhotoMotion]
    ) {
        let driveSession = driveSession
        return (
            facts: { [self] ids in
                var facts: [TimelineEventDelta.LinkFacts] = []
                for batch in Self.metadataBatches(ids) {
                    #if DEBUG
                        self.eventDeltaCheckObservation.record(ProtonRequestContext.priority)
                    #endif
                    facts += try await driveSession.fetchAlbumPhotoMetadata(
                        volumeID: input.plan.volumeID, linkIDs: batch
                    ).map(TimelineEventDelta.LinkFacts.init)
                }
                return facts
            },
            motions: { [self] asked in
                try await self.livePhotoMotions(
                    of: asked, volumeID: input.plan.volumeID, evidence: input.plan.mediaTypeEvidence,
                    allowMetadataRequests: input.mayReadMotions,
                    stored: TimelineEventDelta.storedMotions(asked: asked, saved: input.plan.saved))
            }
        )
    }

    /// A saved library that a listing built starts the count of updates again; any other load only moves the latest
    /// time that the state saw (`TimelineEventDeltaCadence.stored(after:previous:now:)`). A state that cannot be saved
    /// stays as it was, which lists sooner, never later.
    private func recordEventDeltaCadence(after source: TimelineInventorySource) {
        guard let timelineStore else { return }
        let previous = timelineStore.eventDeltaCadence()
        guard let next = TimelineEventDeltaCadence.stored(after: source, previous: previous, now: now()),
            next != previous
        else { return }
        if !timelineStore.setEventDeltaCadence(next) { DebugLog.log("timeline: event delta count not saved") }
    }

    #if DEBUG
        /// Lets a test fail the write of the count of updates.
        func failEventDeltaCadenceWrites() {
            eventDeltaCadenceWrite = { _ in false }
        }

        /// Lets a test run the update on a small library, which it does not use otherwise.
        func setEventDeltaLibrarySizeFloorForTesting(_ size: Int) {
            eventDeltaLibrarySizeFloor = size
        }
    #endif

    /// Starts the check unless one runs or the bridge shut down. True when it started.
    @discardableResult
    private func startEventDeltaCheck(_ input: TimelineEventDeltaCheckInput) -> Bool {
        guard !isShutDown, eventDeltaCheckTask == nil else { return false }
        eventDeltaCheckTask = Task(priority: .utility) { [weak self] in
            await self?.runEventDeltaCheck(input)
        }
        return true
    }

    /// Runs the check of the event delta (`TimelineEventDeltaCheckInput.perform`) and records its result. The work runs
    /// in a task of its own, off this actor: the planner and the comparison sort the whole library, and thumbnail and
    /// viewer calls must not wait behind them. Only the event probe and the writes return to the actor. At most
    /// `TimelineEventDelta.maximumRounds` rounds of details batches of up to 150 links, then one event probe. A result
    /// counts only when the event cursor did not move since the listing, so a change after the listing cannot turn the
    /// delta off. A failed read changes no count. A disagreement turns the delta off in memory first, so a failed
    /// write cannot keep it on, and it is written even while the bridge shuts down: the store closes after this task.
    private func runEventDeltaCheck(_ input: TimelineEventDeltaCheckInput) async {
        defer { eventDeltaCheckTask = nil }
        guard timelineStore != nil else { return }
        var qualification = input.qualification
        qualification.beginAttempt()
        // The last result can be lost when a check is interrupted. Block updates before reading any details.
        guard saveEventDeltaState(qualification.stored, retryOnFailure: false) else { return }
        let outcome: TimelineEventDeltaCheckOutcome?
        do {
            let readers = eventDeltaReaders(input)
            let work = Task.detached(priority: .utility) { [self, requestGovernor] in
                try await requestGovernor.causes.run(.timelineDelta, replacing: true) {
                    try await ProtonRequestContext.$priority.withValue(.background) {
                        try await input.perform(
                            readFacts: readers.facts, readMotions: readers.motions,
                            probeCursor: {
                                let probe = try await self.volumeEventProbe(
                                    volumeID: input.plan.volumeID, cursor: input.plan.cursor, priority: .background)
                                if probe.requiresAuthoritativeRefresh { try await self.requireContinuityRecovery() }
                                return TimelineEventDeltaCursorProbe(
                                    cursor: probe.cursor, scopeAccessLost: probe.scopeAccessLost,
                                    requiresAuthoritativeRefresh: probe.requiresAuthoritativeRefresh)
                            })
                    }
                }
            }
            outcome = try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
        } catch is CancellationError {
            outcome = nil
        } catch {
            DebugLog.log("timeline: event delta check skipped - \(error)")
            librarySupport.eventDeltaLastFallback = "readFailed"
            outcome = nil
        }
        qualification.finishAttempt()
        switch outcome {
        case nil, .cursorMoved:
            break
        case .fallback(let reason):
            librarySupport.eventDeltaLastFallback = reason
            qualification.recordFallback(reason: reason)
        case .compared(let agrees, let kinds, let hadEvents):
            if agrees {
                qualification.recordMatch(kinds: kinds, hadEvents: hadEvents)
            } else {
                // Off in memory first: a failed write below must not leave the delta on for this session.
                eventDeltaOff = true
                qualification.recordMismatch(kinds: kinds)
                DebugLog.log("timeline: event delta disagreed with the listing; off until the next app version")
            }
        }
        saveEventDeltaState(qualification.stored)
    }

    private func eventDeltaQualificationRead() -> StoredMetaValue {
        let stored = timelineStore?.eventDeltaQualification() ?? .absent
        switch TimelineMetadataStore.recoveryMarker(at: qualificationReservationURL) {
        case .stored:
            guard let state = TimelineEventDeltaQualification(read: stored, appVersion: Self.eventDeltaAppVersion),
                !state.isOff, !state.roleFieldMissing, !state.attemptInProgress
            else { return stored }
            return state.withoutCompletedMatches.stored.map(StoredMetaValue.stored) ?? .unreadable
        case .absent: return stored
        case .unreadable: return .unreadable
        }
    }

    /// Writes the state of the check. A write that fails is kept and tried again by the next load, so a disagreement
    /// that could not be written is not lost while this process runs.
    @discardableResult
    private func saveEventDeltaState(_ text: String?, retryOnFailure: Bool = true) -> Bool {
        guard let timelineStore, let text else { return false }
        // The marker keeps a failed database reservation from reopening an old qualification.
        if !retryOnFailure { try? Data().write(to: qualificationReservationURL, options: .atomic) }
        let write = eventDeltaQualificationWrite ?? { timelineStore.setEventDeltaQualification($0) }
        if write(text) {
            TimelineMetadataStore.removeRecoveryMarker(at: qualificationReservationURL)
            eventDeltaStatePending = nil
            return true
        }
        eventDeltaOff = true
        if retryOnFailure { eventDeltaStatePending = text }
        DebugLog.log("timeline: event delta check state not saved")
        return false
    }

    private func retryPendingEventDeltaState() {
        guard let text = eventDeltaStatePending else { return }
        saveEventDeltaState(text)
    }

    #if DEBUG
        /// Waits until a started check of the event delta ended.
        func waitForEventDeltaCheck() async {
            await eventDeltaCheckTask?.value
        }

        /// Starts a check of a test as a load would. True when it started.
        func startEventDeltaCheckForTesting(_ input: TimelineEventDeltaCheckInput) -> Bool {
            startEventDeltaCheck(input)
        }

        /// Makes a check count as running until the bridge shuts down, without any request.
        func holdEventDeltaCheckForTesting(until released: @escaping @Sendable () async -> Void) {
            eventDeltaCheckTask = Task { await released() }
        }

        /// Lets a test fail the write of the state of the check.
        func failEventDeltaQualificationWrites() {
            eventDeltaQualificationWrite = { _ in false }
        }

        /// Saves the attempt but fails any write of its outcome.
        func failEventDeltaQualificationResultWrites() {
            eventDeltaQualificationWrite = { [timelineStore] text in
                guard
                    TimelineEventDeltaQualification(read: .stored(text), appVersion: Self.eventDeltaAppVersion)?
                        .attemptInProgress == true
                else { return false }
                return timelineStore?.setEventDeltaQualification(text) == true
            }
        }

        func restoreEventDeltaQualificationWrites() {
            eventDeltaQualificationWrite = nil
        }

        /// Lets a test move the clock of the quiet window of the continuity recovery.
        func setContinuityClockForTesting(_ now: @escaping @Sendable () -> ContinuousClock.Instant) {
            continuityNow = now
        }

        var eventDeltaIsOffInMemory: Bool { eventDeltaOff }

        /// Turns the update off for the session, as a disagreeing check does.
        func turnEventDeltaOffForTesting() {
            eventDeltaOff = true
        }
    #endif

    /// Shares existing MIME batches with order inspection over one complete inventory snapshot.
    private func scheduleMediaTypeReconciliation(
        items: [PhotoItem], alreadyClassifiedNodeIDs: Set<String>
    ) {
        guard timelineStore != nil, !isShutDown else { return }
        let inventory = TimelineMetadataReconciliation.Inventory(
            items: items, classifiedNodeIDs: alreadyClassifiedNodeIDs,
            libraryID: items.first?.uid.volumeID ?? photosRoot?.volumeID)
        metadataReconciliation.schedule(inventory) { [weak self] pass in
            guard let self else { return }
            _ = try? await self.withOpenSession(cause: .reconcile, replacing: true) { bridge in
                await bridge.reconcileTimelineMetadata(pass: pass)
                // After the pass published its pages; the backfill never holds up a newer pass.
                if bridge.metadataReconciliation.isCurrent(pass) {
                    bridge.schedulePhotoNameBackfill(items: pass.inventory.items)
                }
            }
        }
    }

    private func reconcileTimelineMetadata(pass: TimelineMetadataReconciliation.Pass) async {
        guard metadataReconciliation.isCurrent(pass), !Task.isCancelled else { return }
        let measurement = workMeasurements.begin(.timelineReconcile)
        var measurementOutcome = SupportMeasurementOutcome.failure
        defer { measurement?.finish(Task.isCancelled ? .cancelled : measurementOutcome) }
        let pageReader = TimelineMetadataPageReader(
            inventory: pass.inventory, orderStore: timelineOrderStore, timelineStore: timelineStore)
        var changed = false
        defer {
            if !isShutDown, !Task.isCancelled, metadataReconciliation.isCurrent(pass), changed,
                timelineStore?.publishMediaTypeEvidenceRevision() == false
            {
                DebugLog.log("timeline: could not publish reconciled media-type revision")
            }
            if !isShutDown, !Task.isCancelled, metadataReconciliation.isCurrent(pass), pageReader.useOrderCache {
                do { _ = try timelineOrderStore?.publishCompletedSeconds() } catch {
                    timelineOrderStore?.rebuildUnlessBusy()
                    DebugLog.log("timeline: could not publish completed order evidence")
                }
            }
        }
        do {
            try await pageReader.prepare(isCurrent: { !self.isShutDown && self.metadataReconciliation.isCurrent(pass) })
            if !pageReader.useOrderCache, timelineOrderStore != nil {
                DebugLog.log("timeline: order cache unavailable; MIME reconciliation remains available")
            }
            try Task.checkCancellation()
            var resolvedContext: PhotosShareContext?
            var rootKey: UnlockableKey?
            var attemptedRootKey = false
            // Order data and file names share one root key read per pass.
            func passRootKey(_ context: PhotosShareContext) async throws -> UnlockableKey? {
                guard !attemptedRootKey else { return rootKey }
                attemptedRootKey = true
                do {
                    let source = try await fileSource()
                    rootKey = try await ProtonRequestContext.$priority.withValue(.maintenance) {
                        try await source.nodeKey(ofLinkID: context.rootLinkID)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    DebugLog.log("timeline: order key unavailable; MIME reconciliation continues")
                }
                return rootKey
            }
            let decoder = TimelineOrderMetadataDecoder()
            while true {
                try Task.checkCancellation()
                guard metadataReconciliation.isCurrent(pass) else { throw CancellationError() }
                let page = try await pageReader.nextPage(isCurrent: {
                    !self.isShutDown && self.metadataReconciliation.isCurrent(pass)
                })
                guard !page.isEmpty else { break }
                let context: PhotosShareContext
                if let resolvedContext {
                    context = resolvedContext
                } else {
                    context = try await photosShareContext()
                    resolvedContext = context
                }
                let candidates = page.filter { $0.uid.volumeID == context.volumeID }
                if candidates.isEmpty { continue }
                let nameToken = photoNames?.forgetToken
                let links = try await ProtonRequestContext.$priority.withValue(.maintenance) {
                    try await driveSession.fetchPhotoLinksMetadata(
                        shareID: context.shareID, linkIDs: candidates.map { $0.uid.nodeID })
                }
                try Task.checkCancellation()
                let evidence = Dictionary(
                    uniqueKeysWithValues: Self.mimeTypes(in: links).map { nodeID, mimeType in
                        (PhotoUID(volumeID: context.volumeID, nodeID: nodeID), mimeType)
                    })
                let result = timelineStore?.recordMediaTypeEvidence(evidence, publishRevision: false)
                guard result?.succeeded != false else {
                    throw NSError(
                        domain: "EncryptedMemories.MediaTypeReconciliation", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "media type checkpoint could not be saved"])
                }
                if (result?.changedRows ?? 0) > 0 {
                    mediaTypeCheckpointGeneration &+= 1
                    changed = true
                }
                if let photoNames, let nameKey = try await passRootKey(context) {
                    let read = PhotoNameFill.reader(crypto: crypto, parent: nameKey)
                    let names = read(links, Set(candidates.map(\.uid.nodeID)), context.volumeID)
                    // A failed or superseded write leaves the photos without rows; the name backfill reads them.
                    if photoNames.record(names, unlessForgottenSince: nameToken) == .failed {
                        DebugLog.log("timeline: file names not saved count=\(names.count); backfill retries")
                    }
                }
                var order: [PhotoUID: TimelineOrderMetadata] = [:]
                if candidates.contains(where: \.needsOrder) {
                    _ = try await passRootKey(context)
                    let requested = Dictionary(uniqueKeysWithValues: candidates.map { ($0.uid.nodeID, $0) })
                    // One parent ring for the links of this page; cleared when the page's loop ends or throws.
                    try await crypto.withOptionalParentRing(rootKey) { parentRing in
                        for link in links {
                            try Task.checkCancellation()
                            guard let id = link.linkID, let candidate = requested[id], candidate.needsOrder,
                                link.state == nil || link.state == 1
                            else { continue }
                            do {
                                if let xattr = link.xAttr ?? link.fileProperties?.activeRevision?.xAttr {
                                    guard let key = link.nodeKey, let passphrase = link.nodePassphrase, let parentRing
                                    else {
                                        continue
                                    }
                                    let unlocked = try parentRing.unlockNode(key: key, passphrase: passphrase)
                                    measurement?.record(.unlockSucceeded)
                                    let decrypted = try crypto.decryptXAttr(xattr, node: unlocked)
                                    measurement?.record(.decryptSucceeded)
                                    order[candidate.uid] = decoder.decode(decrypted)
                                } else {
                                    order[candidate.uid] = TimelineOrderMetadata()
                                }
                            } catch {
                                // A failed decryption stays unknown, so a later pass retries it. MIME evidence is independent.
                                PhotoDiagnostics.shared.increment("timeline.order.decryptFailure")
                            }
                            await Task.yield()
                        }
                    }
                }
                try Task.checkCancellation()
                if pageReader.useOrderCache,
                    timelineOrderStore?.record(order, classifiedUIDs: Set(evidence.keys)) == false
                {
                    throw TimelineOrderMetadataError.unavailable
                }
            }
            measurementOutcome = .success
        } catch is CancellationError {
            measurementOutcome = .cancelled
            DebugLog.log("timeline: metadata reconciliation cancelled; persisted pages will resume")
        } catch is TimelineOrderMetadataError {
            timelineOrderStore?.rebuildUnlessBusy()
            DebugLog.log("timeline: order cache rebuilt after a failed page")
        } catch {
            DebugLog.log("timeline: metadata reconciliation paused after a recoverable failure")
        }
    }

    private func orderedSections(_ sections: [TimelineSection]) -> [TimelineSection] {
        guard let timelineOrderStore else { return sections }
        return Self.orderSections(sections) { timelineOrderStore.enrich($0) }
    }

    private static func orderSections(
        _ sections: [TimelineSection], enrich: ([PhotoItem]) throws -> [PhotoItem]
    ) rethrows -> [TimelineSection] {
        try sections.map { section in
            TimelineSection(id: section.id, date: section.date, title: section.title, items: try enrich(section.items))
        }
    }

    /// Splits links into the web client's `fetch_metadata` batch size, which every metadata read stays within.
    private static func metadataBatches<Element>(_ items: [Element]) -> [[Element]] {
        items.chunked(by: UploadDedupePipeline.protonDuplicateBatchSize)
    }

    /// The MIME types that a `fetch_metadata` batch names, by link ID.
    private static func mimeTypes(in links: [AlbumPhotoLinkBody]) -> [String: String] {
        Dictionary(
            links.compactMap { link -> (String, String)? in
                guard let linkID = link.linkID, let mimeType = link.mimeType else { return nil }
                return (linkID, mimeType)
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// The MIME type and the decrypted name of each link that a `fetch_metadata` batch names, by link ID
    /// (`RelatedFileRead.files`). The photos root key decrypts the names.
    private static func relatedFiles(
        in links: [AlbumPhotoLinkBody], rootKey: () async throws -> UnlockableKey, crypto: DriveCrypto
    ) async throws -> [String: BurstFrameVerdicts.RelatedFile] {
        try await RelatedFileRead.files(
            in: links, rootKey: { DriveParentKeyRing(crypto: crypto, parent: try await rootKey()) },
            decrypt: { try $1.decryptName($0) })
    }

    /// The original of an edited photo of the own library, or nil. Each answer is kept for the session. A photo of
    /// the last authoritative listing without related files costs no request; otherwise one read of the photo's
    /// related files when no such listing ran, and one batched name read when it has related files.
    private func editedOriginalImpl(of item: PhotoItem) async throws -> PhotoItem? {
        if let known = editedOriginals[item.uid.nodeID] { return known }
        let root = try await resolvePhotosRoot()
        guard item.uid.volumeID == root.volumeID else { return nil }
        let related: [String]
        if let listed = relatedLinkIDsByMain?[item.uid.nodeID] {
            related = listed
        } else {
            related = try await driveSession.fetchRelatedPhotoLinkIDs(
                volumeID: root.volumeID, mainLinkID: item.uid.nodeID)
        }
        guard !related.isEmpty else {
            editedOriginals[item.uid.nodeID] = .some(nil)
            return nil
        }
        guard let shareID = photosShareID, let keySource = try? await fileSource() else { return nil }
        let links = try await driveSession.fetchEditedPhotoLinks(
            shareID: shareID, linkIDs: [item.uid.nodeID] + related)
        let files = try await Self.relatedFiles(
            in: links, rootKey: { try await keySource.nodeKey(ofLinkID: root.nodeID) }, crypto: crypto)
        let offer = Self.offeredOriginal(main: item.uid.nodeID, related: related, files: files)
        if offer?.revertible == false {
            showOnlyOriginals.insert(item.uid.nodeID)
        } else {
            showOnlyOriginals.remove(item.uid.nodeID)
        }
        let linkID = offer?.linkID
        let original = linkID.map {
            PhotoItem(
                uid: PhotoUID(volumeID: root.volumeID, nodeID: $0), captureTime: item.captureTime,
                mediaType: files[$0]?.mimeType ?? item.mediaType, durationSeconds: item.durationSeconds)
        }
        editedOriginals[item.uid.nodeID] = .some(original)
        return original
    }

    static func selectedOriginal(main: String, files: [String: BurstFrameVerdicts.RelatedFile]) -> String? {
        guard let name = files[main]?.name, let type = files[main]?.mimeType else { return nil }
        return EditedPhotoOriginal.linkID(
            mainName: name, isVideo: type.hasPrefix("video/"),
            related: files.compactMap { id, file in id == main ? nil : .init(linkID: id, name: file.name) })
    }

    /// The original to show, and whether the revert takes these related files.
    static func offeredOriginal(
        main: String, related: [String], files: [String: BurstFrameVerdicts.RelatedFile]
    ) -> (linkID: String, revertible: Bool)? {
        guard let linkID = selectedOriginal(main: main, files: files), let name = files[main]?.name else { return nil }
        do {
            _ = try rawCompanion(mainName: name, original: linkID, related: related, files: files)
            return (linkID, true)
        } catch {
            return (linkID, false)
        }
    }

    private static func rawCompanion(
        mainName: String, original: String, related: [String], files: [String: BurstFrameVerdicts.RelatedFile]
    ) throws -> String? {
        try EditedPhotoOriginal.rawCompanion(
            mainName: mainName, original: original,
            related: related.map { .init(linkID: $0, name: files[$0]?.name) },
            isAdditionalRAW: { UTType(filenameExtension: $0)?.conforms(to: .rawImage) == true })
    }

    /// The viewer can be stale. Prove the original against every current name, including on resume.
    func editedRevertNames(main: PhotoUID, original: PhotoUID) async throws -> EditedPhotoRevertSelection? {
        try await withOpenSession(cause: .carryOver) { bridge in
            try await bridge.editedRevertNamesImpl(main: main, original: original)
        }
    }

    private func editedRevertNamesImpl(main: PhotoUID, original: PhotoUID) async throws -> EditedPhotoRevertSelection? {
        let root = try await resolvePhotosRoot()
        guard main.volumeID == root.volumeID, original.volumeID == root.volumeID,
            let shareID = photosShareID
        else { throw DriveBridgeError.noPhotosShare }
        let related = try await driveSession.fetchRelatedPhotoLinkIDs(volumeID: root.volumeID, mainLinkID: main.nodeID)
        relatedLinkIDsByMain?[main.nodeID] = related
        editedOriginals[main.nodeID] = nil
        guard related.contains(original.nodeID) else { return nil }
        let keySource = try await fileSource()
        let links = try await driveSession.fetchEditedPhotoLinks(
            shareID: shareID, linkIDs: [main.nodeID] + related)
        let files = try await Self.relatedFiles(
            in: links, rootKey: { try await keySource.nodeKey(ofLinkID: root.nodeID) }, crypto: crypto)
        guard let selected = Self.selectedOriginal(main: main.nodeID, files: files),
            let mainName = files[main.nodeID]?.name, let originalName = files[original.nodeID]?.name
        else { throw AlbumReadIncompleteError() }
        guard selected == original.nodeID else { return nil }
        let raw = try Self.rawCompanion(mainName: mainName, original: selected, related: related, files: files)
        return (.init(main: mainName, original: originalName), Set(related), raw)
    }

    /// A listing without the given photos: its sections, and the burst entries that the burst catalog reads. A kept
    /// burst entry also loses them as related photos, so the burst viewer does not show them as members.
    static func removing(
        _ uids: Set<PhotoUID>, from sections: [TimelineSection], burstEntries: [PhotosListEntry]?
    ) -> (sections: [TimelineSection], burstEntries: [PhotosListEntry]?) {
        let nodeIDs = Set(uids.map(\.nodeID))
        let entries = burstEntries?.compactMap { entry -> PhotosListEntry? in
            guard !nodeIDs.contains(entry.linkID) else { return nil }
            guard entry.relatedPhotos.contains(where: { nodeIDs.contains($0.linkID) }) else { return entry }
            return PhotosListEntry(
                linkID: entry.linkID, captureTime: entry.captureTime, tags: entry.tags,
                relatedPhotos: entry.relatedPhotos.filter { !nodeIDs.contains($0.linkID) })
        }
        return (TimelineContentProjection(sections: sections).removing(uids).sections, entries)
    }

    /// Tag and album listings lag behind a trash like the library listing. They leave out the photos trashed here,
    /// but only the library listing ends a wait.
    private func withoutPhotosTrashedHere(_ sections: [TimelineSection]) -> [TimelineSection] {
        guard recentlyDeleted.hasPhotosAwaitingLibrary else { return sections }
        let read = LibraryListingRead(listed: Set(sections.lazy.flatMap(\.items).map(\.uid)), readAt: Date())
        let lagging = recentlyDeleted.lagging(in: read, now: read.readAt)
        guard !lagging.isEmpty else { return sections }
        return Self.removing(lagging, from: sections, burstEntries: nil).sections
    }

    /// The files among `missing` that the photos listing must still show; see `TimelineRemoteVisibilityRequirement`.
    private func filesTheListingMustShow(
        _ missing: Set<String>, uncertain: inout Set<String>
    ) async throws -> Set<String> {
        guard !missing.isEmpty, let photosShareID else { return missing }
        let links = try await driveSession.fetchLinkVisibility(
            shareID: photosShareID, linkIDs: missing.sorted(), requiresCompleteResponse: true)
        let mainIDs = TimelineRemoteVisibilityRequirement.mainPhotoLinkIDs(of: links)
        let mainPhotos = try await driveSession.fetchLinkVisibility(
            shareID: photosShareID, linkIDs: mainIDs.sorted(), requiresCompleteResponse: true)
        let awaited = TimelineRemoteVisibilityRequirement.awaited(missing, links: links, mainPhotos: mainPhotos)
        // Uncertain files keep their evidence, but do not prevent showing the other photos provisionally.
        for id in awaited {
            let link = links[id]
            let parent = link?.mainPhotoLinkID.flatMap { mainPhotos[$0] }
            if link?.hasExplicitState == false || parent?.hasExplicitState == false { uncertain.insert(id) }
        }
        return awaited
    }

    @discardableResult
    private func writeTimelineCache(
        _ sections: [TimelineSection], validationToken: String?, completesContinuityRecovery: Bool
    ) -> Bool {
        guard let store = timelineStore else { return false }
        let result = store.save(
            sections.flatMap(\.items), validationToken: validationToken,
            completesContinuityRecovery: completesContinuityRecovery)
        // Every load that saves chose its Live Photo motions with this rule; the next load trusts them.
        if result.succeeded, !store.markRelatedVideosChosen(by: LivePhotoMotionLinks.rule) {
            DebugLog.log("timeline: Live Photo motion mark not saved; the next load reads the types again")
        }
        if result.succeeded, result.sweptRows > 0 { timelineLostPhotos = true }
        if result.succeeded, !result.skippedUnchanged {
            let written = (librarySupport.savedLibraryWrittenAt ?? []) + [Date()]
            librarySupport.savedLibraryWrittenAt = Array(written.suffix(5))
        }
        if !result.succeeded {
            DebugLog.log("timeline: cache save failed - validation token not published")
        } else if result.skippedUnchanged {
            DebugLog.log("timeline: cache unchanged - save skipped (digest match)")
        } else {
            DebugLog.log(
                "timeline: cache saved gen=\(result.generation) upserts=\(result.upsertedRows) swept=\(result.sweptRows) ok=\(result.succeeded)"
            )
        }
        return result.succeeded
    }

    // MARK: - PhotoNameSearchProvider

    nonisolated func photoNameIndex() async -> PhotoNameIndex {
        photoNames?.index() ?? .empty
    }

    nonisolated func endPhotoNameSearch() async {
        photoNames?.endSearch()
    }

    /// Reads the names that no metadata page delivered, as its own operation after the pass returned.
    private func schedulePhotoNameBackfill(items: [PhotoItem]) {
        guard let photoNames, !isShutDown else { return }
        photoNameBackfill.schedule { [weak self] in
            _ = try? await self?.withOpenSession(cause: .photoNames, replacing: true) { bridge in
                await bridge.backfillPhotoNames(items: items, store: photoNames)
            }
        }
    }

    private func backfillPhotoNames(items: [PhotoItem], store: PhotoNameStore) async {
        func admitted() async -> Bool {
            await metadataReconciliation.waitUntilAPassMayRun() && !isShutDown
        }
        do {
            guard await admitted() else { return }
            let context = try await photosShareContextImpl()
            let outcome = try await PhotoNameFill.backfill(
                nodeIDs: items.compactMap { $0.uid.volumeID == context.volumeID ? $0.uid.nodeID : nil },
                volumeID: context.volumeID, store: store,
                permits: admitted,
                nameKey: {
                    // The stream source keeps the root key for the session, so a key read after a pass sends no
                    // request.
                    let source = try await self.fileSource()
                    let key = try await ProtonRequestContext.$priority.withValue(.maintenance) {
                        try await source.nodeKey(ofLinkID: context.rootLinkID)
                    }
                    return PhotoNameFill.reader(crypto: self.crypto, parent: key)
                },
                fetch: { linkIDs in
                    repeat {
                        let page: [AlbumPhotoLinkBody]? = try await LibraryBackgroundWindowPermit.step(
                            .timeline, LibraryBackgroundWorkTuning.metadataRequest
                        ) {
                            // Heat can change while waiting for the background turn. Give back the permit before waiting.
                            guard
                                LibraryResourcePolicy.lanes(
                                    for: .timelineOrderPass, LibraryRuntimeState.shared.snapshot()) > 0
                            else { return nil }
                            return try await self.driveSession.fetchPhotoLinksMetadata(
                                shareID: context.shareID, linkIDs: linkIDs)
                        }
                        if let page { return page }
                    } while await admitted()
                    throw CancellationError()
                })
            if outcome.requests > 0 {
                DebugLog.log(
                    "timeline: file names read requests=\(outcome.requests) superseded=\(outcome.superseded) "
                        + "deferred=\(outcome.deferred)"
                )
            }
        } catch is CancellationError {
            DebugLog.log("timeline: file name read cancelled; the next pass resumes it")
        } catch {
            DebugLog.log("timeline: file name read paused after a recoverable failure; the next pass resumes it")
        }
    }

    // MARK: - ThumbnailProvider

    func thumbnail(for uid: PhotoUID) async throws -> Data {
        try await withOpenSession(cause: .thumbnails) { bridge in
            try await bridge.singleThumbnail(uid, type: .thumbnail)
        }
    }

    // MARK: - ThumbnailBatchLoader

    func loadThumbnails(
        for uids: [PhotoUID],
        onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult {
        await loadThumbnails(for: uids, priority: .nearViewportScrollAhead, onLoaded: onLoaded)
    }

    func loadThumbnails(
        for uids: [PhotoUID],
        priority: ThumbnailPriority,
        onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult {
        do {
            return try await withOpenSession(cause: .thumbnails) { bridge in
                await bridge.loadThumbnailsImpl(for: uids, priority: priority, onLoaded: onLoaded)
            }
        } catch {
            return ThumbnailBatchLoadResult(batchError: "cancelled")
        }
    }

    private func loadThumbnailsImpl(
        for uids: [PhotoUID],
        priority: ThumbnailPriority,
        onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult {
        let failures = BatchFailureBox()
        let isInteractive = priority == .visibleNow
        let priorityScope = await requestGovernor.beginPriorityScope(
            priority.requestPriority,
            promoting: [.api, .storageDownload],
            suspending: isInteractive ? [.storageUpload] : []
        )
        do {
            try await ProtonRequestContext.$priority.withValue(priority.requestPriority) {
                try await SDKThumbnailReader.read(uids, type: .thumbnail, client: photosClient) { uid, answer in
                    switch answer {
                    case .data(let data): onLoaded(uid, data)
                    case .unavailable(let reason): failures.recordItem(uid, reason: reason)
                    case .notFound: failures.recordItem(uid, reason: SDKThumbnailReader.notFoundReason)
                    }
                }
            }
        } catch {
            failures.recordStream((error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
        await requestGovernor.endPriorityScope(priorityScope)
        let result = failures.result
        if result != .delivered {
            let sample = result.itemErrors.first.map { "\($0.key.nodeID.prefix(8))…: \($0.value)" } ?? "-"
            DebugLog.log(
                "[ThumbBatch] n=\(uids.count) itemErrors=\(result.itemErrors.count) (\(sample)) batchError=\(result.batchError ?? "-")"
            )
        }
        return result
    }

    /// Runs a viewer or export read: it promotes API and download requests and holds new uploads. The scope ends on
    /// every exit, also after an error. The thumbnail batch loader keeps its own scope, because it never throws.
    private func withViewerPriorityScope<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        let priorityScope = await requestGovernor.beginPriorityScope(
            .immediate,
            promoting: [.api, .storageDownload],
            suspending: [.storageUpload]
        )
        do {
            let result = try await operation()
            await requestGovernor.endPriorityScope(priorityScope)
            return result
        } catch {
            await requestGovernor.endPriorityScope(priorityScope)
            throw error
        }
    }

    // MARK: - FullMediaProvider

    func preview(for uid: PhotoUID) async throws -> Data {
        try await withOpenSession(cause: .viewer) { bridge in
            try await bridge.singleThumbnail(uid, type: .preview)
        }
    }

    func originalData(for uid: PhotoUID, onProgress: @escaping @Sendable (Double) -> Void) async throws -> Data {
        try await withOpenSession(cause: .viewer) { bridge in
            try await bridge.originalDataImpl(for: uid, onProgress: onProgress)
        }
    }

    func streamOriginalBytes(
        for uid: PhotoUID,
        onChunk: @escaping @Sendable (Data) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await withOpenSession(cause: .viewer) { bridge in
            try await bridge.streamOriginalBytesImpl(for: uid, onChunk: onChunk, onProgress: onProgress)
        }
    }

    private func streamOriginalBytesImpl(
        for uid: PhotoUID,
        onChunk: @escaping @Sendable (Data) async throws -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await withViewerPriorityScope {
            try await ProtonRequestContext.$priority.withValue(.immediate) {
                let source = try await fileSource()
                try await source.streamOriginalBytes(
                    uid: uid, keepsBlocks: true, onChunk: onChunk, onProgress: onProgress)
            }
        }
    }

    private func originalDataImpl(
        for uid: PhotoUID,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        try await withViewerPriorityScope {
            try await ProtonRequestContext.$priority.withValue(.immediate) {
                let source = try await fileSource()
                return try await source.originalData(uid: uid, onProgress: onProgress)
            }
        }
    }

    func writeOriginal(
        for uid: PhotoUID,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await withOpenSession(cause: .export) { bridge in
            try await bridge.writeOriginalImpl(for: uid, to: destination, onProgress: onProgress)
        }
    }

    private func writeOriginalImpl(
        for uid: PhotoUID,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fileManager = FileManager.default
        let partial = destination.deletingLastPathComponent().appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).partial"
        )
        try? fileManager.removeItem(at: partial)
        defer { try? fileManager.removeItem(at: partial) }

        let token = UUID()
        let sdkUID = SDKNodeUid(volumeID: uid.volumeID, nodeID: uid.nodeID)
        do {
            try await withViewerPriorityScope {
                try await writeOriginalFile(token: token, sdkUID: sdkUID, partial: partial, to: destination, onProgress)
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Self.originalTransferError(from: error)
        }
    }

    private func writeOriginalFile(
        token: UUID, sdkUID: SDKNodeUid, partial: URL, to destination: URL,
        _ onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fileManager = FileManager.default
        let operation = try await ProtonRequestContext.$priority.withValue(.immediate) {
            try await photosClient.downloadOperation(
                photoUid: sdkUID,
                destinationUrl: partial,
                cancellationToken: token,
                progressCallback: { onProgress($0.fractionCompleted) }
            )
        }
        // Keep the export's partial file and open-session lease alive until native cancel
        // has settled, even when the download's terminal callback arrives first.
        let verificationIssue = try await SDKCancellableOperation.run(token: token) { _ in
            try await operation.awaitDownloadWithResilience(
                operationalResilience: BasicOperationalResilience.default,
                onRetriableErrorReceived: { error in
                    DebugLog.log("original file transfer retry: \(error.localizedDescription)")
                }
            )
        } cancel: { _ in
            try? await operation.cancel()
        }
        try Task.checkCancellation()
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: partial)
        } else {
            try fileManager.moveItem(at: partial, to: destination)
        }
        onProgress(1)
        if let verificationIssue {
            DebugLog.log(
                "original file completed with verification warning: \(verificationIssue.localizedDescription)")
        }
    }

    /// Exports stop on a full device through `DeviceStorage.isOutOfSpace`, which cannot read the SDK's own
    /// error chain. Give that case the platform error and keep every other error unchanged.
    nonisolated static func originalTransferError(from error: any Error) -> any Error {
        originalTransferError(error, fileSystemCode: ProtonFailureClassifier.fileSystemError(error))
    }

    nonisolated static func originalTransferError(
        _ error: any Error,
        fileSystemCode: ProtonDriveSDKError.FileSystemErrorCode?
    ) -> any Error {
        guard fileSystemCode == .outOfSpace else { return error }
        return CocoaError(.fileWriteOutOfSpace, userInfo: [NSUnderlyingErrorKey: error])
    }

    private func singleThumbnail(_ uid: PhotoUID, type: ThumbnailData.ThumbnailType) async throws -> Data {
        try await withViewerPriorityScope {
            try await ProtonRequestContext.$priority.withValue(.immediate) {
                try await SDKThumbnailReader.readOne(uid, type: type, client: photosClient)
            }
        }
    }

    // MARK: - Photos root resolution

    private func resolvePhotosRoot() async throws -> SDKNodeUid {
        if let photosRoot { return photosRoot }
        let context = try await photosVolumeBootstrap.resolve()
        let root = SDKNodeUid(volumeID: context.volumeID, nodeID: context.rootLinkID)
        photosRoot = root
        photosShareID = context.shareID
        return root
    }

    /// The photos share context for the dedupe service - same discovery + cache as every other
    /// photos feature (`resolvePhotosRoot`).
    func photosShareContext() async throws -> PhotosShareContext {
        try await withOpenSession(cause: .photosRoot) { bridge in
            try await bridge.photosShareContextImpl()
        }
    }

    private func photosShareContextImpl() async throws -> PhotosShareContext {
        let root = try await resolvePhotosRoot()
        guard let shareID = photosShareID else { throw DriveBridgeError.noPhotosShare }
        return PhotosShareContext(volumeID: root.volumeID, shareID: shareID, rootLinkID: root.nodeID)
    }

    /// Lazily builds (and caches) the streaming/metadata source once the photos share id is known.
    private func fileSource() async throws -> PhotoVideoStreamSource {
        _ = try await resolvePhotosRoot()  // ensures photosShareID is populated
        guard let shareID = photosShareID else { throw DriveBridgeError.noPhotosShare }
        if let streamSource { return streamSource }
        let source = PhotoVideoStreamSource(session: driveSession, crypto: crypto, shareID: shareID)
        streamSource = source
        return source
    }

    // MARK: - PhotoLibraryProvider

    nonisolated func makeAlbumCatalogBackend() -> SDKAlbumCatalogBackend {
        SDKAlbumCatalogBackend(
            client: photosClient,
            admission: shutdownGate,
            sharedAlbumSnapshotCache: sharedAlbumSnapshotCache,
            presentationNodeReads: presentationNodeReads,
            requestCause: requestCause(.albums),
            workMeasurements: workMeasurements
        )
    }

    /// The five album writes (create, cover, delete, add, remove) over the SDK album calls. Every call
    /// addresses the account's own Photos volume.
    nonisolated func makeAlbumWriteBackend() -> SDKAlbumWriteBackend {
        SDKAlbumWriteBackend(
            client: photosClient,
            ownVolumeID: { [self] in try await photosShareContext().volumeID },
            admission: RequestAdmission(gate: shutdownGate, requestCause: requestCause(.albums))
        )
    }

    /// Refreshes the lightweight account snapshot used by Settings (email and Drive quota). The existing
    /// account-data request also updates the encrypted offline cache; it does not rebuild the signed-in client.
    func refreshAccountInfo() async throws {
        try await withOpenSession(cause: .account) { bridge in
            switch ProtonRequestContext.cause {
            case .accountForeground, .accountSettings:
                try await bridge.accountInfoRefreshes.run(bridge.uploadedBytes) {
                    try await bridge.refreshAccountInfoImpl()
                }
            default:
                // An explicit or quota refresh needs a new answer. Later automatic callers must not join
                // an older automatic operation either; its existing waiters still receive its result.
                await bridge.accountInfoRefreshes.invalidate()
                try await bridge.refreshAccountInfoImpl()
            }
        }
    }

    private func refreshAccountInfoImpl() async throws {
        let recordedBefore = uploadedBytes
        _ = try await driveSession.fetchAccountData()
        // Uploads recorded during the request stay counted; the response may not contain them yet.
        uploadedBytesInQuota = max(uploadedBytesInQuota, recordedBefore)
    }

    func recordCompletedUpload(bytes: Int64) {
        uploadedBytes += max(0, bytes)
    }

    func timeline(filter: PhotoFilter) async throws -> [TimelineSection] {
        // The all-photos filter starts or joins the shared full load, so it counts as that load.
        let cause: ProtonRequestCause = filter == .all ? .timelineFull : .timelineFilter
        return try await withOpenSession(cause: cause) { bridge in
            try await bridge.timelineImpl(filter: filter)
        }
    }

    /// Wired by the account composition. Every trash listing then authorizes what it shows.
    nonisolated func setIdentitiesOutsideInventoryObserver(
        _ observer: @escaping @Sendable (_ uids: [PhotoUID], _ sequence: UInt64, _ isComplete: Bool) async -> Void
    ) {
        identitiesOutsideInventoryObserver.set(observer)
    }

    private func timelineImpl(filter: PhotoFilter) async throws -> [TimelineSection] {
        switch filter {
        case .all:
            return try await loadTimelineSnapshotImpl().sections
        case .tag(let tag):
            let root = try await resolvePhotosRoot()
            let entries = try await driveSession.fetchPhotosList(volumeID: root.volumeID, tag: tag.rawValue)
            return try await withoutPhotosTrashedHere(filteredSections(entries, volumeID: root.volumeID))
        case .album(let id, _):
            let root = try await resolvePhotosRoot()
            let entries = try await driveSession.fetchAlbumPhotos(volumeID: root.volumeID, albumLinkID: id)
            return try await withoutPhotosTrashedHere(filteredSections(entries, volumeID: root.volumeID))
        case .sharedAlbum(let volumeID, let nodeID, _):
            // Shared albums live on another user's volume, so the owned-volume HTTP album route cannot list
            // them. The SDK catalog adapter is the only content source; it proves identity and capture time only.
            let items = try await makeAlbumCatalogBackend()
                .librarySourceItems(for: AlbumNodeIdentifier(volumeID: volumeID, nodeID: nodeID))
                .map(\.item)
                .sorted(by: TimelineOrder.areInIncreasingOrder)
            return [
                TimelineSection(
                    id: "shared-album", date: items.first?.captureTime ?? .distantPast, title: "", items: items)
            ]
        case .trash:
            let photos: [PhotoItem]
            do {
                photos = try await listTrash()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Offline or unreachable, Recently Deleted shows the last listing it received; the thumbnail crawl
                // already put its thumbnails on disk. Every other failure, such as a lost session, still shows.
                guard (error as NSError).domain == NSURLErrorDomain, let listing = recentlyDeleted.listing else {
                    throw error
                }
                DebugLog.log("trash: listing unreachable, showing the stored listing (\(listing.count) items)")
                PhotoDiagnostics.shared.increment("recentlyDeleted.storedListingShown")
                photos = listing
            }
            return [
                TimelineSection(id: "trash", date: photos.first?.captureTime ?? .distantPast, title: "", items: photos)
            ]
        case .albums, .sharedAlbums, .map, .duplicates, .smartCollection, .people, .person:
            return []  // album covers, the map, duplicate groups, or a part of the loaded library; no own timeline
        }
    }

    // MARK: - FavoritesProvider

    func favoriteUIDs() async throws -> Set<PhotoUID> {
        try await withOpenSession(cause: .favorites) { bridge in
            let root = try await bridge.resolvePhotosRoot()
            let entries = try await bridge.driveSession.fetchPhotosList(
                volumeID: root.volumeID,
                tag: LibraryPhotoTag.favorites.rawValue
            )
            return Set(entries.map { PhotoUID(volumeID: root.volumeID, nodeID: $0.linkID) })
        }
    }

    func setFavorites(_ uids: [PhotoUID], _ favorite: Bool) async throws {
        try await withOpenSession(cause: .favorites) { bridge in
            try await SDKFavoriteWriter(client: bridge.photosClient).setFavorites(uids, favorite: favorite)
        }
    }

    // MARK: - PhotoLibrarySaving

    func saveToLibrary(_ uids: [PhotoUID]) async throws -> PhotoLibrarySaveResult {
        try await withOpenSession(cause: .librarySave) { bridge in
            try await SDKPhotoLibrarySaver(client: bridge.photosClient).save(uids)
        }
    }

    // MARK: - TrashProvider

    /// The person moves photos to the trash.
    func trash(_ uids: [PhotoUID]) async throws {
        try await moveToTrash(uids, byPerson: true)
    }

    /// Pending deletions need the transport's proof when a request never started.
    func trashPending(_ uids: [PhotoUID]) async throws {
        try await moveToTrash(uids, byPerson: true) { _ in try Task.checkCancellation() }
    }

    /// The backup moves the photos that an edit replaced to the trash. This is no deletion by the person.
    /// Only an edit replacement of the backup trashes a replaced photo.
    func trashReplaced(_ uids: [PhotoUID]) async throws {
        try await requestGovernor.causes.run(.backup) { try await moveToTrash(uids) }
    }

    private func moveToTrash(
        _ uids: [PhotoUID], byPerson: Bool = false, beforeSend: (@Sendable ([String]) throws -> Void)? = nil
    ) async throws {
        try await withOpenSession(cause: .trashWrite) { bridge in
            try await bridge.seriesRestoreReplay.exclusive {
                try await bridge.moveToTrashImpl(uids, byPerson: byPerson, beforeSend: beforeSend)
            }
        }
    }

    private func moveToTrashImpl(
        _ uids: [PhotoUID], byPerson: Bool, beforeSend: (@Sendable ([String]) throws -> Void)?
    ) async throws {
        let root = try await resolvePhotosRoot()
        guard !root.volumeID.isEmpty, uids.allSatisfy({ $0.volumeID == root.volumeID }) else {
            throw DriveBridgeError.noPhotosShare
        }
        checkedSeriesRestoreCandidates = nil
        let pending = try await seriesRestoreReplay.prepareTrash(Set(uids), byPerson: byPerson)
        try Task.checkCancellation()
        var failure: DriveBatchActionError?
        do {
            try await driveSession.trash(
                volumeID: root.volumeID, linkIDs: uids.map(\.nodeID), requiresFreshProof: !byPerson,
                beforeSend: beforeSend)
        } catch let error as DriveBatchActionError {
            failure = error
        }
        let moved = failure.map { error in uids.filter { error.failure(for: [$0.nodeID]) == nil } } ?? uids
        if !moved.isEmpty {
            await recordTrashed(moved, volumeID: root.volumeID)
            if !pending.isEmpty {
                do { try await seriesRestoreReplay.confirmTrash(Set(moved), pending: pending) } catch {
                    // A local failure after dispatch cannot turn a confirmed move into an unsent request.
                    DebugLog.log("trash: series settlement deferred after confirmed move")
                }
            }
        }
        if let failure { throw failure }
    }

    private func recordTrashed(_ uids: [PhotoUID], volumeID: String) async {
        // The next library refresh drops these photos; they keep their thumbnails in Recently Deleted. They
        // join the stored listing at once, so a relaunch before the next listing keeps them too.
        let known = (timelineStore?.items(for: uids) ?? []).map {
            RecentlyDeletedItem.make(
                volumeID: $0.uid.volumeID, nodeID: $0.uid.nodeID, captureTime: $0.captureTime, isVideo: $0.isVideo)
        }
        recentlyDeleted.trashed(uids, items: known, at: now())
        recentlyDeletedStore.save(recentlyDeleted.persisted)
        // The launch shows the stored timeline before the next listing; it must not show these photos.
        timelineLocalMutationGeneration &+= 1
        timelineStore?.remove(uids)
        await reportRecentlyDeleted()
        // Debug-gated end-to-end verification: the moved links must actually surface in the volume trash
        // listing (this is the seam that silently broke before - trash "succeeded" but Recently Deleted
        // stayed empty). Costs one extra listing round-trip, only when the debug log is on.
        if DebugLog.isEnabled {
            let trashed = Set(
                (try? await driveSession.listTrash(volumeID: volumeID))?.compactMap(\.linkID) ?? []
            )
            let missing = uids.map(\.nodeID).filter { !trashed.contains($0) }
            DebugLog.log(
                "trash-verify: \(uids.count - missing.count)/\(uids.count) moved links visible in trash listing"
                    + (missing.isEmpty
                        ? "" : " MISSING=\(missing.map { $0.prefix(8) + "…" }.joined(separator: ","))"))
        }
    }

    /// Account startup resumes saved frame duties without restoring any still-trashed main photo.
    func startTrashedSeriesRestoreReplay() async {
        guard !isShutDown else { return }
        await seriesRestoreReplay.start(
            read: { [weak self] uids in
                guard let self else { throw CancellationError() }
                return try await self.readSeriesRestoreStates(uids)
            },
            restore: { [weak self] uids in
                guard let self else { throw CancellationError() }
                try await self.restoreSeriesFrames(uids)
            })
    }

    private func readSeriesRestoreStates(_ uids: [PhotoUID]) async throws -> [PhotoUID: RemoteLinkVisibility] {
        try await withOpenSession(cause: .trashWrite) { bridge in
            let context = try await bridge.photosShareContextImpl()
            guard uids.allSatisfy({ $0.volumeID == context.volumeID }) else { throw DriveBridgeError.noPhotosShare }
            let links = try await TrashedRelatedPhotos.checkedVisibility(
                session: bridge.driveSession, shareID: context.shareID, ids: uids.map(\.nodeID), retryOnRateLimit: true)
            return Dictionary(
                uniqueKeysWithValues: links.map { (PhotoUID(volumeID: context.volumeID, nodeID: $0.key), $0.value) })
        }
    }

    private func restoreSeriesFrames(_ uids: [PhotoUID]) async throws {
        try await withOpenSession(cause: .trashWrite) { bridge in
            let root = try await bridge.resolvePhotosRoot()
            guard uids.allSatisfy({ $0.volumeID == root.volumeID }) else { throw DriveBridgeError.noPhotosShare }
            try await bridge.driveSession.restore(volumeID: root.volumeID, linkIDs: uids.map(\.nodeID))
        }
    }

    func restore(_ uids: [PhotoUID]) async throws {
        try await withOpenSession(cause: .trashWrite) { bridge in
            try await bridge.seriesRestoreFlights.run(Set(uids)) {
                try await bridge.seriesRestoreReplay.exclusive {
                    try await bridge.restoreSeriesImpl(uids)
                }
            }
        }
    }

    private func restoreSeriesImpl(_ uids: [PhotoUID]) async throws {
        let root = try await resolvePhotosRoot()
        guard uids.allSatisfy({ $0.volumeID == root.volumeID }) else { throw DriveBridgeError.noPhotosShare }
        try await listTrashForRelatedPhotos(of: uids)
        var candidates = checkedSeriesRestoreCandidates ?? [:]
        if let journal = seriesRestoreReplay.journal {
            for record in try journal.records() where uids.contains(record.main) {
                candidates[record.main] = Array(Set((candidates[record.main] ?? []) + record.frames.map(\.uid)))
            }
        }
        var duties: [TrashedSeriesRestoreRecord] = []
        do {
            _ = try await TrashedRelatedPhotos.restore(
                uids, candidates: candidates,
                readLinks: { linkIDs in
                    let context = try await self.photosShareContextImpl()
                    // A foreground rate limit fails Restore before the main changes.
                    return try await TrashedRelatedPhotos.checkedVisibility(
                        session: self.driveSession, shareID: context.shareID, ids: linkIDs, retryOnRateLimit: false)
                },
                rereadLinks: { linkIDs in
                    let context = try await self.photosShareContextImpl()
                    return try await TrashedRelatedPhotos.checkedVisibility(
                        session: self.driveSession, shareID: context.shareID, ids: linkIDs, retryOnRateLimit: true)
                },
                restore: { photos in
                    try await self.driveSession.restore(volumeID: root.volumeID, linkIDs: photos.map(\.nodeID))
                },
                beforeMainRestore: { links, frames in
                    guard let journal = self.seriesRestoreReplay.journal else {
                        throw TrashedSeriesRestoreJournal.unavailable
                    }
                    duties = try uids.compactMap { main in
                        let owned = frames.filter { links[$0.nodeID]?.mainPhotoLinkID == main.nodeID }
                        guard !owned.isEmpty, let mainTrash = links[main.nodeID]?.trashTime else { return nil }
                        return TrashedSeriesRestoreRecord(
                            generation: UUID(), main: main, mainTrashTime: mainTrash,
                            frames: try owned.map { uid in
                                guard let trashTime = links[uid.nodeID]?.trashTime else {
                                    throw TrashedSeriesRestoreJournal.unavailable
                                }
                                return .init(uid: uid, mainPhotoLinkID: main.nodeID, trashTime: trashTime)
                            },
                            retryAt: Date().addingTimeInterval(self.seriesRestoreReplay.retry.delay(afterAttempts: 1)))
                    }
                    let mainTrashTimes = Dictionary(
                        uniqueKeysWithValues: uids.compactMap { uid in
                            links[uid.nodeID]?.trashTime.map { (uid, $0) }
                        })
                    try journal.record(duties, mainTrashTimes: mainTrashTimes)
                },
                resumeFrames: { mains in
                    await self.seriesRestoreReplay.resume(
                        duties.filter { mains.contains($0.main) },
                        read: { try await self.readSeriesRestoreStates($0) },
                        restore: { try await self.restoreSeriesFrames($0) })
                })
        } catch {
            await startTrashedSeriesRestoreReplay()
            throw error
        }
        timelineLocalMutationGeneration &+= 1
        recentlyDeleted.restored(uids)
        recentlyDeletedStore.save(recentlyDeleted.persisted)
        await reportRecentlyDeleted()
        await startTrashedSeriesRestoreReplay()
    }

    /// A failed or rate-limited discovery fails Restore before any photo changes.
    /// A cancelled URLSession request can throw URLError, so task cancellation remains authoritative.
    func listTrashForRelatedPhotos(of mains: [PhotoUID]) async throws {
        guard checkedSeriesRestoreCandidates == nil else { return }
        do {
            let root = try await resolvePhotosRoot()
            let files = try await TrashedRelatedPhotos.checkedTrash(
                session: driveSession, volumeID: root.volumeID, retryOnRateLimit: false)
            try Task.checkCancellation()
            checkedSeriesRestoreCandidates = TrashedRelatedPhotos.split(files, volumeID: root.volumeID).related
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    func emptyTrash() async throws {
        try await withOpenSession(cause: .trashWrite) { bridge in
            try await bridge.seriesRestoreReplay.exclusive {
                try await bridge.emptySeriesTrashImpl()
            }
        }
    }

    private func emptySeriesTrashImpl() async throws {
        let volumeID = try await resolvePhotosRoot().volumeID
        guard !volumeID.isEmpty, let journal = seriesRestoreReplay.journal,
            try journal.records().allSatisfy({ $0.main.volumeID != volumeID })
        else { throw TrashedSeriesRestoreJournal.unavailable }
        try await SDKCancellableOperation.run { [photosClient = photosClient] cancellationToken in
            try await photosClient.emptyTrash(cancellationToken: cancellationToken)
        } cancel: { [photosClient = photosClient] cancellationToken in
            try? await photosClient.cancelEmptyTrash(cancellationToken: cancellationToken)
        }
        checkedSeriesRestoreCandidates = [:]
        recentlyDeleted.emptied()
        recentlyDeletedStore.save(recentlyDeleted.persisted)
        await reportRecentlyDeleted()
    }

    // MARK: - Recently Deleted

    /// The photos of the stored listing, newest first, with the report sequence. The account composition registers
    /// them before the first cache sweep, so their thumbnails survive a launch before the route or a listing runs.
    /// `isComplete` is false while the trash is unknown (the stored listing could not be read and no listing applied
    /// yet): the photos can then lack trashed photos, and the thumbnail cache must not sweep by them.
    func recentlyDeletedReport() -> (uids: [PhotoUID], sequence: UInt64, isComplete: Bool) {
        recentlyDeletedReportSequence &+= 1
        return (recentlyDeleted.ordered, recentlyDeletedReportSequence, !recentlyDeleted.trashIsUnknown)
    }

    /// Lists the volume trash, stores the listing, and registers its photos for their thumbnails.
    private func listTrash(retryOnRateLimit: Bool = true) async throws -> [PhotoItem] {
        guard !isShutDown else { throw CancellationError() }
        let ticket = recentlyDeleted.beginListing()
        let root = try await resolvePhotosRoot()
        let files = try await driveSession.listTrash(volumeID: root.volumeID, retryOnRateLimit: retryOnRateLimit)
            .filter { $0.type != 1 && $0.type != 3 }  // drop folders + albums; keep files/unknown
        // Hide related photos (Live Photo videos, series frames), like the timeline; a restore of the main takes them.
        let links = TrashedRelatedPhotos.split(files, volumeID: root.volumeID).shown
        let photos =
            links
            .compactMap { l -> PhotoItem? in
                guard let id = l.linkID else { return nil }
                return RecentlyDeletedItem.make(
                    volumeID: root.volumeID,
                    nodeID: id,
                    captureTime: Date(timeIntervalSince1970: l.captureTime),
                    isVideo: l.mimeType?.hasPrefix("video/") == true)
            }
            .sorted(by: TimelineOrder.areInIncreasingOrder)
        guard !isShutDown else { throw CancellationError() }
        // A trash, restore, or Empty Trash request finished meanwhile, or a listing that started later was already
        // applied. Both are newer than this listing, so the route shows that state instead.
        let stored = recentlyDeleted.persisted
        switch recentlyDeleted.received(photos, ticket: ticket) {
        case .applied:
            checkedSeriesRestoreCandidates = nil
        case .overtakenByChange:
            // Photos that left the library meanwhile may still lack a listing. A background listing follows; when
            // this is the background listing itself, the next library refresh starts it.
            scheduleTrashListing()
            return recentlyDeleted.listing ?? photos
        case .superseded:
            return recentlyDeleted.listing ?? photos
        }
        if recentlyDeleted.persisted != stored {
            DebugLog.log("trash: listing has \(photos.count) items")
            recentlyDeletedStore.save(recentlyDeleted.persisted)
        }
        // A trashed photo left every inventory, so only this listing proves that the user may read it.
        await reportRecentlyDeleted()
        // Includes photos trashed here that the server does not list yet.
        return recentlyDeleted.listing ?? photos
    }

    func authoritativeLibraryAdmitted(_ items: [LibrarySourceItem]) async {
        guard !isShutDown, recentlyDeleted.hasRestoredPhotos else { return }
        let uids = Set(items.lazy.map(\.uid))
        if recentlyDeleted.libraryAdmitted(lists: uids.contains) {
            await reportRecentlyDeleted()
        }
    }

    private func reportRecentlyDeleted() async {
        let report = recentlyDeletedReport()
        await identitiesOutsideInventoryObserver.report(
            report.uids, sequence: report.sequence, isComplete: report.isComplete)
    }

    /// Lists the trash at maintenance priority once per session, so photos trashed on another device before this
    /// launch get their thumbnails (the crawl fetches them last), and again after a listing failed or went stale.
    /// A library refresh that lost photos lists the trash itself.
    private func scheduleTrashListing() {
        guard !isShutDown, trashListingTask == nil, recentlyDeleted.needsListing else { return }
        trashListingTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.listTrashInBackground()
        }
    }

    private func listTrashInBackground() async {
        defer { trashListingTask = nil }
        do {
            // The task inherited the cause of the load that scheduled it.
            _ = try await requestGovernor.causes.run(.trashList, replacing: true) {
                try await ProtonRequestContext.$priority.withValue(.maintenance) {
                    try await listTrash()
                }
            }
        } catch {
            DebugLog.log("trash: background listing failed - \(error)")
        }
    }

    /// Sections of a tag filter or an album. A failed type or name read leaves a Live Photo with several related files
    /// without its motion; the next open reads again.
    private func filteredSections(_ entries: [PhotosListEntry], volumeID: String) async throws -> [TimelineSection] {
        let read = timelineStore?.mediaTypeEvidenceForDisplay(volumeID: volumeID) ?? (types: [:], canRefine: true)
        let evidence = read.types
        let motions = try await livePhotoMotions(
            of: Self.livePhotos(in: entries), volumeID: volumeID, evidence: evidence,
            allowMetadataRequests: read.canRefine)
        return orderedSections(Self.group(entries, volumeID: volumeID, mediaTypeOverrides: evidence, motions: motions))
    }

    /// The related files of each Live Photo in `entries` in listing order, by link ID.
    private static func livePhotos(in entries: [PhotosListEntry]) -> [String: [String]] {
        Dictionary(
            entries.lazy.filter(\.isLivePhoto).map { ($0.linkID, $0.relatedLinkIDs) },
            uniquingKeysWith: { first, _ in first })
    }

    /// The motion of each of these Live Photos (`LivePhotoMotionLinks.motions`). A motion that this rule stored with the
    /// timeline holds without a read; the related files that still need a type or a name are read in metadata batches,
    /// a few at a time, and only the names that the rule asks for are decrypted. A failed read leaves those motions
    /// unknown without holding back the timeline cache: an unknown motion saves no related video, so the next refresh
    /// reads exactly those photos again.
    private func livePhotoMotions(
        of livePhotos: [String: [String]], volumeID: String, evidence: [String: String],
        allowMetadataRequests: Bool, stored givenStored: [String: LivePhotoMotion]? = nil
    ) async throws -> [String: LivePhotoMotion] {
        let stored =
            givenStored ?? LivePhotoMotionLinks.storedMotions(of: livePhotos, volumeID: volumeID, in: timelineStore)
        let answer = try await livePhotoMotionLinks.motions(
            of: livePhotos, stored: stored, evidence: evidence, allowFetch: allowMetadataRequests
        ) {
            [driveSession, photosShareID, crypto] linkIDs, nameLinkIDs, playbackPhotoIDs in
            guard let shareID = photosShareID else { throw DriveBridgeError.noPhotosShare }
            let start = Date()
            let batches = try await Self.concurrentMetadataBatches(linkIDs) { batch in
                try await driveSession.fetchPhotoLinksMetadata(shareID: shareID, linkIDs: batch)
            }
            // The stream source caches the root key.
            let answer = try await LivePhotoMotionLinks.answer(
                links: batches.flatMap { $0 }, nameLinkIDs: nameLinkIDs,
                rootKey: { try await self.fileSource().nodeKey(ofLinkID: try await self.resolvePhotosRoot().nodeID) },
                playbackPhotoIDs: playbackPhotoIDs, crypto: crypto)
            DebugLog.log(
                "timeline: read the type of \(linkIDs.count) Live Photo related files in \(batches.count) requests, "
                    + "\(Int(Date().timeIntervalSince(start) * 1000)) ms, names read \(answer.namesRead); "
                    + "\(stored.count) stored motions held")
            return answer
        }
        livePhotoMotionLinks.record(answer.read)
        return answer.motions
    }

    /// Reads `linkIDs` in metadata batches, at most `ProtonUploadDedupeService.remoteMetadataRequestConcurrency` at a
    /// time. The answers keep the batch order. The first failure cancels the other batches and ends the read.
    static func concurrentMetadataBatches<Answer: Sendable>(
        _ linkIDs: [String], read: @escaping @Sendable (_ batch: [String]) async throws -> Answer
    ) async throws -> [Answer] {
        try await BoundedConcurrency.throwingMap(
            metadataBatches(linkIDs), limit: ProtonUploadDedupeService.remoteMetadataRequestConcurrency
        ) { batch in
            try Task.checkCancellation()
            return try await read(batch)
        }
    }

    /// Builds timeline sections from direct-listing entries (tag filters + album contents). `motions` holds the motion
    /// of each Live Photo with several related files.
    static func group(
        _ entries: [PhotosListEntry],
        volumeID: String,
        mediaTypeOverrides: [String: String] = [:],
        motions: [String: LivePhotoMotion] = [:],
        sectionID: String = "filtered"
    ) -> [TimelineSection] {
        let burstMemberIDs = burstMemberLookup(from: entries)
        let photos =
            entries
            .map { e -> PhotoItem in
                photoItem(
                    from: e,
                    volumeID: volumeID,
                    mediaTypeOverride: mediaTypeOverrides[e.linkID],
                    motion: motions[e.linkID],
                    burstMemberIDs: burstMemberIDs[e.linkID] ?? []
                )
            }
            .sorted(by: TimelineOrder.areInIncreasingOrder)
        return [
            TimelineSection(id: sectionID, date: photos.first?.captureTime ?? .distantPast, title: "", items: photos)
        ]
    }

    // MARK: - EditedPhotoOriginalProviding

    func canRevert(toOriginalOf item: PhotoItem) async -> Bool { !showOnlyOriginals.contains(item.uid.nodeID) }

    func editedOriginal(of item: PhotoItem) async throws -> PhotoItem? {
        guard item.mayHaveEditedOriginal else { return nil }
        // An extra the person did not ask for: the lowest request class.
        return try await ProtonRequestContext.$priority.withValue(.maintenance) {
            try await withOpenSession(cause: .viewerOriginal) { bridge in
                try await bridge.editedOriginalImpl(of: item)
            }
        }
    }

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        try await withOpenSession(cause: .viewerMetadata) { bridge in
            try await bridge.metadataImpl(for: uid)
        }
    }

    func metadataPage(for uids: [PhotoUID]) async throws -> PhotoMetadataPage {
        try await withOpenSession(cause: .viewerMetadata) { bridge in
            let (reads, isCurrent) = try await SDKPhotoMetadataReader.readPage(
                for: uids, client: bridge.photosClient, sharing: bridge.presentationNodeReads,
                workMeasurements: bridge.workMeasurements)
            let values = try SDKPhotoMetadataReader.pageValues(
                for: uids, reads: reads, current: await isCurrent(), sessionClosed: bridge.isShutDown,
                record: bridge.recordMetadata)
            return (values, { await isCurrent() && !bridge.shutdownGate.isClosed })
        }
    }

    private func metadataImpl(for uid: PhotoUID) async throws -> PhotoMetadata {
        let read = try await SDKPhotoMetadataReader.read(
            for: uid, client: photosClient, sharing: presentationNodeReads, workMeasurements: workMeasurements)
        return recordMetadata(read, for: uid)
    }

    func recordMetadata(_ read: SDKPhotoMetadataReader.ReadResult, for uid: PhotoUID) -> PhotoMetadata {
        let metadata = read.metadata
        photoDetailsResolved(for: uid, order: read.timelineOrder, mimeType: metadata.mimeType)
        if let duration = metadata.durationSeconds {
            let result = timelineStore?.updateDurations([uid: duration])
            if result?.succeeded == false {
                DebugLog.log("timeline: could not persist video duration resolved from metadata")
            }
        }
        return metadata
    }

    // MARK: - BurstGroupProvider

    func burstGroup(containing uid: PhotoUID) async throws -> [PhotoItem] {
        try await withOpenSession(cause: .viewer) { bridge in
            try await bridge.burstGroupImpl(containing: uid)
        }
    }

    private func burstGroupImpl(containing uid: PhotoUID) async throws -> [PhotoItem] {
        let root = try await resolvePhotosRoot()
        let burstEntries: [PhotosListEntry]
        let lookup: [String: [String]]
        if let cached = burstCatalogEntries {
            // The cached tagged listing is complete. A missing UID is a confirmed non-member, not a reason to
            // enumerate the same potentially large bursts listing again.
            burstEntries = cached
            lookup = burstCatalogLookup
        } else {
            let fetched = try await driveSession.fetchPhotosList(
                volumeID: root.volumeID, tag: LibraryPhotoTag.bursts.rawValue)
            let fetchedLookup = Self.burstMemberLookup(from: fetched)
            burstCatalogEntries = fetched
            burstCatalogLookup = fetchedLookup
            burstEntries = fetched
            lookup = fetchedLookup
        }
        guard let relatedIDs = lookup[uid.nodeID], relatedIDs.count > 1 else { return [] }

        let entriesByID = Dictionary(burstEntries.map { ($0.linkID, $0) }, uniquingKeysWith: { first, _ in first })
        // Related files outside the bursts listing can be frames of another Proton client or the adjustment data of
        // an edit. One metadata read per open tells them apart by name and type; a reopen reuses the verdicts.
        let keySource = try? await fileSource()
        let checked = await BurstFrameVerdicts.frames(
            of: relatedIDs,
            listed: Set(entriesByID.keys),
            verdicts: burstFrameVerdicts
        ) { [driveSession, crypto, keySource, shareID = photosShareID, rootLinkID = root.nodeID] linkIDs in
            guard let shareID, let keySource else { throw DriveBridgeError.noPhotosShare }
            var links: [AlbumPhotoLinkBody] = []
            for batch in Self.metadataBatches(linkIDs) {
                links += try await ProtonRequestContext.$priority.withValue(.userInitiated) {
                    try await driveSession.fetchPhotoLinksMetadata(shareID: shareID, linkIDs: batch)
                }
            }
            // The stream source caches the root key.
            return try await Self.relatedFiles(
                in: links,
                rootKey: {
                    try await ProtonRequestContext.$priority.withValue(.userInitiated) {
                        try await keySource.nodeKey(ofLinkID: rootLinkID)
                    }
                }, crypto: crypto)
        }
        burstFrameVerdicts.merge(checked.verdicts)
        return Self.seriesAnswer(
            frames: checked.frames, containing: uid.nodeID, entriesByID: entriesByID, burstEntries: burstEntries,
            volumeID: root.volumeID, verdicts: checked.verdicts)
    }

    /// The read answer for the frames of a series, as `BurstGroupProvider` states it: every frame when two or more
    /// are left, the photo alone with only itself as a member when it is the one frame left, otherwise nothing.
    static func seriesAnswer(
        frames memberIDs: [String],
        containing nodeID: String,
        entriesByID: [String: PhotosListEntry],
        burstEntries: [PhotosListEntry],
        volumeID: String, verdicts: BurstFrameVerdicts = .init()
    ) -> [PhotoItem] {
        guard memberIDs.count > 1 else {
            // The other related files are no frames, so the photo is its own series. An empty answer would
            // read as a burst that could not be loaded.
            guard memberIDs == [nodeID], let entry = entriesByID[nodeID] else { return [] }
            return [Self.photoItem(from: entry, volumeID: volumeID, burstMemberIDs: memberIDs)]
        }

        let anchorEntry =
            entriesByID[nodeID]
            ?? burstEntries.first { entry in
                memberIDs.contains(entry.linkID)
            }
        let anchorTime = anchorEntry.map { Date(timeIntervalSince1970: $0.captureTime) } ?? .distantPast

        let related = Set(entriesByID[nodeID]?.relatedLinkIDs ?? [])
        return memberIDs.enumerated().map { offset, id in
            if let entry = entriesByID[id] {
                return Self.photoItem(from: entry, volumeID: volumeID, burstMemberIDs: memberIDs)
            }
            var frame = Self.syntheticBurstMember(
                id: id,
                volumeID: volumeID,
                memberIDs: memberIDs,
                anchorTime: anchorTime,
                offset: offset)
            if related.contains(id), verdicts.checked[id] == .image {
                frame.burstParentUID = PhotoUID(volumeID: volumeID, nodeID: nodeID)
            }
            return frame
        }
    }

    // MARK: - VideoStreamProvider

    func makeStreamingAsset(for uid: PhotoUID) async throws -> StreamingVideoAsset {
        try await withOpenSession(cause: .viewer) { bridge in
            try await bridge.makeStreamingAssetImpl(for: uid)
        }
    }

    private func makeStreamingAssetImpl(for uid: PhotoUID) async throws -> StreamingVideoAsset {
        try await withViewerPriorityScope { try await prepareStreamingAsset(for: uid) }
    }

    private func prepareStreamingAsset(for uid: PhotoUID) async throws -> StreamingVideoAsset {
        let source = try await ProtonRequestContext.$priority.withValue(.immediate) {
            try await fileSource()
        }
        // Throws `.notAVideo` cheaply for images, so the viewer falls back to its image path.
        let prepared = try await ProtonRequestContext.$priority.withValue(.immediate) {
            try await source.prepare(uid: uid)
        }
        let loader = ProtonVideoResourceLoader(
            prepared: prepared,
            source: source,
            crypto: crypto,
            admission: shutdownGate,
            requestCause: requestCause(.viewer)
        )
        // Unique per-item URL so AVFoundation never reuses a cached asset/loader across videos.
        let host = uid.nodeID.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "stream"
        let asset = AVURLAsset(url: URL(string: "protonvideo://\(host)")!)
        let queue = DispatchQueue(label: "me.proton.photos.video-loader")
        asset.resourceLoader.setDelegate(loader, queue: queue)
        // Fetch and decrypt the first blocks while AVFoundation still inspects the asset, so its own
        // start-of-playback decision can already count on served bytes.
        loader.primePlaybackStart()
        return StreamingVideoAsset(asset: asset, retaining: loader)
    }

    func prefetchEncrypted(for uid: PhotoUID) async throws {
        try await withOpenSession(cause: .viewer) { bridge in
            try await bridge.withViewerPriorityScope {
                try await ProtonRequestContext.$priority.withValue(.immediate) {
                    let source = try await bridge.fileSource()
                    try await source.prefetchEncrypted(uid: uid)
                }
            }
        }
    }

    // MARK: - Mapping

    /// Builds timeline sections from the SDK timeline. `livePhotoMotions` holds the motion of each Live Photo.
    static func group(
        _ items: [PhotoTimelineItem], videoNodeIDs: Set<String> = [],
        mediaTypeOverrides: [String: String] = [:],
        livePhotoMotions: [String: LivePhotoMotion] = [:],
        burstMemberIDs: [String: [String]] = [:]
    ) -> [TimelineSection] {
        let photos =
            items
            .map { item -> PhotoItem in
                let nodeID = item.nodeUid.nodeID
                let mediaType =
                    mediaTypeOverrides[nodeID]
                    ?? (videoNodeIDs.contains(nodeID) ? "video/quicktime" : "image/jpeg")
                let isVideo = mediaType.hasPrefix("video/")
                let motion = livePhotoMotions[nodeID] ?? .noVideo
                let relatedVideo = motion.linkID  // a live photo's paired video link, if any
                let burstMembers = burstMemberIDs[nodeID] ?? []
                var tags: Set<LibraryPhotoTag> = []
                if isVideo { tags.insert(.videos) }
                if relatedVideo != nil { tags.insert(.motionPhotos) }
                if burstMembers.count > 1 { tags.insert(.bursts) }
                return PhotoItem(
                    uid: PhotoUID(volumeID: item.nodeUid.volumeID, nodeID: nodeID),
                    captureTime: Date(timeIntervalSince1970: item.captureTime),
                    mediaType: mediaType,
                    isLivePhoto: motion.isLivePhoto,
                    isLoopingLivePhoto: motion.isLooping,
                    relatedVideoID: relatedVideo,
                    tags: tags,
                    burstMemberIDs: burstMembers)
            }
            // Ascending order places the oldest item at the top and the newest at the bottom.
            // The grid opens scrolled to the bottom so the newest photos are shown first. The
            // comparator is the canonical (t, vol, node) timeline order, matching the DB index, so
            // equal-second captures keep a stable position across refreshes and relaunches.
            .sorted(by: TimelineOrder.areInIncreasingOrder)

        // one continuous section - no per-day/month breaks. Apple's "All Photos" is a single
        // uninterrupted justified run, which also keeps pinch-zoom smooth (no divider lines to
        // disturb the re-justify) and makes thumbnail sizing consistent across the whole library.
        return [TimelineSection(id: "all", date: photos.first?.captureTime ?? .distantPast, title: "", items: photos)]
    }

    private static func tags(from rawValues: [Int]) -> Set<LibraryPhotoTag> {
        Set(rawValues.compactMap(LibraryPhotoTag.init(rawValue:)))
    }

    private static func photoItem(
        from entry: PhotosListEntry,
        volumeID: String,
        mediaTypeOverride: String? = nil,
        motion: LivePhotoMotion? = nil,
        burstMemberIDs: [String] = []
    ) -> PhotoItem {
        let mediaType =
            mediaTypeOverride
            ?? (entry.tags.contains(LibraryPhotoTag.videos.rawValue) ? "video/quicktime" : "image/jpeg")
        let isVideo = mediaType.hasPrefix("video/")
        var tags = Self.tags(from: entry.tags)
        tags.remove(.videos)
        if isVideo { tags.insert(.videos) }
        if burstMemberIDs.count > 1 { tags.insert(.bursts) }
        let motion: LivePhotoMotion =
            entry.isLivePhoto
            ? motion ?? LivePhotoMotionLinks.motion(among: entry.relatedLinkIDs, mimeTypes: [:], names: [:]) : .noVideo
        return PhotoItem(
            uid: PhotoUID(volumeID: volumeID, nodeID: entry.linkID),
            captureTime: Date(timeIntervalSince1970: entry.captureTime),
            mediaType: mediaType,
            isLivePhoto: motion.isLivePhoto,
            isLoopingLivePhoto: motion.isLooping,
            relatedVideoID: motion.linkID,
            tags: tags,
            burstMemberIDs: burstMemberIDs
        )
    }

    private static func syntheticBurstMember(
        id: String,
        volumeID: String,
        memberIDs: [String],
        anchorTime: Date,
        offset: Int
    ) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: volumeID, nodeID: id),
            captureTime: anchorTime.addingTimeInterval(Double(offset) * 0.001),
            mediaType: "image/jpeg",
            tags: [.bursts],
            burstMemberIDs: memberIDs
        )
    }

    private static func burstMemberLookup(from entries: [PhotosListEntry]) -> [String: [String]] {
        let candidates =
            entries
            .filter { $0.tags.contains(LibraryPhotoTag.bursts.rawValue) }
            .map {
                BurstGroupCandidate(
                    id: $0.linkID,
                    relatedIDs: $0.relatedPhotos.map(\.linkID),
                    captureTime: Date(timeIntervalSince1970: $0.captureTime)
                )
            }
        return BurstGroupResolver.memberLookup(candidates: candidates)
    }
}

private extension ThumbnailPriority {
    var requestPriority: ProtonRequestPriority {
        switch self {
        case .visibleNow: .immediate
        case .zoomAnchorAndFocusRow: .userInitiated
        case .likelyZoomOutTargetCoverage, .nearViewportScrollAhead: .foregroundPrefetch
        case .idleLibraryCrawl: .maintenance
        }
    }
}

// MARK: - PhotoUploading (UploadFeature seam)

/// Library upload via the SDK's `EncryptedMemoriesClient`. The SDK resolves the photos root itself, encrypts
/// + streams blocks (through `SDKHttpClient.requestUploadToStorage`), and returns the new node id. The
/// queue/state-machine lives in the pure `UploadManager`; this is just the transport.
extension DriveSDKBridge: PhotoUploading {
    nonisolated func reserveNetwork(allowsExpensiveNetwork: Bool) async throws -> UploadNetworkReservation {
        try await uploadNetworkAdmission.reserve(allowsExpensiveNetwork: allowsExpensiveNetwork)
    }

    nonisolated var capabilities: UploadBackendCapabilities {
        // The SDK exposes operation-level pause/resume, but we drive uploads through the `uploadPhoto`
        // convenience (no held operation), so in-flight pause isn't wired: queued items pause at the
        // queue level; cancelled/failed items retry from the start (honestly, not byte-resumed).
        .sdkUploader
    }

    /// Compares the file with the account's remaining Drive storage: the last account refresh minus what this session
    /// uploaded since. When it does not fit, the account data is refreshed first, at most once a minute, because the
    /// person may have freed space or upgraded; checks during a refresh wait for it, and a cancelled check stops
    /// waiting at once. Without a known quota the upload proceeds; Proton then decides.
    nonisolated func ensureRemoteCapacity(forBytes bytes: Int64, filename: String) async throws {
        guard bytes > 0, let available = await remainingDriveBytes(), bytes > available else { return }
        try? await refreshQuotaIfDue()
        guard let refreshed = await remainingDriveBytes(), bytes > refreshed else { return }
        DebugLog.log("[Upload] storage full file=\(filename) needs=\(bytes) left=\(refreshed)")
        throw UploadError.accountStorageFull(filename, requiredBytes: bytes, availableBytes: max(0, refreshed))
    }

    func remainingDriveBytes(refresh: Bool = false) async -> Int64? {
        if refresh, (try? await refreshQuotaIfDue(force: true)) == nil { return nil }
        let quota = await MainActor.run { () -> (used: Int64, max: Int64)? in
            guard let used = AccountInfo.shared.driveUsedSpaceBytes,
                let maximum = AccountInfo.shared.driveMaxSpaceBytes, maximum > 0
            else { return nil }
            return (used, maximum)
        }
        guard let quota else { return nil }
        return quota.max - quota.used - (uploadedBytes - uploadedBytesInQuota)
    }

    /// Reopening the queue can request fresh quota within the minute. Concurrent checks share a refresh, which
    /// belongs to no single check, so cancelling one check neither cancels it nor keeps that check waiting.
    private func refreshQuotaIfDue(force: Bool = false) async throws {
        if let quotaRefresh { return try await quotaRefresh.valueUntilCancelled() }
        let now = ContinuousClock.now
        if !force, let lastQuotaRefreshAt, lastQuotaRefreshAt.duration(to: now) < .seconds(60) { return }
        lastQuotaRefreshAt = now
        let refresh = Task {
            defer { self.quotaRefresh = nil }
            try await self.refreshAccountInfo()
        }
        quotaRefresh = refresh
        try await refresh.valueUntilCancelled()
    }

    /// The universal dedupe pipeline for this account: the SQLite identity manifest (per-account
    /// directory, purged on sign-out) + the Proton-keyed duplicate service. Built once at facade
    /// composition. If the manifest cannot open, return a fail-closed resolver: uploading without
    /// duplicate protection would risk library duplicates.
    nonisolated func makeUploadIdentityResolver() -> UploadIdentityResolverComposition {
        guard let store = UploadIdentityManifestStore(url: uploadManifestURL, policy: uploadManifestPolicy) else {
            DebugLog.log("[Dedupe] manifest store unavailable - uploads disabled")
            firstIndexBuildGate.open()
            return UploadIdentityResolverComposition(
                resolver: ShutdownGatedUploadIdentityResolver(
                    base: DedupeUnavailableIdentityResolver(),
                    admission: shutdownGate,
                    requestCause: requestCause(.backup)
                ),
                duplicateChecker: nil,
                identityStore: nil,
                contentIndex: nil,
                replacementJournal: nil,
                fingerprintCache: nil,
                close: {}
            )
        }
        // Nil when the journal file cannot be read: edits then keep their earlier uploads.
        let replacementJournal = EditReplacementJournalFileStore.shared(
            accountDataDirectory: uploadManifestURL.deletingLastPathComponent())
        let accountDirectory = uploadManifestURL.deletingLastPathComponent()
        // One cache for the whole account: the duplicate service invalidates it per link, the finder reads it.
        // Nil when the store cannot open: the ranking then reads every node as before.
        let fingerprintCache = ExactDuplicateFingerprintCache.open(
            accountDirectory: accountDirectory, policy: uploadManifestPolicy)
        if fingerprintCache == nil {
            DebugLog.log("[Dedupe] fingerprint store unavailable; rankings read every node")
        }
        let lineageStore = UploadRemoteLineageIndexStore(
            url:
                accountDirectory
                .appendingPathComponent(UploadRemoteLineageIndexStore.databaseFileName),
            policy: uploadManifestPolicy)
        if lineageStore == nil {
            DebugLog.log("[Dedupe] lineage index unavailable; reads remain incomplete")
        }
        let service = ProtonUploadDedupeService(
            session: driveSession,
            crypto: crypto,
            rootMaterialResolver: rootMaterialResolver,
            photosClient: photosClient,
            contentIndexStore: store,
            lineageIndexStore: lineageStore,
            firstBuildGate: firstIndexBuildGate,
            workMeasurements: workMeasurements,
            fingerprintCache: fingerprintCache
        ) { [self] in
            try await photosShareContext()
        }
        uploadDedupeService.withLock { $0 = service }
        let pipeline = UploadDedupePipeline(
            store: store,
            checker: service,
            currentClientUID: uploadClientUID,
            clientLedger: uploadClientLedger,
            replacementJournal: replacementJournal
        )
        return UploadIdentityResolverComposition(
            resolver: ShutdownGatedUploadIdentityResolver(
                base: pipeline, admission: shutdownGate, requestCause: requestCause(.backup)),
            duplicateChecker: service,
            identityStore: store,
            contentIndex: store,
            replacementJournal: replacementJournal,
            fingerprintCache: fingerprintCache,
            close: {
                lineageStore?.close()
                fingerprintCache?.close()
                replacementJournal?.close()
                store.close()
            }
        )
    }

    /// The album write service of Album Sync (create + add-photos crypto/REST over the Drive web API). Built once at
    /// facade composition; shares the bridge's session, crypto, and photos-share discovery.
    nonisolated func makeAlbumWriteService() -> ProtonAlbumWriteService {
        ProtonAlbumWriteService(
            session: driveSession,
            crypto: crypto,
            rootMaterialResolver: rootMaterialResolver,
            admission: shutdownGate,
            requestCause: requestCause(.albums)
        ) { [self] in
            try await photosShareContext()
        }
    }

    func upload(
        _ request: PhotoUploadRequest,
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        try await withOpenSession(cause: .backup) { bridge in
            try await bridge.uploadImpl(request, onProgress: onProgress)
        }
    }

    private func uploadImpl(
        _ request: PhotoUploadRequest,
        logging: UploadLogging = UploadLogging(),
        onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        guard !isShutDown else { throw CancellationError() }
        try Task.checkCancellation()
        // Fails closed: an upload without its reservation could run beside an upload of the other network kind and
        // send its bytes on a network that it must avoid.
        guard let reservation = request.networkReservation, reservation.isActive,
            uploadNetworkAdmission.issued(reservation),
            reservation.allowsExpensiveNetwork == request.allowsExpensiveNetwork
        else {
            throw UploadError.internalFailure(.networkReservationMissing)
        }
        expensiveUploadAccess.begin(allowsExpensiveNetwork: request.allowsExpensiveNetwork)
        defer { expensiveUploadAccess.end(allowsExpensiveNetwork: request.allowsExpensiveNetwork) }
        onProgress(UploadProgress(phase: .preparing))
        let isVideo = request.mediaType.hasPrefix("video/")
        let thumbnails = await UploadMediaProcessor.thumbnails(for: request.fileURL, isVideo: isVideo)
        try Task.checkCancellation()
        onProgress(UploadProgress(phase: .uploading, fraction: 0))
        do {
            // Secondary resources (a Live Photo's paired video) reference their primary. Core may
            // only know the primary's LINK id (from a duplicate-check row, which carries no
            // volume); every photo lives in the single photos volume, so an empty volumeID
            // resolves to the photos root's volume here at the transport boundary.
            var mainPhotoUid: SDKNodeUid?
            if let main = request.mainPhotoUID {
                let volumeID = main.volumeID.isEmpty ? try await resolvePhotosRoot().volumeID : main.volumeID
                try Task.checkCancellation()
                mainPhotoUid = SDKNodeUid(volumeID: volumeID, nodeID: main.nodeID)
            }
            try Task.checkCancellation()
            let operation = try await photosClient.uploadOperation(
                name: request.name,
                fileURL: request.fileURL,
                fileSize: request.fileSize,
                modificationTime: try SDKModificationTime.string(from: request.modificationDate),
                captureTime: request.captureTime,
                mainPhotoUid: mainPhotoUid,
                mediaType: request.mediaType,
                thumbnails: thumbnails,
                tags: Self.normalizedUploadTags(
                    requested: request.tags,
                    mediaType: request.mediaType,
                    isRelatedResource: mainPhotoUid != nil
                ),
                additionalMetadata: request.additionalMetadata.map {
                    AdditionalMetadata(name: $0.name, utf8JsonValue: $0.utf8JsonValue)
                },
                overrideExistingDraft: request.overrideExistingDraft,
                // From the dedupe pipeline's hashing phase - the SDK verifies the streamed bytes
                // against this digest server-side.
                expectedSHA1: request.expectedSHA1,
                cancellationToken: request.cancellationToken,
                progressCallback: { p in
                    onProgress(UploadProgress(phase: .uploading, fraction: p.fractionCompleted))
                }
            )
            let ids: UploadedFileIdentifiers
            do {
                try Task.checkCancellation()
                guard !operation.isCancellationRequested else { throw CancellationError() }
                try operation.claimStart()
                try Task.checkCancellation()
                ids = try await photosClient.startUpload(
                    operation: operation,
                    onRetriableErrorReceived: { _ in }
                )
            } catch {
                // The SDK deliberately keeps a cancelled operation's server draft so callers that
                // retain the operation can resume it. We do not support relaunch-resume, therefore
                // losing this local operation without disposal would strand the name indefinitely.
                if error is CancellationError || ProtonFailureClassifier.isSDKCancellation(error) {
                    do {
                        try await operation.cleanUpTemporaryState()
                    } catch let cleanupError {
                        // Keep cancellation semantics for the queue. A later same-client preflight
                        // can still replace the draft if Proton could not dispose it right now.
                        logging.cancellationCleanupFailed(filename: request.name, error: cleanupError)
                    }
                }
                await operation.releaseResources()
                throw error
            }
            await operation.releaseResources()
            recordCompletedUpload(bytes: request.fileSize)
            logging.completed(nodeID: ids.nodeUid.nodeID, filename: request.name)
            let uid = PhotoUID(volumeID: ids.nodeUid.volumeID, nodeID: ids.nodeUid.nodeID)
            if mainPhotoUid == nil {
                pendingUploadedNodeIDs.insert(uid.nodeID)
            }
            let evidence = timelineStore?.recordMediaTypeEvidence([uid: request.mediaType], publishRevision: false)
            if (evidence?.changedRows ?? 0) > 0 { timelineLocalMutationGeneration &+= 1 }
            return uid
        } catch {
            logging.failed(filename: request.name, error: error)
            if error is CancellationError || ProtonFailureClassifier.isSDKCancellation(error) {
                throw CancellationError()
            }
            // The related-file boundary maps typed codes; never format an SDK/filesystem message for it.
            guard logging.logFileDetails else { throw error }
            throw ProtonFailureClassifier.uploadError(from: error, filename: request.name)
        }
    }

    /// Standalone videos must carry Proton's tag 2 at creation; relying on asynchronous server
    /// classification produced valid movie bytes that every tag-driven timeline exposed as still
    /// images. A Live Photo's related motion resource is deliberately untagged so it cannot surface
    /// as a second standalone grid item.
    nonisolated static func normalizedUploadTags(
        requested: [Int],
        mediaType: String,
        isRelatedResource: Bool
    ) -> [Int] {
        var tags = Set(requested)
        if mediaType.lowercased().hasPrefix("video/") && !isRelatedResource {
            tags.insert(LibraryPhotoTag.videos.rawValue)
        } else {
            tags.remove(LibraryPhotoTag.videos.rawValue)
        }
        return tags.sorted()
    }

    func cancel(token: UUID) async {
        _ = try? await withOpenSession(cause: .backup) { bridge in
            do {
                try await bridge.photosClient.cancelUpload(with: token)
            } catch {
                // The SDK cancellation owner releases its token even when native cancellation fails.
                // Keep the queue's nonthrowing control seam, but preserve evidence for diagnostics.
                DebugLog.log("[Upload] native cancellation failed token=\(token) err=\(error)")
            }
        }
    }
}

// MARK: - Series (burst) writes

extension DriveSDKBridge: PhotoTagAdding {
    func addTags(_ tags: [Int], to uid: PhotoUID) async throws {
        try await withOpenSession(cause: .tags) { bridge in
            // Backup may know only the main photo's link id; see `PhotoUploadRequest.mainPhotoUID`.
            let volumeID = uid.volumeID.isEmpty ? try await bridge.resolvePhotosRoot().volumeID : uid.volumeID
            try await SDKPhotoTagAdder(client: bridge.photosClient).addTags(
                tags,
                to: SDKNodeUid(volumeID: volumeID, nodeID: uid.nodeID)
            )
        }
    }
}

extension DriveSDKBridge: EditReplacementRemote {}

extension DriveSDKBridge: EditedOriginalRevertRemote {
    /// The hidden original is read like a series member: the same node read supplies the metadata that the restored
    /// copy keeps, and the copy drops the sections that describe the edited photo.
    func originalSource(for uid: PhotoUID) async throws -> SeriesMemberSource {
        try await withOpenSession(cause: .carryOver) { bridge in
            try await SDKPhotoMetadataReader.seriesMemberSource(for: uid, client: bridge.photosClient)
        }
    }
}

extension DriveSDKBridge: ExactDuplicateRemote {
    nonisolated func requestFailure(_ error: any Error) -> FailureCause? {
        if ProtonFailureClassifier.containsSDKCancellation(error) { return .cancelled }
        if case .cancelled? = error as? ProtonAuthError { return .cancelled }
        return ProtonFailureClassifier.requestFailure(error)
    }

    func downloadRelatedFile(
        _ uid: PhotoUID, to destination: URL, allowsExpensiveNetwork: Bool
    ) async throws -> SeriesMemberSource {
        try await withOpenSession(cause: .duplicatesMerge) { bridge in
            try await bridge.relatedFileOperations.transfer.download(
                to: destination, allowsExpensiveNetwork: allowsExpensiveNetwork,
                source: { try await bridge.relatedFileOperations.source(bridge, uid) },
                stream: { consume in
                    try await bridge.relatedFileOperations.stream(bridge, uid, allowsExpensiveNetwork, consume)
                })
        }
    }

    func uploadRelatedFile(_ request: PhotoUploadRequest) async throws -> PhotoUID {
        // Own staging before session admission, so a closed session also removes its plaintext.
        try await relatedFileOperations.transfer.upload(request) { checked in
            try await self.withOpenSession(cause: .duplicatesMerge) { bridge in
                // The account check of every backup upload: a full account keeps the source before any transfer.
                // A fixed label replaces the name, because related-file copies never log private details.
                try await bridge.ensureRemoteCapacity(forBytes: checked.fileSize, filename: "related file")
                let reservation = try await bridge.reserveNetwork(
                    allowsExpensiveNetwork: checked.allowsExpensiveNetwork)
                defer { reservation.release() }
                try bridge.relatedFileOperations.transfer.checkMergeNetwork()
                var reserved = checked
                reserved.networkReservation = reservation
                return try await bridge.relatedFileOperations.upload(bridge, reserved)
            }
        }
    }

    /// A merge must not interrupt a pending series restore.
    func trashDuplicates(_ uids: [PhotoUID]) async throws {
        try await requestGovernor.causes.run(.duplicatesMerge) { try await moveToTrash(uids) }
    }

    func restoreDuplicates(_ uids: [PhotoUID]) async throws {
        try await requestGovernor.causes.run(.duplicatesMerge) { try await restore(uids) }
    }

    /// Reads the stored timeline, so ranking the photo to keep costs no request.
    func captureDates(of uids: [PhotoUID]) async -> [PhotoUID: Date] {
        let items =
            (try? await withOpenSession(cause: .local) { bridge in
                bridge.timelineStore?.items(for: uids) ?? []
            }) ?? []
        return Dictionary(items.map { ($0.uid, $0.captureTime) }, uniquingKeysWith: { first, _ in first })
    }

    /// Reads the stored timeline, so finding the candidates of possibly identical photos costs no request.
    func libraryItems() async -> [PhotoItem]? {
        try? await withOpenSession(cause: .local) { bridge in
            try bridge.timelineStore?.loadWithMoments(from: bridge.timelineOrderStore)
        }
    }

    /// Reads the node of each photo, so only the members of the groups that the screen ranks or merges cost a read.
    func nodeFacts(of uids: [PhotoUID]) async throws -> [PhotoUID: ExactDuplicateNodeFacts] {
        guard !uids.isEmpty else { return [:] }
        return try await duplicateRead { try await $0.nodeFacts(of: uids) }
    }

    func rankingFacts(of uids: [PhotoUID]) async throws -> DuplicateRankingFacts {
        try await duplicateRead { try await $0.rankingFacts(of: uids) }
    }

    func duplicateRead<T: Sendable>(
        _ read: @Sendable (SDKAlbumCatalogBackend) async throws -> T
    ) async throws -> T {
        do {
            return try await requestGovernor.causes.run(.duplicatesRead) {
                try await read(makeAlbumCatalogBackend())
            }
        } catch {
            // The duplicates code knows a lost connection only as a URL error.
            if ProtonFailureClassifier.containsSDKCancellation(error) { throw CancellationError() }
            throw ProtonFailureClassifier.relatedTransferSignal(error) ?? error
        }
    }
}

extension DriveSDKBridge: SeriesDissolutionRemote {
    func ownPhotosVolumeID() async throws -> String {
        try await withOpenSession(cause: .carryOver) { bridge in
            try await bridge.resolvePhotosRoot().volumeID
        }
    }

    func source(for member: PhotoUID) async throws -> SeriesMemberSource {
        try await withOpenSession(cause: .series) { bridge in
            try await SDKPhotoMetadataReader.seriesMemberSource(for: member, client: bridge.photosClient)
        }
    }

    func activeUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID> {
        try await withOpenSession(cause: .carryOver) { bridge in
            let context = try await bridge.photosShareContext()
            let active = try await bridge.driveSession.fetchActiveLinkIDs(
                shareID: context.shareID, among: Set(uids.map(\.nodeID)))
            return Set(uids.filter { active.contains($0.nodeID) })
        }
    }

    /// The roles of the series members. "Keep only favorites" names the members that stay in the library
    /// without a reported role in its completion notice, so this read must not stand on a cut-short answer:
    /// the server can hide a photo behind its trashed main photo, and the notice would promise grid
    /// visibility the photo does not have. A cut-short answer therefore throws before anything is trashed,
    /// like the dedupe reads that protect backups. Nil for a member means the server no longer knows it.
    func memberRoles(of uids: [PhotoUID]) async throws -> [PhotoUID: RemoteLinkVisibility] {
        guard !uids.isEmpty else { return [:] }
        return try await withOpenSession(cause: .series) { bridge in
            let context = try await bridge.photosShareContext()
            let links = try await bridge.driveSession.fetchLinkVisibility(
                shareID: context.shareID, linkIDs: uids.map(\.nodeID), requiresCompleteResponse: true,
                requiresExplicitPhotoRole: true)
            return Dictionary(
                uids.compactMap { uid in links[uid.nodeID].map { (uid, $0) } }, uniquingKeysWith: { first, _ in first })
        }
    }

    func favoriteUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID> {
        guard !uids.isEmpty else { return [] }
        // One tag listing per operation. It lists the main photos that carry the favorites tag; the listing hides
        // related photos. A per-node tag read exists (`fetchAlbumPhotoMetadata` reads `Photo.Tags`), but it is not
        // shown to answer the same as the listing for every photo asked here, so this path keeps the listing.
        let favorites = try await requestGovernor.causes.run(.carryOver) { try await favoriteUIDs() }
        return Set(uids.filter(favorites.contains))
    }

    func markFavorite(_ uids: [PhotoUID]) async throws {
        // `setFavorites` throws unless every node confirms the tag, so a partial write never counts as success.
        try await requestGovernor.causes.run(.carryOver) { try await setFavorites(uids, true) }
    }

    /// The series dissolution moves the main photos of a dissolved series to the trash; their related photos follow them.
    /// This is no deletion by the person.
    func trashSeries(_ uids: [PhotoUID], beforeSend: @escaping @Sendable () throws -> Void) async throws {
        try await requestGovernor.causes.run(.series) {
            try await moveToTrash(uids) { _ in
                try Task.checkCancellation()
                try beforeSend()
            }
        }
        try await withOpenSession(cause: .local) { bridge in
            // The cached bursts listing still names the trashed series; the next lookup must read it again.
            bridge.burstCatalogEntries = nil
            bridge.burstCatalogLookup = [:]
        }
    }

    /// The dissolution of this account's series. It shares the duplicate service with uploads, so both see
    /// one remote content index. Nil when the upload manifest is unavailable, as uploads are then disabled.
    nonisolated func makeSeriesDissolution(
        duplicateChecker: (any UploadDuplicateChecking)?,
        albums: any SeriesAlbumCarryOver
    ) -> SeriesDissolutionOrchestrator? {
        guard let duplicateChecker else { return nil }
        let accountDataDirectory = uploadManifestURL.deletingLastPathComponent()
        return SeriesDissolutionOrchestrator(
            remote: self,
            albums: albums,
            uploader: self,
            duplicateChecker: duplicateChecker,
            journalStore: SeriesDissolutionJournalFileStore(accountDataDirectory: accountDataDirectory),
            // The shared account gate: bridge teardown cancels and joins a running dissolution before the
            // sign-out purge removes the journal directory.
            admission: shutdownGate,
            tempDirectory: accountDataDirectory.appendingPathComponent("series-dissolution-temp", isDirectory: true),
            currentClientUID: uploadClientUID
        )
    }

    /// The revert to original of this account's edited photos. It shares the duplicate service with uploads, like the
    /// series dissolution. Nil when the upload manifest is unavailable, as uploads are then disabled.
    nonisolated func makeEditedOriginalRevert(
        duplicateChecker: (any UploadDuplicateChecking)?,
        albums: any SeriesAlbumCarryOver
    ) -> EditedOriginalRevert? {
        guard let duplicateChecker else { return nil }
        let accountDataDirectory = uploadManifestURL.deletingLastPathComponent()
        return EditedOriginalRevert(
            remote: self,
            albums: albums,
            copier: RelatedPhotoCopier(
                uploader: self,
                duplicateChecker: duplicateChecker,
                provider: self,
                tempDirectory: accountDataDirectory.appendingPathComponent("edited-revert-temp", isDirectory: true),
                currentClientUID: uploadClientUID),
            relations: duplicateChecker,
            journalStore: EditedOriginalRevertJournalFileStore(accountDataDirectory: accountDataDirectory),
            // The shared account gate: bridge teardown cancels and joins a running revert before the sign-out purge
            // removes the journal directory, and a call after teardown is refused.
            admission: shutdownGate
        )
    }

    /// The viewer's entry to the revert: it proves the pair with this bridge's own lookup and reads the names here.
    nonisolated func makeEditedPhotoReverter(revert: EditedOriginalRevert) -> EditedPhotoRevertService {
        EditedPhotoRevertService(
            revert: revert, originals: self,
            names: { [self] main, original in try await editedRevertNames(main: main, original: original)?.names })
    }
}

enum DriveBridgeError: LocalizedError, LibraryLoadFailureSentence {
    case noPhotosShare
    var errorDescription: String? { librarySentence }

    /// The key lives in the shared catalog, so the iPhone and iPad read the sentence too.
    var librarySentence: String {
        switch self {
        case .noPhotosShare: L10n.string("error.no_photos_library")
        }
    }
}

/// The update source was chosen without sections. The source choice makes this unreachable.
private struct TimelineEventDeltaUnavailableError: LocalizedError {
    var errorDescription: String? { "The update from the volume events had no sections." }
}

/// The local rebuild source was chosen without sections. The plan and the source choice make this unreachable.
private struct TimelineLocalRebuildUnavailableError: LocalizedError {
    var errorDescription: String? { "The local timeline rebuild had no sections." }
}

/// The SDK reported that this event scope is no longer accessible. Retrying the same scope cannot
/// recover, so the shared monitor stops until account lifecycle creates a new backend instance.
private struct DriveEventScopeAccessLostError: LocalizedError, LibraryChangeTerminalError {
    var errorDescription: String? {
        L10n.string("error.no_photos_library")
    }
}

/// Thread-safe collector for per-item and stream-level failures of one thumbnail batch.
private final class BatchFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var itemErrors: [PhotoUID: String] = [:]
    private var streamError: String?

    func recordItem(_ uid: PhotoUID, reason: String) {
        lock.withLock { itemErrors[uid] = reason }
    }

    func recordStream(_ reason: String) {
        lock.withLock { if streamError == nil { streamError = reason } }
    }

    var result: ThumbnailBatchLoadResult {
        lock.withLock { ThumbnailBatchLoadResult(batchError: streamError, itemErrors: itemErrors) }
    }
}

/// Holds the observer that authorizes identities outside every source inventory. The box is set once at
/// composition time and read from the actor, so it needs no isolation of its own.
final class IdentitiesOutsideInventoryObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var observer: (@Sendable ([PhotoUID], UInt64, Bool) async -> Void)?

    func set(_ observer: @escaping @Sendable ([PhotoUID], UInt64, Bool) async -> Void) {
        lock.withLock { self.observer = observer }
    }

    func report(_ uids: [PhotoUID], sequence: UInt64, isComplete: Bool) async {
        guard let observer = lock.withLock({ observer }) else { return }
        await observer(uids, sequence, isComplete)
    }
}

extension DriveSDKBridge: LibrarySyncSupportSource {
    func librarySyncSupportSnapshot(now: Date) -> LibrarySyncSupportSnapshot? {
        guard !isShutDown else { return nil }
        var result = librarySupport
        result.storedPhotoCount = timelineStore?.count()
        result.storedEventCursorAgeSeconds = timelineStore?.validationTokenStoredAt().map {
            max(0, now.timeIntervalSince($0))
        }
        result.photosTrashedHereAwaitingLibrary = recentlyDeleted.photosTrashedHereAwaitingLibraryCount
        // The state of the check lives in the store, so the counts are there after a relaunch and need no check first.
        if let timelineStore {
            if let state = TimelineEventDeltaQualification(
                read: timelineStore.eventDeltaQualification(), appVersion: Self.eventDeltaAppVersion)
            {
                result.eventDeltaMatches = state.matches
                result.eventDeltaMismatches = state.mismatches
                result.eventDeltaChecks = state.checks
                result.eventDeltaAttempts = state.attempts
                result.eventDeltaRoleFieldMissing = state.roleFieldMissing
                result.eventDeltaMismatchedKinds = state.mismatchedKinds.isEmpty ? nil : state.mismatchedKinds
            } else {
                result.eventDeltaLastFallback = "stateUnreadable"
            }
        }
        return result
    }

    /// A load that ends after shutdown belongs to a signed-out session, so it never reaches the trail that
    /// `unregisterLibrary` cleared.
    private func recordSupportEvent(
        _ kind: SupportEventTrail.Kind, sourcePath: LibrarySyncSupportSnapshot.SourcePath,
        errorKind: LibrarySyncSupportSnapshot.ErrorKind? = nil, count: Int? = nil
    ) {
        guard !isShutDown else { return }
        SupportEventTrail.shared.record(kind, sourcePath: sourcePath, errorKind: errorKind, count: count)
    }

    private static func supportLoadErrorKind(_ error: Error) -> LibrarySyncSupportSnapshot.ErrorKind {
        if error is CancellationError || ProtonFailureClassifier.isSDKCancellation(error) { return .cancellation }
        if error is TimelineInventoryVisibilityError { return .inventoryVisibility }
        if error is DriveEventScopeAccessLostError { return .scopeAccessLost }
        if (error as NSError).domain == NSURLErrorDomain { return .network }
        if error is ProtonDriveSDKError { return .sdk }
        return .unknown
    }
}
