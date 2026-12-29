import Foundation
import PhotosCore

/// The universal backup sync executor: drains the persistent `UploadBackupSyncQueueStore` through
/// the shared dedupe pipeline and upload backend. one implementation for every platform - adapters
/// contribute only a `BackupResourceResolving` (how to rematerialize a source) and throttle inputs.
///
/// Safety contract (the reason this actor exists):
/// - every state transition is persisted before the expensive/irreversible work it describes,
/// - a completed upload is recorded in the identity manifest before the queue row turns terminal,
///   so a crash in between re-resolves to a remote duplicate instead of a second upload,
/// - stale active rows from a crashed run are requeued on start (`requeueStaleActive`),
/// - trashed/deleted-remote duplicates and vanished sources land in their own explicit states and
///   are never counted as backed up,
/// - a remote draft parks the row as `.blockedByDraft` and re-checks with capped backoff - it can
///   never surface as success.
public actor BackupSyncRunner {
    private enum PrimaryScopedOutcome: Sendable {
        case uploaded(PhotoUID)
        case decision(UploadPreflightResult)
    }

    public enum DrainMode: Sendable, Equatable {
        /// Keep the caller alive across persisted retry dates. Used by bounded, one-shot backup
        /// operations that own their full retry lifecycle.
        case waitForScheduledRetries
        /// Process only work eligible now, then return. Used by the Photo Library reconcile loop so
        /// one delayed row cannot hide newly enqueued work or hold an OS execution window open.
        case eligibleOnly
    }

    public struct Configuration: Sendable, Equatable {
        /// Queue rows fetched per scheduling round (workers take at most the throttle limit).
        public var batchSize: Int
        /// Rows active before (start − grace) are treated as crash leftovers. 0 = every active
        /// row at start is stale, which is correct while a single runner owns the queue.
        public var staleActiveGrace: TimeInterval
        /// Longest wait while the throttle reports "pause" (thermal critical etc.); a runtime change ends it earlier.
        public var pausedPollInterval: TimeInterval
        /// Maximum time an upload may emit no backend progress before it is cancelled and retried.
        /// Total upload duration is unlimited while progress continues.
        public var uploadStallTimeout: TimeInterval
        /// Monotonic watchdog cadence. Kept coarse in production to avoid needless wakeups.
        public var uploadStallPollInterval: TimeInterval
        public var retry: BackupRetryPolicy
        public var throttle: BackupThrottlePolicy
        /// How often a one-shot drain (`waitForScheduledRetries`, such as an album backup the user waits for) checks
        /// a photo the camera still processes again. Library passes check it once, at the end of the camera window.
        public var oneShotSourceRecheckInterval: TimeInterval
        /// The photo library backup turns this on: on the last check of a Live Photo whose video Photos still reports
        /// missing, it backs up the photo without its video. Off, every such photo keeps the end of a missing photo,
        /// as for an album backup.
        public var leavesOutMissingLivePhotoVideos: Bool
        /// The photo library backup turns this on: for an edited photo whose edit recipe (adjustmentData) Photos
        /// reports missing, it backs up the photo from its original and render, and the person sees no difference.
        /// It does so on the first check when the read on the device reports the recipe missing, and otherwise on the
        /// last check. Off, every such photo keeps the end of a missing photo, as for an album backup.
        public var leavesOutMissingEditRecipes: Bool
        /// How many runnable rows to prewarm per batch, and how many items to start before re-warming. The window
        /// stays above the cadence, so the next batch is warmed before the current one is exhausted; a window below
        /// the cadence would leave rows unprimed and cost one request each. Tests shrink both to run a small queue.
        var primeWindow = 300
        var primeCadence = 200

        public init(
            batchSize: Int = 32,
            staleActiveGrace: TimeInterval = 0,
            pausedPollInterval: TimeInterval = 30,
            uploadStallTimeout: TimeInterval = 180,
            uploadStallPollInterval: TimeInterval = 5,
            retry: BackupRetryPolicy = BackupRetryPolicy(),
            throttle: BackupThrottlePolicy = BackupThrottlePolicy(),
            oneShotSourceRecheckInterval: TimeInterval = 30,
            leavesOutMissingLivePhotoVideos: Bool = false,
            leavesOutMissingEditRecipes: Bool = false
        ) {
            self.batchSize = max(1, batchSize)
            self.staleActiveGrace = max(0, staleActiveGrace)
            self.pausedPollInterval = max(0.01, pausedPollInterval)
            self.uploadStallTimeout = max(0.01, uploadStallTimeout)
            self.uploadStallPollInterval = max(0.01, min(uploadStallPollInterval, uploadStallTimeout))
            self.retry = retry
            self.throttle = throttle
            self.oneShotSourceRecheckInterval = max(0, oneShotSourceRecheckInterval)
            self.leavesOutMissingLivePhotoVideos = leavesOutMissingLivePhotoVideos
            self.leavesOutMissingEditRecipes = leavesOutMissingEditRecipes
        }
    }

    private let queue: any UploadBackupSyncQueueStore
    private let preflight: UploadBackupPreflightIndex
    private let resolver: any BackupResourceResolving
    /// Deliberately non-optional: automatic backup without duplicate detection would risk double
    /// uploads, so a missing manifest must fail composition, not silently degrade.
    private let identityResolver: any UploadIdentityResolving
    private let uploader: any PhotoUploading
    /// Marks an existing main photo as a series when only its missing members upload. Nil for sources
    /// that never produce a series (folder backup).
    private let tagAdder: (any PhotoTagAdding)?
    /// Replaces the earlier upload of an edited photo-library photo. Nil for sources without edits (folder backup).
    private let editReplacement: EditedPhotoReplacement?
    private let resourceCoordinator: LibraryResourceCoordinator
    private let configuration: Configuration
    private let throttleInputs: @Sendable () -> BackupThrottleInputs
    /// Pushed runtime changes, such as a new network path. A change that makes the backup wait for Wi-Fi stops the
    /// transfers that already run, so their bytes do not continue on cellular data.
    private let runtimeChanges: (@Sendable () -> AsyncStream<LibraryRuntimeSnapshot>)?
    private let isStandaloneVideo: @Sendable (UploadSourceIdentity) -> Bool
    /// Records that the source no longer exists, before its row goes, so missing-source recovery does not queue it
    /// again on every pass. Nil for sources without a catalog (folder backup, album scratch queues).
    private let markSourceUnavailable: (@Sendable (UploadSourceIdentity) -> Bool)?
    private let clock: any BackupSchedulerClock
    private let now: @Sendable () -> Date
    /// A fraction in 0..<1 that spreads the wait for a copy at Proton that is not final yet. Tests inject it.
    private let remoteCopyWaitJitter: @Sendable () -> Double

    private var isRunning = false
    private var drainMode: DrainMode = .waitForScheduledRetries
    private var deletionStateInvalidated = false
    private var stopRequested = false
    /// A queue read, or the requeue of stale active rows, of this pass could not run completely. The pass ends as
    /// unknown, never as drained, until the next pass reads the queue again (#1004 B2).
    private var queueReadUnknown = false
    /// The queue's failure count when this pass started. Any failure recorded during the pass, a failed write as well
    /// as a failed read, ends it as unknown: the queue's health check forgets a transient failure once the database
    /// answers again, so it cannot show that the pass stopped early (#1004).
    private var failuresBeforePass: UInt64 = 0
    /// Transport cancellation can arrive without cancelling the Swift task. Keep it until the next pass.
    private var runCancellationError: (any Error)?
    /// Consecutive items that could not even reserve disk space since the last one that did.
    /// Reset to 0 the moment any export succeeds; when it reaches `batchSize` the drain starts no
    /// new item and ends the pass (rows stay runnable) instead of spinning against a genuinely full volume.
    private var resourcePressureStreak = 0
    /// Claimed rows that have not settled: running items plus the revisions that wait behind another revision of
    /// their source. The drain ends only after every claimed row settles.
    private var claimedItemCount = 0
    /// A source with a running item, and the revisions of it that the same claim returned, in claim order.
    private struct RunningSource {
        let source: UploadSourceIdentity
        var waiting: [UploadBackupClaimedEntry] = []
    }
    /// Keyed by `sourceKey`. A claim never takes rows of these sources: a running item can leave its row runnable
    /// for a moment, for example `needsRemoteReconciliation` while the paired video of its photo uploads.
    private var runningSources: [String: RunningSource] = [:]
    /// An interrupted source waits for the next drain, even when a concurrent scan makes it due again.
    private var deferredSources: [String: UploadSourceIdentity] = [:]
    /// Metadata-only deferrals during one controller pass, across its drains while discovery is still running.
    private var graceVideoPass: UUID?
    private var isInShortGrace: @Sendable () async -> Bool = { false }
    /// Whether this pass already took a row whose last Photos request stalled (#1674).
    private var tookStalledRow = false
    /// The folder files that this round of the pass may claim, for the check whether other work waits (#1674).
    private var roundFileClaimFilter: BackupFileClaimFilter?
    /// At most 128 deferred-source SQL parameters, plus the current upload pool, before the next drain.
    private static let maxDeferredSourcesPerDrain = 64
    /// Photos whose local read failed in a background pass (#274). Nil: every claim keeps the normal order.
    private let localReadFailureHints: BackupLocalReadFailureHintStore?
    /// Keyed by `sourceKey`: sources that this pass deferred after a failed local read. A source defers at most once
    /// per pass, and the set never reaches SQL, so the deferred-source limit above does not apply.
    private var localReadFailureDeferrals: Set<String> = []
    /// True once this pass tried to load the hint file into the queue's list. A failed load is not repeated in the
    /// pass: the queue then answers `unknown`, and claims keep the normal order.
    private var localReadFailureListAttempted = false
    /// Hints checked per pass by the cleanup sweep, and hints per page when the list loads.
    private static let localReadFailureSweepBatch = 500
    private static let localReadFailureLoadPage = 1_000
    /// Rows in these states need no backup work any more, so a hint for a photo with only such rows is stale.
    private static let settledStates: [UploadBackupSyncQueueState] = [
        .alreadyBackedUp, .completed, .skippedRemoteDeletion, .failedPermanent, .dismissedFailure,
    ]
    /// Wakes the scheduling loop when a row is enqueued, an item settles, the runtime changes, or a waiting row
    /// becomes runnable.
    private var schedulerWaiter: CheckedContinuation<Void, Never>?
    private var schedulerWakePending = false
    /// Identifies the current wait, so a timed wake that fires after the loop woke for another reason is ignored.
    private var schedulerWaitGeneration = 0
    /// Consecutive transport-level network failures since the last successful settle. Subtracted from
    /// the throttle's concurrency so the drain backs off a marginal/looping connection instead of
    /// hammering it with parallel requests, and ramps back up as items succeed. Capped so it can
    /// never wedge the drain below one in-flight item.
    private var networkErrorStreak = 0
    private static let maxNetworkBackoff = 5
    /// Cancellation tokens of uploads currently in flight, so source removal can find transfers.
    private var inFlightTokens: [String: UUID] = [:]
    /// Join handles retain the unstructured upload task until native cancellation and upload
    /// settlement both finish. They also deduplicate every cancellation request for that upload.
    private var inFlightJoins: [UUID: BackupUploadJoin] = [:]
    /// Transfers that wait for their network reservation. `stop()` ends these waits.
    private var networkWaits: [UUID: Task<UploadNetworkReservation, any Error>] = [:]
    /// Native cancellation requested by Wi-Fi policy defers only these transfers, not the operation.
    private var policyCancelledTransfers: Set<UUID> = []
    private var inFlightNames: [String: String] = [:]
    /// Sources removed from the local backup set while this actor was suspended in resolver or
    /// upload work. Their callbacks must not recreate a queue row after catalog removal.
    private var removedSources: Set<String> = []
    /// Ephemeral, quantized transfer liveness. Queue durability remains item based; block callbacks
    /// update this in-memory mirror only, so large videos visibly advance without per-block SQLite writes.
    private struct ActiveTransfer {
        let generation: UUID
        var totalBytes: Int64
        var byteFraction: Double
        var itemBaseFraction: Double
        var itemFractionWeight: Double
    }
    private var activeTransfers: [String: ActiveTransfer] = [:]
    /// Bytes sent since this runner exists. Unlike the sum over `activeTransfers`, it never drops when an item ends.
    private var transferredByteCount: Int64 = 0
    /// Stage high-water marks remain until the item settles, so identity, materialization, upload, and
    /// primary-to-secondary handoffs cannot make continued-processing progress go backwards.
    private struct ActiveExecution {
        let generation: UUID
        let source: UploadSourceIdentity
        let revision: UploadBackupRevision
        var preparationFraction: Double
        var uploadFraction: Double
        /// The last ring step sent to `events`, so a source reports at most 21 progress events.
        var reportedStep: Int?
    }
    private var activeExecutions: [String: ActiveExecution] = [:]
    /// A remote-index refresh happens before any queue item can be claimed. It contributes less than
    /// one item and is handed off to the first terminal row, keeping BGTask progress live and bounded.
    private var remoteIndexExecutionFraction: Double = 0
    private var remoteIndexPreparationGeneration: UUID?

    private var progress = BackupSyncProgress()
    private var onProgress: (@Sendable (BackupSyncProgress) -> Void)?
    #if DEBUG
        @TaskLocal package static var beforeFirstResourceRead: (@Sendable () -> Void)?
    #endif
    /// Durable per-source events for the pending grid: duplicate-check evidence, handoffs, exclusion and
    /// ring progress.
    private let events: (any BackupItemEventSink)?
    /// The person's exclusions for a runner without `events`, such as the one of Album Sync.
    private let exclusions: (any UploadBackupExclusionFiltering)?

    public init(
        queue: any UploadBackupSyncQueueStore,
        preflight: UploadBackupPreflightIndex,
        resolver: any BackupResourceResolving,
        identityResolver: any UploadIdentityResolving,
        uploader: any PhotoUploading,
        tagAdder: (any PhotoTagAdding)? = nil,
        editReplacement: EditedPhotoReplacement? = nil,
        resourceCoordinator: LibraryResourceCoordinator = .shared,
        configuration: Configuration = Configuration(),
        throttleInputs: @Sendable @escaping () -> BackupThrottleInputs = { .unconstrained },
        runtimeChanges: (@Sendable () -> AsyncStream<LibraryRuntimeSnapshot>)? = nil,
        isStandaloneVideo: @escaping @Sendable (UploadSourceIdentity) -> Bool = { _ in false },
        markSourceUnavailable: (@Sendable (UploadSourceIdentity) -> Bool)? = nil,
        clock: any BackupSchedulerClock = BackupContinuousClock(),
        events: (any BackupItemEventSink)? = nil,
        exclusions: (any UploadBackupExclusionFiltering)? = nil,
        localReadFailureHints: BackupLocalReadFailureHintStore? = nil,
        now: @Sendable @escaping () -> Date = { Date() },
        remoteCopyWaitJitter: @Sendable @escaping () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.queue = queue
        self.events = events
        self.exclusions = exclusions
        self.localReadFailureHints = localReadFailureHints
        self.preflight = preflight
        self.resolver = resolver
        self.identityResolver = identityResolver
        self.uploader = uploader
        self.tagAdder = tagAdder
        self.editReplacement = editReplacement
        self.resourceCoordinator = resourceCoordinator
        self.configuration = configuration
        self.throttleInputs = throttleInputs
        self.runtimeChanges = runtimeChanges
        self.isStandaloneVideo = isStandaloneVideo
        self.markSourceUnavailable = markSourceUnavailable
        self.clock = clock
        self.now = now
        self.remoteCopyWaitJitter = remoteCopyWaitJitter
    }

    public func setOnProgress(_ handler: (@Sendable (BackupSyncProgress) -> Void)?) {
        onProgress = handler
        emitProgress()
    }

    /// A caller that awaits a complete operation, such as Album Sync, must not turn cancellation into a report.
    public func checkCancellation() throws {
        try Task.checkCancellation()
        if let runCancellationError { throw runCancellationError }
    }

    public func currentProgress() -> BackupSyncProgress {
        progress
    }

    /// Queue health is part of the runner contract: callers must never treat an empty result from a
    /// failed SQLite read as a drained backup.
    public func isQueueOperational() -> Bool {
        !queueReadUnknown && queue.recordedFailureCount() == failuresBeforePass && queue.isOperational()
    }

    /// User-initiated retry contract. Eligibility changes and remote-cache invalidation stay together
    /// so a parked draft is checked against the server now instead of replaying a cached answer.
    @discardableResult
    public func makeRetryableWorkEligibleNow() async -> Int {
        let changed = queue.makeRetryableWorkEligible(updatedAt: now())
        let hadRemoteIndexIssue: Bool
        do {
            hadRemoteIndexIssue = try queue.decisionRuntimeIssue(for: .remoteIndexPreparation) != nil
        } catch {
            // Unknown: clear it anyway. Clearing a missing issue changes nothing.
            hadRemoteIndexIssue = true
        }
        let clearedRemoteIndexIssue =
            !hadRemoteIndexIssue
            || queue.setRuntimeIssue(nil, for: .remoteIndexPreparation)
        await identityResolver.invalidateCachedRemoteState()
        return changed + (hadRemoteIndexIssue && clearedRemoteIndexIssue ? 1 : 0)
    }

    /// Ask the current pass to wind down: no new work starts, in-flight uploads are cancelled,
    /// and every touched row is reverted to a runnable state for the next pass after settlement.
    public func stop() async {
        _ = recordCancellation(CancellationError())
        for wait in networkWaits.values { wait.cancel() }
        let joins = Array(inFlightJoins.values)
        await cancelAndJoin(joins)
    }

    /// Cancels each native transfer and waits until every one of them has ended.
    private func cancelAndJoin(_ joins: [BackupUploadJoin]) async {
        await withTaskGroup(of: Void.self) { group in
            for join in joins {
                group.addTask { await join.cancelAndJoin() }
            }
        }
    }

    /// Removes sources from durable and in-flight work, for a local deletion or an exclusion from backup. A live
    /// PhotoKit deletion uses it too: cancellation is best effort once the backend has started committing, but the
    /// local deletion never becomes a failed backup row and no completion callback can resurrect it.
    @discardableResult
    public func removeSources(kind: UploadSourceIdentity.Kind, identifiers: [String]) async -> Int {
        let identifiers = Array(Set(identifiers))
        guard !identifiers.isEmpty else { return 0 }
        let sourceKeys = Set(
            identifiers.map {
                Self.sourceKey(kind: kind, identifier: $0)
            })
        removedSources.formUnion(sourceKeys)

        let tokens = inFlightTokens.compactMap { key, token in
            sourceKeys.contains(where: { key.hasPrefix($0 + "|") }) ? token : nil
        }
        let joins = tokens.compactMap { inFlightJoins[$0] }
        // A transfer that still waits for the network has no join yet; ending its wait ends the transfer.
        for token in tokens { networkWaits[token]?.cancel() }
        // Make the local deletion authoritative before awaiting native cancellation. The actor can
        // re-enter while a join is suspended; leaving the row until afterwards lets the active drain
        // return one stale item even though this removal already tombstoned every completion callback.
        let removed = queue.removeSources(kind: kind, identifiers: identifiers)
        refreshProgressFromQueue()
        emitProgress()
        await cancelAndJoin(joins)
        return removed
    }

    /// Runs crash recovery, then drains the queue according to `mode`. Parked `blockedByDraft` rows
    /// get one due-based re-check per call. A second concurrent call returns the live snapshot.
    @discardableResult
    public func runUntilDrained(
        mode: DrainMode = .waitForScheduledRetries,
        workIntent: LibraryWorkIntent = .automatic,
        isInShortGrace: @escaping @Sendable () async -> Bool = { false }
    ) async -> BackupSyncProgress {
        guard !isRunning else { return progress }
        runCancellationError = nil
        queueReadUnknown = false
        // Only this pass may claim that no upload work is left; a pass that stops early must not return the claim of
        // an earlier one (#1004 B2).
        progress.leavesNoUploadWork = false
        guard queue.isOperational() else {
            progress.isRunning = false
            progress.currentItemName = nil
            emitProgress()
            return progress
        }
        failuresBeforePass = queue.recordedFailureCount()
        isRunning = true
        deletionStateInvalidated = false
        drainMode = mode
        self.isInShortGrace = isInShortGrace
        stopRequested = false
        removedSources = []
        activeTransfers = [:]
        activeExecutions = [:]
        remoteIndexExecutionFraction = 0
        remoteIndexPreparationGeneration = nil
        resourcePressureStreak = 0
        claimedItemCount = 0
        runningSources = [:]
        deferredSources = [:]
        tookStalledRow = false
        roundFileClaimFilter = nil
        localReadFailureDeferrals = []
        localReadFailureListAttempted = false
        schedulerWakePending = false
        defer {
            remoteIndexPreparationGeneration = nil
            remoteIndexExecutionFraction = 0
            publishActiveExecutionProgress(emit: false)
            isRunning = false
            progress.isRunning = false
            progress.currentItemName = nil
            removedSources = []
            emitProgress()
        }
        let runtimeWatch = watchRuntimeChanges()
        let queueWatch = watchQueueChanges()
        defer {
            runtimeWatch?.cancel()
            queueWatch?.cancel()
        }

        // Crash recovery first: anything still marked active predates this run and must become
        // runnable again before this runner atomically claims new work.
        // A failed requeue changed nothing. A later health check can pass again, so only the write's own result shows
        // it; the pass ends as unknown and never reports that no upload work is left (#1004). The pass count guard would
        // also end the pass; this guard stays so the result of the call itself is never taken as empty.
        guard
            queue.requeueStaleActive(
                before: now().addingTimeInterval(-configuration.staleActiveGrace), updatedAt: now())
                != nil
        else {
            queueReadUnknown = true
            return progress
        }
        guard isQueueOperational() else { return progress }
        await requeueDueBlockedRows()
        guard isQueueOperational() else { return progress }
        sweepLocalReadFailureHints()
        guard isQueueOperational() else { return progress }

        // The last known index health stays visible until this pass reads it again.
        let previousIndexHealth = progress.remoteContentIndexHealth
        guard let summary = queue.summary() else { return progress }
        progress = BackupSyncProgress(summary: summary, isRunning: true)
        progress.remoteContentIndexHealth = previousIndexHealth
        // A read that finds no issue or cannot run shows no issue (#1154).
        if case .found(let stored) = queue.runtimeIssueLookup(for: .remoteIndexPreparation) {
            progress.remoteIndexPreparationIssue = stored
        }
        progress.remoteIndexPreparationFailed = progress.remoteIndexPreparationIssue != nil
        guard isQueueOperational() else { return progress }
        emitProgress()

        if mode == .eligibleOnly {
            let deferredVideos = await videosDeferredInCurrentGrace()
            let nextRunnableDate: Date?
            do {
                // Only the photo library drains in this mode, and its resolver gives no folder filter, so this read
                // takes none.
                nextRunnableDate = try queue.decisionNextRunnableDate(
                    excludingSourcesOf: [], admittingFiles: nil, deferringGraceVideos: deferredVideos)
            } catch {
                // An unknown date proves neither due work nor an empty queue.
                queueReadUnknown = true
                progress.isRunning = false
                return progress
            }
            guard let nextRunnableDate else {
                // Nothing is due now or later. A parked draft whose re-check is due later can still start an index
                // build, and a failed read proves nothing. The controller reports the rest once its scan has finished.
                progress.isRunning = false
                // The draft read is typed, so an unreadable queue answers unknown. Unknown never reads as absent:
                // it refuses the claim that no upload work is left. `nil` marks the read that found no draft row.
                progress.leavesNoUploadWork =
                    deferredVideos == nil
                    && StoreLookup(catching: { try queue.containsAny(in: [.blockedByDraft]) ? true : nil })
                        == .absent
                    && isQueueOperational()
                return progress
            }
            guard nextRunnableDate <= now() else {
                progress.isRunning = false
                return progress
            }
            let inputs = throttleInputs()
            guard configuration.throttle.maxConcurrentItems(for: inputs) > 0 else {
                progress.isPausedByPolicy = true
                progress.isWaitingForWiFi = inputs.waitsForWiFi
                progress.isRunning = false
                return progress
            }
        }

        let remoteIndexGeneration = UUID()
        remoteIndexPreparationGeneration = remoteIndexGeneration
        do {
            try await identityResolver.prepareRemoteIndex { [weak self] value in
                await self?.setRemoteIndexPreparation(value, generation: remoteIndexGeneration)
            }
            progress.remoteContentIndexHealth = try await identityResolver.remoteContentIndexHealth()
            finishRemoteIndexPreparation(generation: remoteIndexGeneration)
            progress.remoteIndexPreparationFailed = false
            progress.remoteIndexPreparationIssue = nil
            guard queue.setRuntimeIssue(nil, for: .remoteIndexPreparation) else {
                progress.isRunning = false
                emitProgress()
                return progress
            }
            emitProgress()
        } catch is CancellationError {
            cancelRemoteIndexPreparation(generation: remoteIndexGeneration)
            _ = recordCancellation(CancellationError())
            return progress
        } catch {
            cancelRemoteIndexPreparation(generation: remoteIndexGeneration)
            if recordCancellation(error) { return progress }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            let previous: BackupIssueRecord?
            do {
                previous = try queue.decisionRuntimeIssue(for: .remoteIndexPreparation)
            } catch {
                // Without the stored ordinal the backoff would restart at its first, shortest step.
                queueReadUnknown = true
                stopRequested = true
                return progress
            }
            var issue = automaticRetryIssue(
                kind: Self.indexPreparationIssueKind(for: error),
                detail: message,
                previous: previous
            )
            // The start of a wait lives on queue rows only; nothing reads it from this issue.
            issue.waitingSince = nil
            guard queue.setRuntimeIssue(issue, for: .remoteIndexPreparation) else {
                stopRequested = true
                return progress
            }
            progress.remoteIndexPreparationFailed = true
            progress.remoteIndexPreparationIssue = issue
            progress.isRunning = false
            emitProgress()
            return progress
        }

        // Warm the dedup pipeline's remote cache for the first batch so per-item resolves are cache
        // hits (see primeRunnableLookahead). Re-warmed periodically as the queue drains.
        await primeRunnableLookahead()
        guard isQueueOperational() else { return progress }
        var startsSincePrime = 0
        var storeFailed = false

        // A rolling pool: whenever an item settles, the next eligible rows start, up to the current limit. Items
        // that already run always finish; stop, cancellation, a full volume, a store failure and a lower limit only
        // hold back new starts.
        await withDiscardingTaskGroup { group in
            while true {
                if deferredSources.count >= Self.maxDeferredSourcesPerDrain {
                    guard claimedItemCount > 0 else {
                        stopRequested = true
                        break
                    }
                    await waitForSchedulerWake()
                    continue
                }
                let mayStart =
                    !stopRequested && !Task.isCancelled && !storeFailed
                    && resourcePressureStreak < configuration.batchSize
                guard mayStart else {
                    // A whole batch that could not reserve disk space means the volume is full, not busy. The pass
                    // ends and leaves the rows runnable: the next pass retries once space frees, and the status
                    // reads "waiting" (never a permanent, unactionable failure).
                    guard claimedItemCount > 0 else { break }
                    await waitForSchedulerWake()
                    continue
                }
                guard isQueueOperational() else {
                    storeFailed = true
                    continue
                }
                await requeueDueBlockedRows()
                guard isQueueOperational() else {
                    storeFailed = true
                    continue
                }

                let throttleSnapshot = throttleInputs()
                let policyLimit = configuration.throttle.maxConcurrentItems(for: throttleSnapshot)
                // Back off concurrency while a marginal connection is dropping requests, but never below 1
                // (never stall - a single in-flight item keeps making progress and probes recovery).
                if policyLimit == 0 {
                    // Items that already run finish first: the limit applies only to new starts.
                    if claimedItemCount > 0 {
                        await waitForSchedulerWake()
                        continue
                    }
                    if !progress.isPausedByPolicy || progress.isWaitingForWiFi != throttleSnapshot.waitsForWiFi {
                        progress.isPausedByPolicy = true
                        progress.isWaitingForWiFi = throttleSnapshot.waitsForWiFi
                        emitProgress()
                    }
                    if mode == .eligibleOnly { break }
                    // A runtime change, for example Wi-Fi, ends the wait at once; the poll stays as fallback.
                    await waitForSchedulerWake(orAfter: configuration.pausedPollInterval)
                    continue
                }
                if progress.isPausedByPolicy {
                    progress.isPausedByPolicy = false
                    progress.isWaitingForWiFi = false
                    emitProgress()
                }

                // Re-warm the dedup cache once the current lookahead is largely consumed. prime()
                // invalidates the previous batch first, so we do this on a cadence (not every start) to
                // avoid dropping still-useful cached state mid-drain.
                if startsSincePrime >= configuration.primeCadence {
                    await primeRunnableLookahead()
                    startsSincePrime = 0
                }

                // Checked once per round, off this actor: a stalled network volume must not block it (#1583).
                let files = await fileClaimFilterOffActor()
                roundFileClaimFilter = files
                let deferredVideos = await videosDeferredInCurrentGrace()
                // The preparation steps above suspend. The claim itself must use the current turn and policy.
                let currentLimit = configuration.throttle.maxConcurrentItems(for: throttleInputs())
                guard !stopRequested, !Task.isCancelled, currentLimit > 0 else { continue }
                let limit = max(1, currentLimit - networkErrorStreak)
                if runningSources.count < limit {
                    // A failed claim changed nothing. A later health check can pass again, so only the claim's own
                    // result shows it; the pass ends as unknown instead of retrying the claim at once (#1004). The pass
                    // count guard would also end the pass; this guard stays so the result of the call itself is never
                    // taken as empty.
                    guard
                        let claimed = claimEligible(
                            limit: limit - runningSources.count, workIntent: workIntent, files: files,
                            deferringGraceVideos: deferredVideos)
                    else {
                        queueReadUnknown = true
                        storeFailed = true
                        continue
                    }
                    startsSincePrime += claimed.count
                    for claimedEntry in claimed {
                        claimedItemCount += 1
                        // Two revisions of one photo (a preliminary camera version and the finished one) run one
                        // after the other: both read the current file, and the second then finds it backed up
                        // instead of uploading the same bytes at the same time.
                        let source = claimedEntry.entry.source
                        let sourceKey = Self.sourceKey(kind: source.kind, identifier: source.identifier)
                        if runningSources[sourceKey] != nil {
                            runningSources[sourceKey]?.waiting.append(claimedEntry)
                            continue
                        }
                        runningSources[sourceKey] = RunningSource(source: source)
                        group.addTask {
                            await self.processRevisions(
                                startingWith: claimedEntry, sourceKey: sourceKey, workIntent: workIntent)
                        }
                    }
                    // A claim can contain several revisions of one source. Fill the remaining photo slots before
                    // waiting; those revisions share one worker and do not consume the other slots.
                    if !claimed.isEmpty, runningSources.count < limit { continue }
                }

                if claimedItemCount == 0 {
                    guard isQueueOperational() else {
                        storeFailed = true
                        continue
                    }
                    let idleWait: TimeInterval?
                    do {
                        idleWait = try await shortestPendingWait(policy: .idleScheduledRetries, files: files)
                    } catch {
                        // An unknown date ends the pass as unknown: it is not drained.
                        queueReadUnknown = true
                        storeFailed = true
                        continue
                    }
                    guard let wait = idleWait else {
                        if !isQueueOperational() { storeFailed = true }
                        break
                    }
                    if mode == .eligibleOnly { break }
                    // Only long parks wait longer than any regular retry: Proton storage, an edit that waits for its
                    // original, a photo that Photos reports as missing, a copy at Proton that is not final yet (a
                    // library pass only). A one-shot drain the user waits for ends then instead of sleeping for hours.
                    if wait > longestRegularRetryWait { break }
                    await waitForSchedulerWake(orAfter: wait)
                    continue
                }
                // Free slots that the claim could not fill also wait for the earliest row that becomes runnable.
                // An unknown date waits without a timer: the settlement of a running item wakes the loop.
                let wait =
                    runningSources.count < limit
                    ? (try? await shortestPendingWait(
                        policy: .freeUploadSlots, files: files,
                        excludingSourcesOf: runningSources.values.map(\.source))) ?? nil
                    : nil
                await waitForSchedulerWake(orAfter: wait)
            }
        }
        if storeFailed { stopRequested = true }

        // Truth re-sync from the store: incremental counters were exact (single writer), but the
        // final snapshot should come from the durable state regardless.
        if queue.isOperational(), let summary = queue.summary() {
            let wasPausedByPolicy = progress.isPausedByPolicy
            let wasWaitingForWiFi = progress.isWaitingForWiFi
            let indexHealth = progress.remoteContentIndexHealth
            progress = BackupSyncProgress(
                summary: summary, isRunning: false)
            progress.isPausedByPolicy = wasPausedByPolicy
            progress.isWaitingForWiFi = wasWaitingForWiFi
            progress.remoteContentIndexHealth = indexHealth
        } else {
            // Preserve the last trustworthy counters. The controller exposes the unavailable store;
            // replacing this with an empty summary would falsely look like a completed backup.
            progress.isRunning = false
        }
        emitProgress()
        return progress
    }

    // MARK: - Scheduling

    /// Uses the store's existing notifications without replacing the pending grid's subscriber. Subscribe before
    /// the first queue read, so an enqueue between a claim and the wait cannot be lost.
    private func watchQueueChanges() -> Task<Void, Never>? {
        guard let observing = queue as? any UploadBackupSyncQueueObserving else { return nil }
        let changes = observing.changes()
        return Task { [weak self] in
            for await change in changes {
                guard !Task.isCancelled else { return }
                if case .enqueued = change { await self?.wakeScheduler() }
            }
        }
    }

    private func watchRuntimeChanges() -> Task<Void, Never>? {
        guard let runtimeChanges else { return nil }
        let changes = runtimeChanges()
        return Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                await self.stopTransfersThatMustWaitForWiFi()
                // A raised limit fills the new slots now, not only when the next item settles.
                await self.wakeScheduler()
            }
        }
    }

    /// Cancels the running transfers through the stop path, without ending the pass. Each row returns to the queue
    /// without an attempt, and no new item starts until Wi-Fi returns.
    private func stopTransfersThatMustWaitForWiFi() async {
        guard isRunning, !inFlightJoins.isEmpty || !networkWaits.isEmpty, throttleInputs().waitsForWiFi else {
            return
        }
        policyCancelledTransfers.formUnion(networkWaits.keys)
        policyCancelledTransfers.formUnion(inFlightJoins.keys)
        for wait in networkWaits.values { wait.cancel() }
        let joins = Array(inFlightJoins.values)
        await cancelAndJoin(joins)
    }

    private func setRemoteIndexPreparation(
        _ value: UploadRemoteIndexPreparationProgress,
        generation: UUID
    ) {
        guard remoteIndexPreparationGeneration == generation else { return }
        progress.remoteIndexPreparation = value
        progress.remoteIndexPreparationFailed = false
        progress.remoteIndexPreparationIssue = nil
        remoteIndexExecutionFraction = max(
            remoteIndexExecutionFraction,
            Self.remoteIndexItemEquivalent(value)
        )
        publishActiveExecutionProgress(emit: false)
        emitProgress()
    }

    private func finishRemoteIndexPreparation(generation: UUID) {
        guard remoteIndexPreparationGeneration == generation else { return }
        remoteIndexPreparationGeneration = nil
        progress.remoteIndexPreparation = .init(phase: .ready)
        remoteIndexExecutionFraction = max(remoteIndexExecutionFraction, 0.249)
        publishActiveExecutionProgress(emit: false)
    }

    private func cancelRemoteIndexPreparation(generation: UUID) {
        guard remoteIndexPreparationGeneration == generation else { return }
        remoteIndexPreparationGeneration = nil
        remoteIndexExecutionFraction = 0
        publishActiveExecutionProgress(emit: false)
    }

    /// The folder files that a claim may take now. It runs off this actor, because it checks that each readable folder
    /// still exists.
    private nonisolated func fileClaimFilterOffActor() async -> BackupFileClaimFilter? {
        resolver.fileClaimFilter()
    }

    /// The sources that a claim takes no row of: the photos that run now and the sources that this pass set aside.
    private var sourcesAClaimLeavesOut: [UploadSourceIdentity] {
        runningSources.values.map(\.source) + Array(deferredSources.values)
    }

    /// `files`: a folder file whose folder the app cannot reach now stays unclaimed and unchanged (#1583).
    private func claimEligible(
        limit: Int, workIntent: LibraryWorkIntent, files: BackupFileClaimFilter?,
        deferringGraceVideos pass: UUID?
    ) -> [UploadBackupClaimedEntry]? {
        let claimLimit = min(configuration.batchSize, max(1, limit))
        let excluded = sourcesAClaimLeavesOut
        // Eligibility is persisted in `updatedAt` and enforced inside the same transaction that
        // moves rows to `checking`. Never filter after claiming: a discarded claim has no worker
        // and would remain falsely active until crash recovery.
        if ordersLocalReadFailuresLast(workIntent) {
            if !localReadFailureListAttempted {
                localReadFailureListAttempted = true
                loadLocalReadFailureList()
            }
            return queue.claimRunnableOrderingLocalReadFailuresLast(
                limit: claimLimit, claimedAt: now(), excludingSourcesOf: excluded, admittingFiles: files,
                deferringGraceVideos: pass)
        }
        return queue.claimRunnable(
            limit: claimLimit, claimedAt: now(), excludingSourcesOf: excluded, admittingFiles: files,
            deferringGraceVideos: pass
        )?.map {
            UploadBackupClaimedEntry(entry: $0, localReadFailure: .unknown)
        }
    }

    /// An automatic pass while the app runs only in the background takes the photos on the device first (#274). A pass
    /// the person started keeps the normal order, also when the device locks.
    private func ordersLocalReadFailuresLast(_ workIntent: LibraryWorkIntent) -> Bool {
        localReadFailureHints != nil && workIntent == .automatic && throttleInputs().isAppInBackground
    }

    /// Copies the hint file into the queue's list page by page. A failure leaves no list: claims then answer `unknown`
    /// and keep the normal order.
    private func loadLocalReadFailureList() {
        guard let localReadFailureHints, queue.loadLocalReadFailureHints([]) else { return }
        var cursor: Int64 = 0
        while true {
            guard let page = localReadFailureHints.page(after: cursor, limit: Self.localReadFailureLoadPage) else {
                // A partial list would answer `absent` for hinted photos. An unknown answer is safe.
                queue.dropLocalReadFailureHints()
                return
            }
            guard !page.sources.isEmpty, queue.addLocalReadFailureHints(page.sources),
                page.sources.count == Self.localReadFailureLoadPage
            else { return }
            cursor = page.next
        }
    }

    /// Removes the hints of one page whose photos have no row that still needs backup work, then moves the cursor on.
    /// The hint file is read and released before the queue is read, so the two locks are never held together.
    private func sweepLocalReadFailureHints() {
        guard let localReadFailureHints, let cursor = localReadFailureHints.sweepCursor(),
            let page = localReadFailureHints.page(after: cursor, limit: Self.localReadFailureSweepBatch)
        else { return }
        guard !page.sources.isEmpty else {
            if cursor != 0 { localReadFailureHints.saveSweepCursor(0) }
            return
        }
        guard let withWork = queue.sourcesWithEntries(page.sources, outside: Self.settledStates) else { return }
        localReadFailureHints.remove(page.sources.filter { !withWork.contains($0) })
        localReadFailureHints.saveSweepCursor(
            page.sources.count < Self.localReadFailureSweepBatch ? 0 : page.next)
    }

    /// Processes a claimed row, then the other revisions of its source that the same claim returned. Each settled
    /// row wakes the scheduling loop; its source frees one upload slot only after the last revision settles.
    private func processRevisions(
        startingWith first: UploadBackupClaimedEntry,
        sourceKey: String,
        workIntent: LibraryWorkIntent
    ) async {
        var next: UploadBackupClaimedEntry? = first
        while let claimed = next {
            await process(claimed.entry, localReadFailure: claimed.localReadFailure, workIntent: workIntent)
            claimedItemCount -= 1
            if var running = runningSources[sourceKey], !running.waiting.isEmpty {
                next = running.waiting.removeFirst()
                runningSources[sourceKey] = running
            } else {
                runningSources[sourceKey] = nil
                next = nil
            }
            wakeScheduler()
        }
    }

    /// Suspends the scheduling loop until an item settles or the runtime changes, or after `timedWake` seconds. A
    /// wake that arrives while the loop works is kept, so the loop never misses a free slot.
    private func waitForSchedulerWake(orAfter timedWake: TimeInterval? = nil) async {
        if schedulerWakePending {
            schedulerWakePending = false
            return
        }
        schedulerWaitGeneration &+= 1
        let generation = schedulerWaitGeneration
        let timer = timedWake.map { wait in
            Task { [clock] in
                try? await clock.sleep(for: wait)
                guard !Task.isCancelled else { return }
                await self.wakeScheduler(generation: generation)
            }
        }
        // Idle retry waits must end on cancellation. With running items, their settlement wakes the loop instead;
        // waking every cancelled wait there would spin until those items finish.
        let wakeWhenCancelled = claimedItemCount == 0
        await withTaskCancellationHandler {
            await withCheckedContinuation { schedulerWaiter = $0 }
        } onCancel: {
            guard wakeWhenCancelled else { return }
            Task { await self.wakeScheduler(generation: generation) }
        }
        schedulerWaitGeneration &+= 1
        timer?.cancel()
    }

    private func wakeScheduler(generation: Int) {
        guard generation == schedulerWaitGeneration else { return }
        wakeScheduler()
    }

    private func wakeScheduler() {
        if let waiter = schedulerWaiter {
            schedulerWaiter = nil
            waiter.resume()
        } else {
            schedulerWakePending = true
        }
    }

    static func supportEventKind(of outcome: EditedPhotoReplacement.Outcome) -> SupportEventTrail.Kind {
        switch outcome {
        case .replaced: .editReplaced
        case .waiting: .editWaiting
        case .replacementGone: .editReplacementGone
        case .kept: .editKept
        }
    }

    /// The wait before an edit checks again whether it can replace its earlier upload. Each check reads and hashes
    /// the photo again, which is expensive for a video, so the wait doubles from `first` up to six hours. The first
    /// check after an upload usually succeeds, because the retry uploads the missing original.
    static func waitingReplacementDelay(afterWaits waits: Int, first: TimeInterval) -> TimeInterval {
        let limit = max(first, 6 * 60 * 60)
        var delay = first
        for _ in 0..<max(0, waits) {
            guard delay < limit else { break }
            delay *= 2
        }
        return min(delay, limit)
    }

    /// The longest wait of a runnable retry other than a long park (a full Proton account, an edit that waits for its
    /// original, a photo that Photos reports as missing, and in a library pass a copy at Proton that is not final yet):
    /// the retry policy's cap, its 30-second minimum after low disk space, and the recheck of a photo the camera still
    /// processes.
    private var longestRegularRetryWait: TimeInterval {
        max(configuration.retry.maxDelay, 30, configuration.oneShotSourceRecheckInterval)
    }

    private enum PendingWaitPolicy: Equatable {
        /// A draft alone ends the drain, so each pass checks it once rather than using up its retries.
        case idleScheduledRetries
        /// While other photos run, a free slot also wakes for a draft's next check.
        case freeUploadSlots
    }

    /// Both policies use persisted dates. Free slots ignore due, unclaimable rows and long parks to avoid spinning;
    /// an idle drain keeps its minimum retry wait and lets the caller decide whether a long park ends the pass.
    /// `files` is the filter of the claim: a row that no claim may take now never wakes the pass, for example a folder
    /// file on a drive that is away (#1583).
    private func shortestPendingWait(
        policy: PendingWaitPolicy,
        files: BackupFileClaimFilter?,
        excludingSourcesOf excludedSources: [UploadSourceIdentity] = []
    ) async throws -> TimeInterval? {
        let deferredVideos = await videosDeferredInCurrentGrace()
        let currentTime = now()
        var dates = [
            try queue.decisionNextRunnableDate(
                excludingSourcesOf: excludedSources + Array(deferredSources.values), admittingFiles: files,
                deferringGraceVideos: deferredVideos)
        ]
        if policy == .freeUploadSlots {
            dates.append(try queue.decisionEarliestEntry(in: .blockedByDraft)?.updatedAt)
        }
        let eligibleDates = dates.compactMap { $0 }.filter {
            policy == .idleScheduledRetries || $0 > currentTime
        }
        guard let next = eligibleDates.min() else { return nil }
        let wait = next.timeIntervalSince(currentTime)
        switch policy {
        case .idleScheduledRetries:
            return max(0.05, wait)
        case .freeUploadSlots:
            return wait <= longestRegularRetryWait ? wait : nil
        }
    }

    /// One due-based re-check for parked draft rows: a row blocked N times re-enters the queue once
    /// its persisted typed retry date has passed. A draft
    /// that never clears is re-checked at most once per cap window: visible, never hot-looping.
    private func requeueDueBlockedRows() async {
        let currentTime = now()
        let blocked: [UploadBackupSyncQueueEntry]
        do {
            blocked = try queue.decisionEntries(
                in: .blockedByDraft, updatedBefore: currentTime, limit: configuration.batchSize)
        } catch {
            // The due re-check did not run; the pass must not end as if it had.
            queueReadUnknown = true
            stopRequested = true
            return
        }
        var requeued = false
        for entry in blocked {
            let issue = BackupIssueRecord.decode(entry.lastError)
            guard let due = issue?.nextAttemptAt else { continue }
            guard due <= currentTime else { continue }
            guard
                queue.updateState(
                    source: entry.source, revision: entry.revision,
                    state: .discovered, attempts: entry.attempts, lastError: entry.lastError, updatedAt: currentTime
                )
            else {
                stopRequested = true
                return
            }
            adjustProgress(from: .blockedByDraft, to: .discovered)
            requeued = true
        }
        if requeued {
            // A cached "this name is occupied by a draft" view would make the re-check a no-op
            // (and a cached "free" view could double-upload) - re-checks must see server truth.
            await identityResolver.invalidateCachedRemoteState()
        }
    }

    // MARK: - Dedup batch prewarm

    private static let primePlaceholderURL = URL(fileURLWithPath: "/dev/null")

    /// Batch-prewarm the dedup pipeline's remote duplicate cache for the rows about to be processed,
    /// so their per-item `resolve` is a cache hit instead of an individual server round-trip; the
    /// dominant cost when reconciling a large already-backed-up library. Name-hash + source only (no
    /// byte export), so it is cheap; worst case it warms nothing and the per-item path is unchanged.
    private func primeRunnableLookahead() async {
        let cutoff = now()
        // The claim leaves out the sources that run or wait aside and the folder files that the filter blocks, so the
        // read leaves them out as well: they would otherwise fill the rows of their state and push the rows that a
        // claim can take out of the window.
        let files = await fileClaimFilterOffActor()
        let deferredVideos = await videosDeferredInCurrentGrace()
        let excluded = sourcesAClaimLeavesOut
        // A read that cannot run warms nothing, and the per-item path is unchanged (#1154).
        func rows(in state: UploadBackupSyncQueueState, limit: Int) -> [UploadBackupSyncQueueEntry] {
            if case .found(let found) = StoreLookup(catching: {
                try queue.decisionEntries(
                    in: state, updatedBefore: cutoff, limit: limit, excludingSourcesOf: excluded, admittingFiles: files,
                    deferringGraceVideos: deferredVideos)
            }) {
                return found
            }
            return []
        }
        // The claim takes runnable rows newest revision first, whatever their state. Warm the rows in that order, so
        // the window covers the rows that start next and not only the rows of one state. This is the order of a pass
        // that the person starts. An automatic pass in the background claims the photos on the device first
        // (`local_read_failed`), and a `needsRemoteReconciliation` row is claimed but never warmed; such rows can
        // still cost their own request.
        let window = configuration.primeWindow
        var peek = UploadBackupSyncQueueEntry.inClaimOrder(
            rows(in: .discovered, limit: window) + rows(in: .queuedForUpload, limit: window), entry: { $0 })
        // A dismissed photo needs a check and no duplicate check. Its record is encoded text, and a pending record that
        // this build cannot read (below) lives in another store, so the read cannot leave either out. A dismissed photo
        // leaves the list before the cut; both kinds can still crowd the window of their state, which costs requests.
        peek.removeAll { $0.isDismissedSourceRecheck }
        peek.removeSubrange(min(window, peek.count)...)
        // A photo whose pending row this build cannot read waits at its claim; its name goes to Proton only once its
        // row reads again (#982).
        peek.removeAll { exclusion(of: $0.source) == .unreadable }
        guard !peek.isEmpty else { return }
        let descriptors = peek.map { entry in
            UploadResourceDescriptor(
                source: entry.source,
                fileURL: Self.primePlaceholderURL,
                filename: entry.originalFilename,
                fileSize: entry.byteCount ?? 0,
                modificationDate: entry.updatedAt
            )
        }
        await identityResolver.prime(descriptors)
    }

    // MARK: - Per-entry processing

    private func process(
        _ queuedEntry: UploadBackupSyncQueueEntry, localReadFailure: StoreLookup<Void>, workIntent: LibraryWorkIntent
    ) async {
        #if ENCRYPTED_MEMORIES_UPGRADE_TEST
            UpgradeTestProbe.checkpoint("backup.claimed")
        #endif
        var checkingEntry = queuedEntry
        let isSourceRecheck = checkingEntry.isDismissedSourceRecheck
        let key = Self.key(checkingEntry)
        let executionGeneration = UUID()
        activeExecutions[key] = ActiveExecution(
            generation: executionGeneration,
            source: checkingEntry.source,
            revision: checkingEntry.revision,
            preparationFraction: 0,
            uploadFraction: 0
        )
        let preparationProgress = preparationHandler(for: key, generation: executionGeneration)
        // `claimRunnable` already moved this row to `.checking` in the same transaction that
        // reserved it. Mirror that persisted transition without paying a second SQLite write.
        let persistedState: UploadBackupSyncQueueState = .checking
        inFlightNames[key] = checkingEntry.originalFilename
        progress.currentItemName = checkingEntry.originalFilename
        // Released the instant this entry settles, so temp exports never accumulate across a pass.
        var resourceCleanup: (@Sendable () -> Void)?
        defer {
            resourceCleanup?()
            endActiveExecution(key: key, generation: executionGeneration)
            inFlightNames[key] = nil
            if progress.currentItemName == checkingEntry.originalFilename {
                progress.currentItemName = inFlightNames.values.first
            }
            emitProgress()
        }

        if !isSourceRecheck { adjustProgress(from: checkingEntry.state, to: .checking) }
        emitProgress()

        // A photo with a pending row that this build cannot read waits before its file is exported or hashed: a newer
        // build may have excluded it. A dismissed photo keeps its check, and a saved upload receipt stays. Every
        // revision of the photo waits like this, without a problem. The check before each transfer stays (#982).
        if exclusion(of: checkingEntry.source) == .unreadable {
            if isSourceRecheck {
                rememberDeferredSource(checkingEntry)
                preserveDismissedSourceRecheck(checkingEntry)
            } else if let reconciliation = checkingEntry.remoteCommitReconciliation {
                keepSavedReceipt(checkingEntry, reconciliation: reconciliation, from: persistedState)
            } else {
                retryOrPark(checkingEntry, from: persistedState, error: PendingSourceUnreadableError())
            }
            return
        }

        // Another revision of this source can already belong to the same claim. Release it without another read.
        if deferredSources[Self.sourceKey(kind: checkingEntry.source.kind, identifier: checkingEntry.source.identifier)]
            != nil
        {
            if isSourceRecheck {
                preserveDismissedSourceRecheck(checkingEntry)
            } else if let reconciliation = checkingEntry.remoteCommitReconciliation {
                keepSavedReceipt(checkingEntry, reconciliation: reconciliation, from: persistedState)
            } else {
                deferInterruptedSource(checkingEntry, from: persistedState)
            }
            return
        }

        if !isSourceRecheck, checkingEntry.remoteCommitReconciliation == nil,
            await deferVideoInGrace(checkingEntry.source)
        {
            restoreUnstartedClaim(queuedEntry, from: persistedState)
            return
        }

        // A row whose last Photos request stalled held the one heavy-work permit until its bound. While other photos wait,
        // a pass takes at most one such row; the others wait their stall wait once more, without an attempt and without
        // a new count, so several of them cannot keep every other photo waiting (#1674). With nothing else to run, the
        // row runs.
        if Self.lastPhotosWaitStalled(checkingEntry) {
            if tookStalledRow, await otherWorkWaits(besides: checkingEntry.source) {
                waitBehindOtherPhotos(checkingEntry, from: persistedState)
                return
            }
            tookStalledRow = true
        }

        // A background pass takes the photos on the device first (#274). Only a row that the claim checked against the
        // list and found unlisted (`absent`) can wait; `unknown` reads as today. A source waits at most once per pass,
        // so another revision from the same claim reads at once instead of waiting again.
        let sourceKey = Self.sourceKey(kind: checkingEntry.source.kind, identifier: checkingEntry.source.identifier)
        let claimFoundNoHint: Bool
        if case .absent = localReadFailure { claimFoundNoHint = true } else { claimFoundNoHint = false }
        let mayWaitAfterFailedLocalRead =
            !isSourceRecheck && claimFoundNoHint && !localReadFailureDeferrals.contains(sourceKey)
            && ordersLocalReadFailuresLast(workIntent)

        let resolved: BackupResolvedResource?
        do {
            let resolvingEntry = checkingEntry
            let hasReceipt = resolvingEntry.remoteCommitReconciliation != nil
            let resolver = self.resolver
            let policy = configuration.throttle
            let inputs = throttleInputs
            // Only the photo library backup may leave out missing companions of an edit, on the last check of a row
            // whose file Photos reports missing. An edit recipe that the read on the device already reports missing
            // goes earlier, from the first check (#1615). A dismissed row keeps its check without an upload.
            let usedChecks = Self.usedReportedMissingChecks(resolvingEntry, now: now())
            let omitsMissingPairedVideo =
                configuration.leavesOutMissingLivePhotoVideos && !isSourceRecheck && usedChecks
            let omitsMissingEditRecipe: BackupEditRecipeOmission =
                !configuration.leavesOutMissingEditRecipes || isSourceRecheck
                ? .never : usedChecks ? .whenReportedMissing : .whenMissingOnDevice
            let hints = localReadFailureHints
            let queue = self.queue
            let readAdmission: BackupResourceReadAdmission = { read in
                try Task.checkCancellation()
                if isSourceRecheck {
                    guard policy.maxConcurrentItems(for: inputs()) > 0 else { throw BackupWorkDeferredError() }
                }
                // The row waits only when both lists hold the hint; otherwise its next claim could miss it and wait
                // again. The app may have come to the foreground since the claim.
                if read == .afterFailedLocalRead, mayWaitAfterFailedLocalRead, inputs().isAppInBackground,
                    hints?.insert(resolvingEntry.source) == true,
                    queue.addLocalReadFailureHints([resolvingEntry.source])
                {
                    throw LocalReadFailureDeferral()
                }
            }
            resolved = try await resourceCoordinator.withHeavyPermit(
                Self.materializationRequest(workIntent),
                identifyAdmissionCancellation: hasReceipt,
                operation: { _ in
                    #if DEBUG
                        Self.beforeFirstResourceRead?()
                    #endif
                    do {
                        try readAdmission(.sourceRead)
                        try Task.checkCancellation()
                    } catch is CancellationError where hasReceipt && Task.isCancelled {
                        throw LibraryWorkAdmissionCancelled()
                    }
                    return try await resolver.resolve(
                        resolvingEntry, onPreparationProgress: preparationProgress, readAdmission: readAdmission,
                        omittingMissingPairedVideo: omitsMissingPairedVideo,
                        omittingMissingEditRecipe: omitsMissingEditRecipe)
                })
        } catch is LibraryWorkAdmissionCancelled {
            _ = recordCancellation(CancellationError(), for: checkingEntry)
            restoreUnstartedClaim(checkingEntry, from: persistedState)
            return
        } catch is LocalReadFailureDeferral {
            localReadFailureDeferrals.insert(sourceKey)
            revert(checkingEntry, from: persistedState)
            return
        } catch is BackupWorkDeferredError {
            putBack(checkingEntry, from: persistedState, isSourceRecheck: isSourceRecheck)
            return
        } catch is BackupSourceLocationUnavailableError {
            waitForUnavailableLocation(checkingEntry, from: persistedState)
            return
        } catch {
            if recordCancellation(error, for: checkingEntry) {
                putBack(checkingEntry, from: persistedState, isSourceRecheck: isSourceRecheck)
                return
            }
            if isSourceRecheck {
                if UploadError.isCancellation(error) { rememberDeferredSource(checkingEntry) }
                let definitiveMissing: Bool
                switch error as? UploadError {
                case .sourceReportedMissing, .fileMissing: definitiveMissing = true
                default: definitiveMissing = false
                }
                if definitiveMissing, !stopRequested, !Task.isCancelled,
                    configuration.throttle.maxConcurrentItems(for: throttleInputs()) > 0
                {
                    retainDismissedSourceRecheck(checkingEntry)
                } else {
                    let failedRead =
                        !definitiveMissing && !UploadError.isCancellation(error)
                        && !stopRequested && !Task.isCancelled
                        && configuration.throttle.maxConcurrentItems(for: throttleInputs()) > 0
                    let readyAt: Date?
                    if case .sourceNotReady(_, let until) = error as? UploadError {
                        readyAt = until
                    } else {
                        readyAt = nil
                    }
                    preserveDismissedSourceRecheck(
                        checkingEntry, failedRead: failedRead, readyAt: readyAt,
                        stalledRequest: Self.isStalledSourceRequest(error))
                }
                return
            }
            if stopRequested {
                revert(checkingEntry, from: persistedState)
            } else {
                retryOrPark(checkingEntry, from: persistedState, error: error)
            }
            return
        }

        // A resolve can already hold temp files, such as an iCloud original its identity pass staged.
        resourceCleanup = resolved?.cleanup
        if sourceWasRemoved(checkingEntry) { return }

        if isSourceRecheck {
            guard !stopRequested, !Task.isCancelled,
                configuration.throttle.maxConcurrentItems(for: throttleInputs()) > 0
            else {
                preserveDismissedSourceRecheck(checkingEntry)
                return
            }
            guard let resolved else {
                retainDismissedSourceRecheck(checkingEntry)
                return
            }
            guard Self.provesReturnedSource(resolved, for: checkingEntry) else {
                preserveDismissedSourceRecheck(checkingEntry, failedRead: true)
                return
            }
            var released = checkingEntry
            released.state = .checking
            released.lastError = nil
            released.updatedAt = now()
            guard transitionDismissedSourceRecheck(released, matching: checkingEntry) else { return }
            checkingEntry = released
        }
        guard let resolved else {
            // The source has no backup work of its own now: the library no longer lists it, or it belongs to another
            // photo. The catalog hook decides which.
            discardMissingSource(checkingEntry, from: persistedState, sourceIsUnavailable: true)
            return
        }
        resourcePressureStreak = 0  // A successful export indicates available volume space.
        if stopRequested {
            revert(checkingEntry, from: persistedState)
            return
        }

        let entry = checkingEntry
        // An edit, or the undo of one, moves its earlier uploads to the trash once it is backed up, and they can hold
        // the Live Photo video. Without the edit journal the backup cannot tell, so it assumes an edit. Such a photo
        // keeps today's end before the duplicate check: it uploads nothing, replaces nothing, and moves nothing to the
        // trash.
        if resolved.omitsMissingPairedVideo,
            editReplacement.map({
                $0.isReplacing(entry.source)
                    || $0.replacesEarlierUploads(of: entry.source, edited: Self.isEdited(resolved))
            }) ?? true
        {
            retryOrPark(entry, from: persistedState, error: UploadError.sourceReportedMissing(entry.originalFilename))
            return
        }
        // An edit that replaces an earlier upload also omits its edit recipe: the earlier upload could hold the
        // recipe, so an upload without it would silently drop what the backup had. The journal proves that only by
        // naming an earlier upload of this photo, as a target or as a gone photo; that the photo is edited alone
        // proves nothing, because every photo with edit evidence reports no distinct revision. Without the edit
        // journal the backup cannot tell, so it assumes a replacement. Such a photo keeps today's end before the
        // duplicate check: it uploads nothing and replaces nothing. The duplicate check can name an earlier upload
        // too, so the decision below asks again (#1615).
        if omittedRecipeWouldReplace(resolved, of: entry.source) {
            retryOrPark(entry, from: persistedState, error: UploadError.sourceReportedMissing(entry.originalFilename))
            return
        }
        if let reconciliation = entry.remoteCommitReconciliation {
            await reconcileRemoteCommit(
                reconciliation,
                for: entry,
                from: persistedState,
                resolved: resolved,
                workIntent: workIntent
            )
            return
        }

        let scopedOutcome: PrimaryScopedOutcome
        do {
            scopedOutcome = try await identityResolver.withUploadDecision(
                resolved.descriptor.withWorkIntent(workIntent).withBackupRevision(resolved.candidate.snapshot.revision),
                onRemoteCommit: { [queue, now, events] identity, receipt in
                    // Durable before anything else: the grid can swap the pending tile for this photo even if
                    // the app ends before local settlement, and an exclusion that raced the commit is honored.
                    // A failed write stops settlement like a failed receipt write; the next pass resolves the
                    // committed photo as a duplicate instead of uploading it again.
                    if resolved.descriptor.source == entry.source,
                        events?.recordHandoff(
                            source: entry.source,
                            revision: entry.revision,
                            remote: receipt.uid,
                            kind: .uploaded
                        ) == .failed
                    {
                        throw UploadError.internalFailure(.pendingHandoffNotSaved)
                    }
                    let reconciliation = UploadRemoteCommitReconciliation(
                        source: resolved.descriptor.source,
                        identity: identity,
                        receipt: receipt,
                        descriptor: UploadResourceDescriptorSnapshot(resolved.descriptor),
                        queueBinding: UploadRemoteCommitQueueBinding(
                            source: entry.source,
                            revision: entry.revision,
                            uploadedRevision: resolved.candidate.snapshot.revision
                        )
                    )
                    guard
                        queue.markNeedsRemoteReconciliation(
                            source: entry.source,
                            revision: entry.revision,
                            reconciliation: reconciliation,
                            lastError: "Remote upload is awaiting local reconciliation.",
                            updatedAt: now()
                        )
                    else {
                        // The row is gone, for example after a deletion or an exclusion. The handoff above keeps
                        // the photo and, for an exclusion, schedules its trash. Settlement ends as cancelled; the
                        // runner ends the pass unless it removed this source itself.
                        // A failed read is no removal: it ends settlement as a store failure, which stops the pass.
                        switch try queue.decisionEntry(for: entry.source, revision: entry.revision) {
                        case .absent: throw CancellationError()
                        case .unknown: throw SQLiteStoreUnknownReadError()
                        case .found: break
                        }
                        throw UploadError.internalFailure(.remoteCommitReconciliationNotSaved)
                    }
                },
                operation: { [weak self] preflightResult in
                    guard let self else { throw CancellationError() }
                    if await self.stopWasRequested() { throw CancellationError() }
                    switch preflightResult.decision {
                    case .upload, .uploadReplacingDraft:
                        guard try await self.admitsTransfer(for: entry.source) else { throw CancellationError() }
                        // The duplicate check can have named an earlier upload of this photo just now, for example
                        // this device's own upload with other bytes, and that upload can hold the recipe (#1615).
                        if await self.omittedRecipeWouldReplace(resolved, of: entry.source) {
                            throw UploadError.sourceReportedMissing(entry.originalFilename)
                        }
                        await self.recordUploadEvidence(entry)
                        return try await self.performPrimaryUpload(
                            entry,
                            from: persistedState,
                            resolved: resolved,
                            preflight: preflightResult,
                            workIntent: workIntent,
                            preparationProgress: preparationProgress
                        )
                    case .uploadMissingSecondaries, .skip, .awaitDeletionCheck:
                        return .noUpload(.decision(preflightResult))
                    }
                }
            )
        } catch is BackupGraceVideoDeferred {
            restoreUnstartedClaim(queuedEntry, from: .uploading)
            return
        } catch is BackupWorkDeferredError {
            guard let current = currentState(of: entry, fallback: persistedState) else { return }
            revert(entry, from: current)
            return
        } catch let settlement as UploadRemoteCommitSettlementError {
            if let cancellation = settlement.cancellation { _ = recordCancellation(cancellation, for: entry) }
            if settlement.reconciliationPersisted {
                parkPersistedRemoteCommit(entry, from: .uploading, message: settlement.settlementMessage)
            } else if settlement.cancellation != nil, sourceWasRemoved(entry) {
                // Only this source's work ends. A failed write for a source that is still queued means the local store
                // failed, and that ends the pass.
                revert(entry, from: .uploading)
            } else {
                stopRequested = true
            }
            return
        } catch {
            guard let current = currentState(of: entry, fallback: persistedState) else { return }
            if recordCancellation(error, for: entry) || stopRequested || failedWhileWaitingForWiFi() {
                revert(entry, from: current)
            } else {
                retryOrPark(entry, from: current, error: error)
            }
            return
        }

        switch scopedOutcome {
        case .uploaded(let uid):
            adjustProgress(from: .uploading, to: .needsRemoteReconciliation)
            emitProgress()
            await settleCompound(
                entry,
                from: .needsRemoteReconciliation,
                resolved: resolved,
                primaryUID: uid,
                terminal: .completed,
                workIntent: workIntent
            )

        case .decision(let preflightResult):
            // Proton already holds this still, maybe with its Live Photo tag, or the photo waits for a decision.
            // Without its video it keeps today's end. So does an edit without its recipe that the duplicate check
            // found to replace an earlier upload (#1615).
            if resolved.omitsMissingPairedVideo || omittedRecipeWouldReplace(resolved, of: entry.source) {
                retryOrPark(
                    entry, from: persistedState, error: UploadError.sourceReportedMissing(entry.originalFilename))
                return
            }
            switch preflightResult.decision {
            case .awaitDeletionCheck:
                await awaitDeletionCheck(entry, from: persistedState)
            case .uploadMissingSecondaries(let primaryLinkID, _):
                // This entry IS the primary and the policy proved it active remotely; only paired
                // secondaries would need bytes.
                guard recordDeduplicatedHandoff(entry, remoteLinkID: primaryLinkID, from: persistedState) else {
                    return
                }
                await settleCompound(
                    entry, from: persistedState, resolved: resolved,
                    primaryUID: PhotoUID(volumeID: "", nodeID: primaryLinkID),
                    terminal: .alreadyBackedUp,
                    workIntent: workIntent
                )

            case .skip(let reason, let remoteLinkID):
                switch reason {
                case .activeDuplicate, .knownFromManifest:
                    // The primary is proven remote. Secondaries (a Live Photo's paired video) may
                    // still be missing - settle them before any "backed up" claim. The link-only
                    // reference resolves to the photos volume at the transport layer.
                    if let remoteLinkID,
                        !recordDeduplicatedHandoff(entry, remoteLinkID: remoteLinkID, from: persistedState)
                    {
                        return
                    }
                    await settleCompound(
                        entry, from: persistedState, resolved: resolved,
                        primaryUID: remoteLinkID.map { PhotoUID(volumeID: "", nodeID: $0) },
                        terminal: .alreadyBackedUp,
                        workIntent: workIntent
                    )

                case .trashedDuplicate, .deletedRemotely:
                    // Respect the user's remote deletion: no upload, and explicitly not backed up.
                    // No preflight record either - the next scan re-checks, so restoring from the
                    // Proton trash naturally flips this to alreadyBackedUp later.
                    await finishSkippedRemoteDeletion(entry, from: persistedState, resolved: resolved)

                case .draftExists:
                    // Another upload (possibly our own crashed one) occupies the name.
                    parkBehindDraft(entry, from: persistedState, key: key, endsExecutionOnPermanentPark: true)

                case .inconsistentRemoteState:
                    retryOrPark(
                        entry, from: persistedState,
                        error: UploadError.internalFailure(.remoteInconsistent))
                }
            case .upload, .uploadReplacingDraft:
                retryOrPark(
                    entry,
                    from: persistedState,
                    error: UploadError.internalFailure(.uploadDecisionWithoutTransport)
                )
            }
        }
    }

    private func stopWasRequested() -> Bool { stopRequested }

    /// True when `resolved` leaves out its edit recipe and the upload would replace an earlier upload of `source`:
    /// the earlier upload could hold the recipe, so the photo keeps the end of a missing photo. Without the edit
    /// journal the backup cannot tell, so it assumes a replacement.
    private func omittedRecipeWouldReplace(
        _ resolved: BackupResolvedResource, of source: UploadSourceIdentity
    ) -> Bool {
        resolved.omitsMissingEditRecipe && (editReplacement.map { $0.isReplacing(source) } ?? true)
    }

    /// A source whose pending row this build cannot read, for example one that a newer build wrote.
    private struct PendingSourceUnreadableError: Error {}

    /// Nil when the answer is unknown. A runner without `events` and `exclusions` has no source to leave out.
    private func exclusion(of source: UploadSourceIdentity) -> BackupSourceExclusion? {
        if let events { return events.exclusion(of: source) }
        guard let exclusions else { return .included }
        return exclusions.exclusion(of: source)
    }

    /// Checked right before every resource transfer, primary and secondary. A source that the person
    /// excluded is removed like a local deletion. A source with a pending row that this build cannot read waits,
    /// and its rows stay: `PendingSourceUnreadableError`. An unknown answer ends the pass without removing
    /// anything, so no photo uploads while its exclusion cannot be read.
    private func admitsTransfer(for source: UploadSourceIdentity) async throws -> Bool {
        guard !sourceWasRemoved(source) else { return false }
        switch exclusion(of: source) {
        case .included?:
            return true
        case .excluded?:
            await removeSources(kind: source.kind, identifiers: [source.identifier])
            return false
        case .unreadable?:
            throw PendingSourceUnreadableError()
        case nil:
            stopRequested = true
            return false
        }
    }

    /// Reads the network right before a transfer. The claim can be minutes earlier, for example while an original
    /// downloads from iCloud, and the device can have left Wi-Fi meanwhile. A transfer that must wait for Wi-Fi does
    /// not start; its row returns to the queue without spending an attempt, and the pass then waits for Wi-Fi.
    private func transferNetwork() throws -> BackupThrottleInputs {
        let inputs = throttleInputs()
        guard !inputs.waitsForWiFi else { throw BackupWorkDeferredError() }
        return inputs
    }

    /// A transfer that fails while the backup must wait for Wi-Fi is not the photo's fault: the system refuses the
    /// bytes on cellular data, or the network changed under the transfer. The row waits for Wi-Fi like a stop.
    private func failedWhileWaitingForWiFi() -> Bool {
        throttleInputs().waitsForWiFi
    }

    private func recordUploadEvidence(_ entry: UploadBackupSyncQueueEntry) {
        // Only the primary resource of a photo library asset with an edit replacement can name superseded uploads.
        var replaces: [PhotoUID] = []
        if let editReplacement, entry.source.kind == .photoLibraryAsset, entry.source.resource == .primary {
            replaces = editReplacement.journal.entry(for: entry.source).allSuperseded
        }
        events?.recordUploadEvidence(source: entry.source, revision: entry.revision, replaces: replaces)
    }

    /// Link-only duplicate results resolve to the photos volume; the grid fills in its volume ID. A failed
    /// write keeps the row retryable, so the mapping and any deferred action are never stranded.
    private func recordDeduplicatedHandoff(
        _ entry: UploadBackupSyncQueueEntry,
        remoteLinkID: String,
        from state: UploadBackupSyncQueueState
    ) -> Bool {
        guard
            events?.recordDeduplicatedHandoff(
                source: entry.source, revision: entry.revision, remoteLinkID: remoteLinkID) == .failed
        else { return true }
        // The store refuses the record of a photo whose pending row it cannot read; that photo waits (#982).
        let error: Error =
            exclusion(of: entry.source) == .unreadable
            ? PendingSourceUnreadableError() : UploadError.internalFailure(.pendingHandoffNotSaved)
        retryOrPark(entry, from: state, error: error)
        return false
    }

    /// The heavy permit for reading or exporting a photo's bytes.
    private static func materializationRequest(_ intent: LibraryWorkIntent) -> LibraryWorkRequest {
        LibraryWorkRequest(workload: .backupMaterialization, intent: intent, memoryClass: .large)
    }

    /// The descriptor to upload for a primary or secondary resource that the duplicate check sent to upload.
    /// Before the original is copied: a file that cannot fit into the account is neither copied nor sent. Replacing
    /// a draft is left to Proton, because the draft's own blocks may be what fills the account. A late materialized
    /// file whose bytes differ from the checked ones throws `BackupWorkDeferredError`: the photo waits for the next
    /// pass. The progress handler is made once the permit is granted, as before.
    nonisolated private func uploadDescriptor(
        for resource: some BackupResourceMaterializing,
        checked result: UploadPreflightResult,
        workIntent: LibraryWorkIntent,
        preparationProgress: @escaping @Sendable () async -> BackupResourcePreparationHandler
    ) async throws -> UploadResourceDescriptor {
        // A file that must wait now is not copied first.
        _ = try await transferNetwork()
        if result.decision != .uploadReplacingDraft {
            try await uploader.ensureRemoteCapacity(
                forBytes: resource.descriptor.fileSize, filename: resource.descriptor.filename)
        }
        guard resource.hasDeferredMaterialization else { return resource.descriptor }
        let descriptor = try await resourceCoordinator.withHeavyPermit(Self.materializationRequest(workIntent)) { _ in
            try await resource.materializedDescriptor(onPreparationProgress: await preparationProgress())
        }
        guard descriptor.precomputedSHA1Digest == result.identity.sha1Digest else { throw BackupWorkDeferredError() }
        return descriptor
    }

    private func performPrimaryUpload(
        _ entry: UploadBackupSyncQueueEntry,
        from state: UploadBackupSyncQueueState,
        resolved: BackupResolvedResource,
        preflight preflightResult: UploadPreflightResult,
        workIntent: LibraryWorkIntent,
        preparationProgress: @escaping BackupResourcePreparationHandler
    ) async throws -> UploadDecisionOperationResult<PrimaryScopedOutcome> {
        let descriptor = try await uploadDescriptor(
            for: resolved, checked: preflightResult, workIntent: workIntent,
            preparationProgress: { preparationProgress })
        // Materialization can take a while; an exclusion saved meanwhile must still stop the transfer.
        guard try await admitsTransfer(for: entry.source) else { throw CancellationError() }
        let network = try transferNetwork()
        let key = Self.key(entry)
        guard transition(entry, from: state, to: .uploading) != nil else {
            throw UploadError.internalFailure(.queueNotUploading)
        }
        let token = UUID()
        inFlightTokens[key] = token
        defer {
            inFlightTokens[key] = nil
        }
        // An upload that keeps its earlier uploads names none of them as replaced. An edit that waits for its
        // original still names them, because a reader counts only a named link outside the library as replaced.
        let replacesEarlierUploads =
            editReplacement?.replacesEarlierUploads(of: entry.source, edited: Self.isEdited(resolved)) == true
        let lineage = replacesEarlierUploads ? preflightResult.lineage : nil

        var request = PhotoUploadRequest(
            queueItemID: UUID(),
            cancellationToken: token,
            fileURL: descriptor.fileURL,
            name: descriptor.filename,
            mediaType: resolved.mediaType,
            fileSize: descriptor.fileSize,
            captureTime: resolved.captureDate,
            modificationDate: resolved.descriptor.modificationDate,
            tags: Self.primaryTags(for: resolved.secondaries),
            additionalMetadata: PhotoUploadMetadataEncoder.fillingCameraDevice(
                in: resolved.additionalMetadata, mediaType: resolved.mediaType, fileURL: descriptor.fileURL)
                + (lineage.map { [$0.additionalMetadata] } ?? [])
        )
        .applying(identity: preflightResult.identity)
        .replacingExistingDraft(preflightResult.decision == .uploadReplacingDraft)
        request.allowsExpensiveNetwork = network.usesMobileData

        let uid = try await uploadWithWatchdog(
            source: entry.source,
            request,
            for: entry,
            itemBaseFraction: 0,
            itemFractionWeight: 1 / Double(1 + resolved.secondaries.count)
        )
        return .remoteCommitted(
            .uploaded(uid),
            receipt: UploadRemoteCommitReceipt(uid)
        )
    }

    private func reconcileRemoteCommit(
        _ reconciliation: UploadRemoteCommitReconciliation,
        for entry: UploadBackupSyncQueueEntry,
        from state: UploadBackupSyncQueueState,
        resolved: BackupResolvedResource,
        workIntent: LibraryWorkIntent
    ) async {
        guard Self.receiptBelongs(reconciliation, to: entry, resolvedRevision: resolved.candidate.snapshot.revision)
        else {
            // The receipt proves only the revision it was saved for. Recording it now could overwrite a newer backup of
            // this source, so nothing is recorded and the ordinary path hashes and deduplicates the current revision.
            requeueWithoutReceipt(entry, from: state)
            return
        }
        do {
            let recorded = try await UploadRemoteCommitRecording.record(
                reconciliation, for: entry, events: events, identityResolver: identityResolver,
                descriptorOrPark: {
                    guard let descriptor = resolved.descriptor(of: reconciliation.source) else {
                        parkRemoteReconciliation(
                            entry, reconciliation: reconciliation, from: state,
                            message: "Committed resource is not currently available for local reconciliation.")
                        return nil
                    }
                    return descriptor
                },
                onHandoffFailure: {
                    // Keep the receipt: the handoff must be durable before the row can settle.
                    parkRemoteReconciliation(
                        entry, reconciliation: reconciliation, from: state,
                        message: "Pending handoff could not be persisted.")
                })
            guard recorded else { return }
        } catch UploadRemoteCommitObsolescence.deleted {
            do {
                _ = try await preflight.invalidateProof(resolved.candidate.snapshot)
                try Task.checkCancellation()
                parkForDeletionChoice(entry, from: state)
            } catch {
                _ = recordCancellation(error, for: entry)
                parkRemoteReconciliation(
                    entry, reconciliation: reconciliation, from: state,
                    message: error.localizedDescription)
            }
            return
        } catch UploadRemoteCommitObsolescence.moved {
            requeueWithoutReceipt(entry, from: state)
            return
        } catch {
            _ = recordCancellation(error, for: entry)
            parkRemoteReconciliation(
                entry,
                reconciliation: reconciliation,
                from: state,
                message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
            return
        }

        if reconciliation.source == resolved.descriptor.source {
            await settleCompound(
                entry,
                from: state,
                resolved: resolved,
                primaryUID: reconciliation.receipt.uid,
                terminal: .completed,
                workIntent: workIntent
            )
        } else {
            // The secondary manifest is repaired. Re-run the primary's cheap duplicate decision
            // to recover its UID, then the compound pass will skip this secondary from manifest.
            requeueWithoutReceipt(entry, from: state)
        }
    }

    /// A receipt settles only the revision whose bytes it uploaded, from the queue row it is bound to. A receipt without
    /// a binding, as written by older builds, and one without the uploaded revision use the row revision instead.
    static func receiptBelongs(
        _ reconciliation: UploadRemoteCommitReconciliation,
        to entry: UploadBackupSyncQueueEntry,
        resolvedRevision: UploadBackupRevision
    ) -> Bool {
        guard let binding = reconciliation.queueBinding else { return resolvedRevision == entry.revision }
        guard binding.source == entry.source, binding.revision == entry.revision else { return false }
        return resolvedRevision == (binding.uploadedRevision ?? entry.revision)
    }

    /// Clears the receipt and returns the row to the ordinary path.
    private func requeueWithoutReceipt(_ entry: UploadBackupSyncQueueEntry, from state: UploadBackupSyncQueueState) {
        persist(
            entry, from: state, to: .discovered, attempts: nil, lastError: nil,
            updatedAt: now())
    }

    private func parkRemoteReconciliation(
        _ entry: UploadBackupSyncQueueEntry,
        reconciliation: UploadRemoteCommitReconciliation,
        from state: UploadBackupSyncQueueState,
        message: String
    ) {
        rememberDeferredSource(entry)
        let issue = boundedDeferralIssue(detail: message, previous: BackupIssueRecord.decode(entry.lastError))
        let nextAttempt = issue.nextAttemptAt ?? now().addingTimeInterval(30)
        guard
            queue.markNeedsRemoteReconciliation(
                source: entry.source,
                revision: entry.revision,
                reconciliation: reconciliation,
                lastError: issue.persistedValue,
                updatedAt: nextAttempt
            )
        else {
            stopRequested = true
            return
        }
        adjustProgress(from: state, to: .needsRemoteReconciliation)
        emitProgress()
    }

    /// A photo that waits before its read keeps its saved upload receipt and the reason it already shows.
    private func keepSavedReceipt(
        _ entry: UploadBackupSyncQueueEntry,
        reconciliation: UploadRemoteCommitReconciliation,
        from state: UploadBackupSyncQueueState
    ) {
        parkRemoteReconciliation(
            entry, reconciliation: reconciliation, from: state,
            message: BackupIssueRecord.decode(entry.lastError)?.detail ?? L10n.string("error.upload_cancelled"))
    }

    /// The first local settlement failure uses the same backoff as a later reconciliation failure.
    private func parkPersistedRemoteCommit(
        _ entry: UploadBackupSyncQueueEntry, from state: UploadBackupSyncQueueState, message: String
    ) {
        if sourceWasRemoved(entry) { return }
        // A row that cannot be read or that is gone has no receipt to park: the pass stops either way.
        let lookup: StoreLookup<UploadBackupSyncQueueEntry>
        do { lookup = try queue.decisionEntry(for: entry.source, revision: entry.revision) } catch { lookup = .unknown }
        guard case .found(let persisted) = lookup, let reconciliation = persisted.remoteCommitReconciliation
        else {
            PhotoDiagnostics.shared.increment("backup.remoteCommitReconciliationUnavailable")
            PhotoDiagnostics.shared.emitDebug(
                "BackupSync", ["kind": BackupIssueKind.localState.rawValue, "error": "Committed receipt unavailable"])
            stopRequested = true
            return
        }
        parkRemoteReconciliation(
            entry, reconciliation: reconciliation, from: state,
            message: message)
    }

    // MARK: - Compound settlement (secondaries after the primary)

    private final class QueueReadFailure: @unchecked Sendable {
        private let lock = NSLock()
        private var failed = false
        var occurred: Bool { lock.withLock { failed } }
        /// A read that throws or answers unknown has failed; the settlement then reports a store failure.
        func read<Row>(_ operation: () throws -> StoreLookup<Row>) rethrows -> StoreLookup<Row> {
            do {
                let lookup = try operation()
                if case .unknown = lookup { lock.withLock { failed = true } }
                return lookup
            } catch {
                lock.withLock { failed = true }
                throw error
            }
        }
    }

    private enum SecondaryOutcome {
        case allSettled
        case failed(remaining: Int, error: any Error)
        case reconciliationPending
        case storeUnavailable
        case blockedByDraft
        case skippedRemoteDeletion
        case cancelled
    }

    /// A series uploads its frames as related photos of its main photo.
    private static func isSeries(_ resolved: BackupResolvedResource) -> Bool {
        resolved.secondaries.contains(where: { $0.descriptor.source.resource.isBurstMember })
    }

    private static func isEdited(_ resolved: BackupResolvedResource) -> Bool {
        resolved.candidate.snapshot.editRevision == .unavailable
    }

    private static func holdsOriginal(_ resolved: BackupResolvedResource) -> Bool {
        EditedPhotoReplacement.holdsOriginal(
            editRevision: resolved.candidate.snapshot.editRevision,
            secondaries: resolved.secondaries.map(\.descriptor.source.resource))
    }

    /// Uploads/dedupes any secondary resources, then - and only then - marks the compound backed
    /// up. Partial secondary failure records honest pending state and retries the whole entry;
    /// the primary is never re-uploaded (its manifest row short-circuits the next pass).
    private func settleCompound(
        _ entry: UploadBackupSyncQueueEntry,
        from state: UploadBackupSyncQueueState,
        resolved: BackupResolvedResource,
        primaryUID: PhotoUID?,
        terminal: UploadBackupSyncQueueState,
        workIntent: LibraryWorkIntent
    ) async {
        var persistedState = state
        let isSeries = Self.isSeries(resolved)
        // An edit that replaces an earlier upload uploads its secondaries under the edited photo again: their
        // earlier copies are related photos of the earlier photo and move to the trash with it.
        let replacesEarlierUpload = editReplacement?.isReplacing(entry.source) == true
        if !resolved.secondaries.isEmpty {
            if persistedState != .uploading {
                guard let nextState = transition(entry, from: persistedState, to: .uploading) else { return }
                persistedState = nextState
            }
            guard let primaryUID else {
                // No remote reference for the primary - cannot pair secondaries safely.
                retryOrPark(
                    entry, from: persistedState,
                    error: UploadError.internalFailure(.remoteInconsistent))
                return
            }
            switch await settleSecondaries(
                resolved.secondaries,
                primaryUID: primaryUID,
                requiresRelatedMatch: replacesEarlierUpload,
                entry: entry,
                entryKey: Self.key(entry),
                uploadedRevision: resolved.candidate.snapshot.revision,
                workIntent: workIntent
            ) {
            case .allSettled:
                break
            case .failed(let remaining, let error):
                do {
                    try await preflight.markPending(
                        resolved.candidate.snapshot,
                        pendingResourceCount: remaining
                    )
                } catch {
                    retryOrPark(entry, from: persistedState, error: error)
                    return
                }
                // Preserve the concrete error. In particular, an NSURLError timeout/reset from a
                // secondary must reach `retryOrPark` as a transient network failure and can never
                // consume the compound's permanent retry budget.
                retryOrPark(entry, from: persistedState, error: error)
                return
            case .reconciliationPending, .storeUnavailable:
                return
            case .blockedByDraft:
                do {
                    if try await primaryWasDeletedAfterUpload(resolved.descriptor) {
                        await finishSkippedRemoteDeletion(entry, from: persistedState, resolved: resolved)
                        return
                    }
                } catch {
                    retryOrPark(entry, from: persistedState, error: error)
                    return
                }
                parkBehindDraft(
                    entry, from: persistedState, key: Self.key(entry), endsExecutionOnPermanentPark: false)
                return
            case .skippedRemoteDeletion:
                await finishSkippedRemoteDeletion(entry, from: persistedState, resolved: resolved)
                return
            case .cancelled:
                revert(entry, from: persistedState)
                return
            }
            // Series migration: an earlier build uploaded this main photo alone and untagged. Its members are
            // related to it now, so the existing node needs the bursts tag. The main photo never uploads again.
            if terminal == .alreadyBackedUp, let tagAdder, isSeries {
                do {
                    try await tagAdder.addTags([PhotoTag.bursts.rawValue], to: primaryUID)
                } catch {
                    retryOrPark(entry, from: persistedState, error: error)
                    return
                }
            }
            // A Live Photo earns tag 3 only when its video is proven backed up. Both parts upload untagged;
            // if the video never settles, the still shows no indicator. A failed tag add retries the whole
            // row - the parts are already remote, so only the tag call repeats - until the tag is confirmed.
            if resolved.secondaries.contains(where: { $0.descriptor.source.resource == .livePairedVideo }) {
                // Without a tag adder the tag can never be confirmed, so the row fails visibly instead of
                // silently uploading the pair without the Live Photo indicator.
                guard let tagAdder else {
                    retryOrPark(entry, from: persistedState, error: UploadError.tagAdderUnavailable)
                    return
                }
                do {
                    try await tagAdder.addTags([PhotoTag.livePhotos.rawValue], to: primaryUID)
                } catch {
                    retryOrPark(entry, from: persistedState, error: error)
                    return
                }
            }
        }
        if let editReplacement, let primaryUID {
            do {
                // Before the trash: forgetting too early costs one extra duplicate check, forgetting too late lets a
                // crash leave an undone edit counted as backed up.
                if replacesEarlierUpload {
                    try await preflight.forgetEarlierStates(of: resolved.candidate.snapshot)
                    guard queue.removeSettledRevisions(of: entry.source, except: entry.revision) else {
                        throw UploadError.internalFailure(.queueNotUpdated)
                    }
                }
                let earlier = BackupIssueRecord.decode(entry.lastError)
                let sameWait = BackupItemOutcome.isWaitingForOriginal(earlier?.detail)
                let outcome = try await editReplacement.replaceSuperseded(
                    of: entry.source,
                    with: primaryUID,
                    edited: Self.isEdited(resolved),
                    holdsOriginal: Self.holdsOriginal(resolved),
                    externalIdentifier: resolved.descriptor.externalIdentifier,
                    localEditTime: resolved.photoLibraryEditTime,
                    localCreationDate: resolved.descriptor.photoLibraryCreationDate,
                    externalIdentifierIsUnique: resolved.descriptor.externalIdentifierIsUnique,
                    originalSHA1Hex: resolved.descriptor.originalSHA1Hex
                )
                SupportEventTrail.shared.record(
                    Self.supportEventKind(of: outcome), subject: entry.source.identifier)
                switch outcome {
                case .replaced(let retiredAny):
                    if retiredAny { await identityResolver.invalidateCachedRemoteState() }
                case .waiting:
                    // Some earlier mains may have retired while another still protects an original resource.
                    await identityResolver.invalidateCachedRemoteState()
                    try await preflight.markPending(resolved.candidate.snapshot)
                    // The key, not a sentence: a new language or new copy keeps the same count.
                    let detail = "backup.issue_waiting_original"
                    let waits = sameWait ? (earlier?.automaticRetryAttempt ?? 0) + 1 : 0
                    let eligibleAt = now().addingTimeInterval(
                        Self.waitingReplacementDelay(afterWaits: waits, first: min(180, longestRegularRetryWait)))
                    let since = BackupItemOutcome.waitStart(continuing: earlier, sameWait: sameWait, now: now())
                    let ended = now().timeIntervalSince(since) >= BackupItemOutcome.longWaitThreshold
                    let issue = BackupIssueRecord(
                        kind: .unknown, detail: detail, nextAttemptAt: ended ? nil : eligibleAt,
                        automaticRetryAttempt: waits, waitingSince: since, remoteCopyUnavailable: ended ? true : nil)
                    persist(
                        entry, from: persistedState, to: ended ? .failed : .discovered, attempts: entry.attempts,
                        lastError: issue.persistedValue, updatedAt: ended ? now() : eligibleAt,
                        endingExecutionOf: Self.key(entry))
                    return
                case .replacementGone:
                    // The person removed the photo that the earlier ones waited for. Like every deletion in
                    // Proton, it stays out of the backup until a restore.
                    await finishSkippedRemoteDeletion(entry, from: persistedState, resolved: resolved)
                    return
                case .kept:
                    break
                }
                events?.settleUploadEvidence(
                    source: entry.source, revision: entry.revision,
                    retired: Set(editReplacement.journal.entry(for: entry.source).retired)
                )
            } catch {
                if stopRequested {
                    revert(entry, from: persistedState)
                } else {
                    retryOrPark(entry, from: persistedState, error: error)
                }
                return
            }
        }
        do {
            try await preflight.markBackedUp(resolved.candidate.snapshot)
            #if ENCRYPTED_MEMORIES_UPGRADE_TEST
                UpgradeTestProbe.checkpoint("backup.localRecord")
            #endif
        } catch {
            retryOrPark(entry, from: persistedState, error: error)
            return
        }
        // For diagnostics, the note keeps why the photo backed up without its Live Photo video.
        finish(
            entry, from: persistedState, as: terminal,
            message: resolved.omitsMissingPairedVideo ? Self.missingPairedVideoNote : nil, resolved: resolved)
    }

    /// Parks a photo whose backup was removed from Proton Drive until the person chooses Back Up Again or Keep Deleted.
    /// It uses no attempt. A photo that left the library ends without a row change.
    private func parkForDeletionChoice(_ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState) {
        if sourceWasRemoved(entry) {
            endActiveExecution(key: Self.key(entry), publish: false)
            return
        }
        persist(
            entry, from: oldState, to: .failedPermanent, attempts: entry.attempts,
            lastError: BackupIssueRecord(
                kind: .deletedElsewhere, detail: L10n.string("backup.issue_deleted_elsewhere")
            ).persistedValue,
            updatedAt: now(), endingExecutionOf: Self.key(entry))
    }

    private func awaitDeletionCheck(
        _ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState
    ) async {
        // A runner without the deletion journal (an album sync) cannot run the check, and a retry asks the same
        // question again. The photo ends at once; the person's choice lives in the photo backup, and the next sync
        // reads it (#1734).
        guard let journal = editReplacement?.journal else {
            parkForDeletionChoice(entry, from: oldState)
            return
        }
        do {
            let started = journal.entry(for: entry.source).deletionCheckStartedAt
            let elapsed = started.map { max(0, now().timeIntervalSince($0)) } ?? 0
            // A persisted timestamp proves a prior completed check, even when manual retry cleared last_error.
            if started != nil, elapsed >= 600 {
                parkForDeletionChoice(entry, from: oldState)
                return
            }
            try journal.startDeletionCheck(at: now(), for: entry.source)
            if !deletionStateInvalidated {
                deletionStateInvalidated = true
                await identityResolver.invalidateCachedRemoteState()
            }
            let delay = started == nil ? 120 : max(60, 600 - elapsed)
            let eligibleAt = now().addingTimeInterval(delay)
            deferSource(
                entry, from: oldState, until: eligibleAt,
                issue: BackupIssueRecord(
                    kind: .unknown, detail: L10n.string("backup.issue_deletion_check"), nextAttemptAt: eligibleAt))
        } catch {
            retryOrPark(entry, from: oldState, error: error)
        }
    }

    /// Proton refused the photo that the person chose to back up again, because a file of the same name exists (#1648).
    /// The refused upload created nothing. The row returns to the person's question without an attempt and without an
    /// automatic retry: Keep deleted and Back up again stay available, and each Back up again tries once. False when
    /// no such choice covers this revision; the error then takes the normal path.
    private func returnedToDeletionQuestion(
        _ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState
    ) -> Bool {
        guard entry.source.kind == .photoLibraryAsset, entry.source.resource == .primary,
            let journal = editReplacement?.journal,
            journal.entry(for: entry.source).backUpAgainRevision == entry.revision
        else { return false }
        let saved = persist(
            entry, from: oldState, to: .failedPermanent, attempts: entry.attempts,
            lastError: BackupIssueRecord(
                kind: .deletedElsewhere, detail: L10n.string("backup.issue_deleted_elsewhere")
            ).persistedValue,
            updatedAt: now())
        // The choice covered this one try. A failed clear leaves a choice for a row that only the person reopens.
        if saved { try? journal.clearDeletionChoice(for: entry.source) }
        return true
    }

    private func primaryWasDeletedAfterUpload(_ descriptor: UploadResourceDescriptor) async throws -> Bool {
        guard let decision = try await identityResolver.revalidateKnownRemote(descriptor) else { return false }
        switch decision {
        case .skip(.trashedDuplicate, _), .skip(.deletedRemotely, _):
            return true
        case .upload, .uploadReplacingDraft, .uploadMissingSecondaries, .awaitDeletionCheck,
            .skip(.activeDuplicate, _), .skip(.knownFromManifest, _),
            .skip(.draftExists, _), .skip(.inconsistentRemoteState, _):
            return false
        }
    }

    /// Each secondary goes through the same pipeline (manifest fast path skips ones already
    /// uploaded by a previous attempt) and uploads with `mainPhotoUID` referencing the primary.
    private func settleSecondaries(
        _ secondaries: [BackupSecondaryResource],
        primaryUID: PhotoUID,
        requiresRelatedMatch: Bool,
        entry: UploadBackupSyncQueueEntry,
        entryKey: String,
        uploadedRevision: UploadBackupRevision,
        workIntent: LibraryWorkIntent
    ) async -> SecondaryOutcome {
        var remaining = secondaries.count
        var completedSecondaries = 0
        var lastError: (any Error)?
        let totalResourceCount = 1 + secondaries.count
        for secondary in secondaries {
            if stopRequested { return .cancelled }
            let queueReadFailure = QueueReadFailure()
            do {
                let outcome: SecondaryScopedOutcome = try await identityResolver.withUploadDecision(
                    secondary.descriptor.withWorkIntent(workIntent).withBackupRevision(uploadedRevision).relatedTo(
                        mainRemoteLinkID: primaryUID.nodeID, requiresRelatedMatch: requiresRelatedMatch),
                    onRemoteCommit: { [queue, now] identity, receipt in
                        let reconciliation = UploadRemoteCommitReconciliation(
                            source: secondary.descriptor.source,
                            identity: identity,
                            receipt: receipt,
                            descriptor: UploadResourceDescriptorSnapshot(secondary.descriptor),
                            queueBinding: UploadRemoteCommitQueueBinding(
                                source: entry.source,
                                revision: entry.revision,
                                uploadedRevision: uploadedRevision
                            )
                        )
                        guard
                            queue.markNeedsRemoteReconciliation(
                                source: entry.source,
                                revision: entry.revision,
                                reconciliation: reconciliation,
                                lastError: "Remote secondary is awaiting local reconciliation.",
                                updatedAt: now()
                            )
                        else {
                            // The row is gone, for example after a deletion or an exclusion.
                            switch try queueReadFailure.read({
                                try queue.decisionEntry(for: entry.source, revision: entry.revision)
                            }) {
                            case .absent: throw CancellationError()
                            case .unknown: throw SQLiteStoreUnknownReadError()
                            case .found: break
                            }
                            throw UploadError.internalFailure(.secondaryReconciliationNotSaved)
                        }
                    },
                    operation: { [weak self] result in
                        guard let self else { throw CancellationError() }
                        if await self.stopWasRequested() { throw CancellationError() }
                        switch result.decision {
                        case .skip(.activeDuplicate, _), .skip(.knownFromManifest, _):
                            return .noUpload(.settled)
                        case .skip(.trashedDuplicate, _), .skip(.deletedRemotely, _):
                            // The user deleted this one photo of the series. The deletion removes that member
                            // only; the main photo and the other members still form the series.
                            return .noUpload(
                                secondary.descriptor.source.resource.isBurstMember ? .settled : .skippedRemoteDeletion)
                        case .skip(.draftExists, _):
                            return .noUpload(.blockedByDraft)
                        case .skip(.inconsistentRemoteState, _), .uploadMissingSecondaries, .awaitDeletionCheck:
                            return .noUpload(.inconsistent)
                        case .upload, .uploadReplacingDraft:
                            let uploadDescriptor = try await self.uploadDescriptor(
                                for: secondary, checked: result, workIntent: workIntent,
                                preparationProgress: { await self.preparationHandler(for: entryKey) })
                            let uid = try await self.performSecondaryUpload(
                                secondary,
                                descriptor: uploadDescriptor,
                                identity: result.identity,
                                replacingDraft: result.decision == .uploadReplacingDraft,
                                primaryUID: primaryUID,
                                entry: entry,
                                completedSecondaries: completedSecondaries,
                                totalResourceCount: totalResourceCount
                            )
                            return .remoteCommitted(
                                .settled,
                                receipt: UploadRemoteCommitReceipt(uid)
                            )
                        }
                    }
                )
                switch outcome {
                case .settled:
                    switch try queue.decisionEntry(for: entry.source, revision: entry.revision) {
                    case .unknown:
                        stopRequested = true
                        return .storeUnavailable
                    case .found(let row) where row.state == .needsRemoteReconciliation:
                        guard
                            queue.updateState(
                                source: entry.source,
                                revision: entry.revision,
                                state: .uploading,
                                attempts: nil,
                                lastError: nil,
                                updatedAt: now()
                            )
                        else {
                            stopRequested = true
                            return .cancelled
                        }
                    case .found, .absent:
                        break
                    }
                    remaining -= 1
                    completedSecondaries += 1
                case .blockedByDraft:
                    return .blockedByDraft
                case .skippedRemoteDeletion:
                    return .skippedRemoteDeletion
                case .inconsistent:
                    return .failed(
                        remaining: remaining,
                        error: UploadError.internalFailure(.remoteInconsistent)
                    )
                }
            } catch is SQLiteStoreUnknownReadError {
                stopRequested = true
                return .storeUnavailable
            } catch let settlement as UploadRemoteCommitSettlementError {
                if let cancellation = settlement.cancellation { _ = recordCancellation(cancellation, for: entry) }
                if settlement.reconciliationPersisted {
                    parkPersistedRemoteCommit(entry, from: .uploading, message: settlement.settlementMessage)
                    return .reconciliationPending
                }
                if queueReadFailure.occurred {
                    stopRequested = true
                    return .storeUnavailable
                }
                if settlement.cancellation == nil || !sourceWasRemoved(entry) { stopRequested = true }
                return .cancelled
            } catch is BackupWorkDeferredError, is BackupGraceVideoDeferred {
                return .cancelled
            } catch {
                if recordCancellation(error, for: entry) || stopRequested || failedWhileWaitingForWiFi() {
                    return .cancelled
                }
                if UploadError.isCancellation(error) { return .failed(remaining: remaining, error: error) }
                // A secondary whose Photos request stalled held the heavy-work permit until its bound, so the row
                // takes the stall wait even when a later secondary fails another way (#1674). The main photo may
                // already be in Proton, so a name conflict of a related file never returns the photo to the question
                // of a deleted photo (#1648); it stays the backend error that it was.
                if lastError.map(Self.isStalledSourceRequest) != true {
                    lastError = (error as? UploadRemoteNameConflictError)?.backendError ?? error
                }
            }
        }
        return remaining == 0
            ? .allSettled
            : .failed(
                remaining: remaining,
                error: lastError ?? UploadError.internalFailure(.remoteInconsistent)
            )
    }

    /// Proton tags of a compound's main photo at creation time. A series needs tag 7.
    /// Live Photos do NOT carry tag 3 at creation; the tag is added only after both parts settle.
    static func primaryTags(for secondaries: [BackupSecondaryResource]) -> [Int] {
        var tags: [Int] = []
        if secondaries.contains(where: { $0.descriptor.source.resource.isBurstMember }) {
            tags.append(PhotoTag.bursts.rawValue)
        }
        return tags
    }

    static func secondaryTags(for resource: UploadSourceIdentity.Resource) -> [Int] {
        if resource.isBurstMember { return [PhotoTag.bursts.rawValue] }
        return []
    }

    private enum SecondaryScopedOutcome: Sendable {
        case settled
        case blockedByDraft
        case skippedRemoteDeletion
        case inconsistent
    }

    private func performSecondaryUpload(
        _ secondary: BackupSecondaryResource,
        descriptor: UploadResourceDescriptor,
        identity: UploadIdentity,
        replacingDraft: Bool,
        primaryUID: PhotoUID,
        entry: UploadBackupSyncQueueEntry,
        completedSecondaries: Int,
        totalResourceCount: Int
    ) async throws -> PhotoUID {
        guard try await admitsTransfer(for: descriptor.source) else { throw CancellationError() }
        let network = try transferNetwork()
        let token = UUID()
        let tokenKey = "\(Self.key(entry))#\(descriptor.source.resource.rawValue)"
        inFlightTokens[tokenKey] = token
        defer { inFlightTokens[tokenKey] = nil }
        var request = PhotoUploadRequest(
            queueItemID: UUID(),
            cancellationToken: token,
            fileURL: descriptor.fileURL,
            name: descriptor.filename,
            mediaType: secondary.mediaType,
            fileSize: descriptor.fileSize,
            captureTime: secondary.descriptor.modificationDate,
            modificationDate: descriptor.modificationDate,
            tags: Self.secondaryTags(for: descriptor.source.resource),
            additionalMetadata: PhotoUploadMetadataEncoder.fillingCameraDevice(
                in: secondary.additionalMetadata, mediaType: secondary.mediaType, fileURL: descriptor.fileURL),
            mainPhotoUID: primaryUID
        )
        .applying(identity: identity)
        .replacingExistingDraft(replacingDraft)
        request.allowsExpensiveNetwork = network.usesMobileData
        return try await uploadWithWatchdog(
            source: descriptor.source,
            request,
            for: entry,
            itemBaseFraction: Double(1 + completedSecondaries) / Double(totalResourceCount),
            itemFractionWeight: 1 / Double(totalResourceCount)
        )
    }

    // MARK: - Transitions (persist first, then adjust the in-memory mirror)

    private func transition(
        _ entry: UploadBackupSyncQueueEntry,
        from oldState: UploadBackupSyncQueueState,
        to newState: UploadBackupSyncQueueState
    ) -> UploadBackupSyncQueueState? {
        guard !sourceWasRemoved(entry) else { return nil }
        guard
            persist(
                entry, from: oldState, to: newState, attempts: nil, lastError: nil,
                updatedAt: now())
        else { return nil }
        return newState
    }

    /// The person deleted the photo in Proton. It stays out of the backup until they restore it.
    private func finishSkippedRemoteDeletion(
        _ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState,
        resolved: BackupResolvedResource?
    ) async {
        do {
            if let resolved { _ = try await preflight.invalidateProof(resolved.candidate.snapshot) }
        } catch {
            retryOrPark(entry, from: oldState, error: error)
            return
        }
        finish(
            entry, from: oldState, as: .skippedRemoteDeletion,
            message: L10n.string("backup.state_skipped_remote_deletion"), resolved: resolved)
    }

    private func finish(
        _ entry: UploadBackupSyncQueueEntry,
        from oldState: UploadBackupSyncQueueState,
        as terminal: UploadBackupSyncQueueState,
        message: String?,
        resolved: BackupResolvedResource?
    ) {
        guard !sourceWasRemoved(entry) else { return }
        clearRemoteIndexExecutionFraction()
        endActiveExecution(key: Self.key(entry), publish: false)
        let persistedMessage: String? =
            switch terminal {
            case .sourceMissing:
                message.map { BackupIssueRecord(kind: .sourceMissing, detail: $0).persistedValue }
            case .skippedRemoteDeletion:
                message.map { BackupIssueRecord(kind: .remoteDeletion, detail: $0).persistedValue }
            default:
                message
            }
        let backedUp = terminal.isBackedUp
        if backedUp, entry.source.kind == .photoLibraryAsset, entry.source.resource == .primary,
            let journal = editReplacement?.journal
        {
            // The photo is in Proton Drive, so a choice about its deletion no longer applies. A consent that a failed
            // write leaves behind covers only its own revision, which is backed up now: it cannot upload a later one.
            try? journal.clearDeletionChoice(for: entry.source)
        }
        guard
            queue.updateState(
                source: entry.source, revision: entry.revision,
                state: terminal, attempts: nil, lastError: persistedMessage, updatedAt: now()
            )
        else {
            stopRequested = true
            return
        }
        // A settled item means the connection is working again; ease the network backoff one step so
        // concurrency ramps back toward the policy limit (gentle recovery, not an all-at-once jump).
        if terminal.isTerminalSuccess, networkErrorStreak > 0 {
            networkErrorStreak -= 1
        }
        if backedUp {
            // The resolved revision can be newer than the queued one when the photo changed meanwhile; every row up
            // to it that ended without a backup is obsolete, and the drifted row below is written fresh.
            let resolvedRevision =
                resolved.map { max($0.candidate.snapshot.revision, entry.revision) } ?? entry.revision
            guard
                queue.removeUnsavedEarlierRevisions(
                    of: entry.source, through: resolvedRevision, except: entry.revision)
            else {
                stopRequested = true
                return
            }
        }
        adjustProgress(from: oldState, to: terminal)
        if let resolved { closeDriftedRevisionRow(entry, resolved: resolved, as: terminal) }
        emitProgress()
    }

    /// When the file changed between scan and processing, the current revision was handled, not
    /// the scanned one. Record a row for the resolved revision too, so the next scan's direct
    /// preflight hit lines up with a queue row and totals stay truthful.
    private func closeDriftedRevisionRow(
        _ entry: UploadBackupSyncQueueEntry,
        resolved: BackupResolvedResource,
        as terminal: UploadBackupSyncQueueState
    ) {
        let snapshot = resolved.candidate.snapshot
        guard snapshot.revision != entry.revision else { return }
        guard
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: snapshot.source,
                    revision: snapshot.revision,
                    originalFilename: resolved.candidate.originalFilename,
                    byteCount: resolved.candidate.byteCount,
                    state: terminal,
                    attempts: 0,
                    lastError: nil,
                    updatedAt: now()
                ))
        else {
            stopRequested = true
            return
        }
        adjustProgress(from: nil, to: terminal)
    }

    /// Parks `entry` behind a remote draft with backoff; never a success state. A foreign or ownerless draft that
    /// outlives the ordinary retry budget becomes an honest, dismissible permanent failure instead of rechecking
    /// forever. `endsExecutionOnPermanentPark` keeps each caller's order of events for the permanent park.
    private func parkBehindDraft(
        _ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState, key: String,
        endsExecutionOnPermanentPark: Bool
    ) {
        // The draft wait counts its own rounds: a row whose last record is a counted failure for another reason, for
        // example a failed row that runs again with one attempt left (#1715), starts the draft count again. A wait that
        // spends no attempt in between (network, Proton, storage) keeps the count.
        let restartsDraftCount = BackupIssueRecord.decode(entry.lastError)?.spentAnAttempt ?? false
        let attempts = (restartsDraftCount ? 0 : entry.attempts) + 1
        if configuration.retry.shouldPark(attempts: attempts) {
            persist(
                entry, from: oldState, to: .failedPermanent, attempts: attempts,
                lastError: BackupIssueRecord(
                    kind: .remoteDraftStale, detail: L10n.string("backup.issue_remote_draft_stale")
                ).persistedValue,
                updatedAt: now(), endingExecutionOf: endsExecutionOnPermanentPark ? key : nil)
            return
        }
        let nextAttemptAt = now().addingTimeInterval(max(60, configuration.retry.delay(afterAttempts: attempts)))
        persist(
            entry, from: oldState, to: .blockedByDraft, attempts: attempts,
            lastError: BackupIssueRecord(
                kind: .remoteDraft, detail: L10n.string("upload.error_remote_draft"), nextAttemptAt: nextAttemptAt
            ).persistedValue,
            updatedAt: nextAttemptAt, endingExecutionOf: key)
    }

    /// Persists the new state of `entry` before anything else: a failed write stops the drain and returns false. After
    /// the write it ends the active execution of `key` when one is given, then mirrors and reports the change.
    @discardableResult
    private func persist(
        _ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState,
        to newState: UploadBackupSyncQueueState, attempts: Int?, lastError: String?, updatedAt: Date,
        endingExecutionOf key: String? = nil
    ) -> Bool {
        guard
            queue.updateState(
                source: entry.source, revision: entry.revision, state: newState, attempts: attempts,
                lastError: Self.carryingRemoteCopyWait(of: entry, into: lastError, state: newState),
                updatedAt: updatedAt)
        else {
            stopRequested = true
            return false
        }
        if let key { endActiveExecution(key: key, publish: false) }
        adjustProgress(from: oldState, to: newState)
        emitProgress()
        return true
    }

    /// A row that waits for a copy at Proton that is not final yet keeps that wait's start and count while another
    /// error, such as a lost connection or an original that Photos cannot hand out yet, lands between two checks, so
    /// the row still parks after a week (#1627). Only a record that this method stores for a row that stays runnable
    /// carries it; any other state ends it. Two rare writes start the week again: the deferral of a pending row that
    /// this build cannot read, which stores no record, and the recheck of a dismissed row, which stores its own.
    private static func carryingRemoteCopyWait(
        of entry: UploadBackupSyncQueueEntry, into lastError: String?, state: UploadBackupSyncQueueState
    ) -> String? {
        guard state == .discovered, let lastError, lastError.hasPrefix(BackupIssueRecord.storagePrefix),
            let wait = BackupIssueRecord.decode(entry.lastError)?.remoteCopyWait,
            var record = BackupIssueRecord.decode(lastError), record.remoteCopyWait == nil
        else { return lastError }
        record.remoteCopyWait = wait
        return record.persistedValue
    }

    /// Defers a source with unfinished resources without spending its failure budget or claiming backup success.
    private func deferSource(
        _ entry: UploadBackupSyncQueueEntry,
        from oldState: UploadBackupSyncQueueState,
        until eligibleAt: Date,
        issue: BackupIssueRecord? = nil
    ) {
        endActiveExecution(key: Self.key(entry), publish: false)
        if sourceWasRemoved(entry) { return }
        persist(
            entry, from: oldState, to: .discovered, attempts: entry.attempts, lastError: issue?.persistedValue,
            updatedAt: max(eligibleAt, now()))
    }

    /// A row whose last Photos request stalled, skipped because this pass already took one while other photos wait. It
    /// waits its stall wait again with the same count, so it is not runnable at once and other photos take the slots.
    private func waitBehindOtherPhotos(_ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState) {
        guard var issue = BackupIssueRecord.decode(entry.lastError) else {
            revert(entry, from: oldState)
            return
        }
        let eligibleAt = now().addingTimeInterval(
            stalledSourceRequestWait(afterAttempts: max(1, issue.automaticRetryAttempt)))
        issue.nextAttemptAt = eligibleAt
        deferSource(entry, from: oldState, until: eligibleAt, issue: issue)
    }

    /// A PhotoKit identity pass streams every resource. Metadata or a partial compound is insufficient.
    private static func provesReturnedSource(
        _ resolved: BackupResolvedResource, for entry: UploadBackupSyncQueueEntry
    ) -> Bool {
        let snapshot = resolved.candidate.snapshot
        let descriptors = [resolved.descriptor] + resolved.secondaries.map(\.descriptor)
        return snapshot.source == entry.source && snapshot.revision == entry.revision
            && resolved.descriptor.source == entry.source && descriptors.count == snapshot.resourceCount
            && Set(descriptors.map(\.source)).count == descriptors.count
            && descriptors.allSatisfy {
                $0.source.kind == entry.source.kind && $0.source.identifier == entry.source.identifier
                    && $0.precomputedSHA1Digest?.count == 20
            }
    }

    private func retainDismissedSourceRecheck(_ entry: UploadBackupSyncQueueEntry) {
        var retained = entry
        retained.state = .dismissedFailure
        retained.updatedAt = now()
        _ = transitionDismissedSourceRecheck(retained, matching: entry)
    }

    /// Returns a row whose check did not finish: a dismissed source keeps its recheck, and any other row reverts.
    private func putBack(
        _ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState, isSourceRecheck: Bool
    ) {
        if isSourceRecheck {
            preserveDismissedSourceRecheck(entry)
        } else {
            revert(entry, from: oldState)
        }
    }

    private func preserveDismissedSourceRecheck(
        _ entry: UploadBackupSyncQueueEntry, failedRead: Bool = false, readyAt: Date? = nil,
        stalledRequest: Bool = false
    ) {
        guard var issue = BackupIssueRecord.decode(entry.lastError) else {
            stopRequested = true
            return
        }
        if failedRead {
            issue = automaticRetryIssue(kind: issue.kind, detail: issue.detail, previous: issue)
            if stalledRequest {
                // A stalled Photos request held the heavy-work permit until its bound: the same wait as a row (#1674).
                issue.nextAttemptAt = now().addingTimeInterval(
                    stalledSourceRequestWait(afterAttempts: issue.automaticRetryAttempt))
            }
        } else {
            // Policy denial and cancellation owe the same check, without spending a Photos read attempt.
            let deferredUntil = now().addingTimeInterval(
                configuration.retry.delay(afterAttempts: max(1, issue.automaticRetryAttempt)))
            issue.nextAttemptAt = max(issue.nextAttemptAt ?? deferredUntil, deferredUntil)
        }
        if let readyAt {
            issue.nextAttemptAt = max(issue.nextAttemptAt ?? now(), readyAt)
        }
        var pending = entry
        pending.state = .discovered
        pending.lastError = issue.persistedValue
        pending.updatedAt = issue.nextAttemptAt ?? now()
        _ = transitionDismissedSourceRecheck(pending, matching: entry)
    }

    private func transitionDismissedSourceRecheck(
        _ replacement: UploadBackupSyncQueueEntry, matching entry: UploadBackupSyncQueueEntry
    ) -> Bool {
        guard let reason = entry.lastError,
            let changed = queue.updateDismissedSourceRecheck(
                replacement, matchingState: .checking, matchingLastError: reason)
        else {
            stopRequested = true
            return false
        }
        // Until proof succeeds the row was counted only as dismissed, even while claimed.
        refreshProgressFromQueue()
        emitProgress()
        return changed
    }

    /// A policy or source snapshot changed during preparation. Requeue without cancelling the operation.
    private struct BackupWorkDeferredError: Error {}
    private struct BackupGraceVideoDeferred: Error {}

    /// Starts a new controller pass. An ordinary window may take over the same pass without inheriting its exclusions.
    package func resetGraceVideoDeferrals() { graceVideoPass = nil }

    package func backgroundOpportunityChanged() { wakeScheduler() }

    package func videosDeferredInCurrentGrace() async -> UUID? {
        guard graceVideoPass != nil, await isInShortGrace() else { return nil }
        return graceVideoPass
    }

    private func deferVideoInGrace(_ source: UploadSourceIdentity) async -> Bool {
        guard source.kind == .photoLibraryAsset, throttleInputs().isAppInBackground,
            await isInShortGrace(), isStandaloneVideo(source)
        else { return false }
        let pass = graceVideoPass ?? UUID()
        if queue.deferGraceVideo(source, pass: pass) {
            graceVideoPass = pass
        } else {
            queueReadUnknown = true
        }
        return true
    }
    /// A background pass lets a photo whose local read failed wait behind the photos on the device (#274).
    private struct LocalReadFailureDeferral: Error {}

    private func rememberDeferredSource(_ entry: UploadBackupSyncQueueEntry) {
        deferredSources[Self.sourceKey(kind: entry.source.kind, identifier: entry.source.identifier)] = entry.source
    }

    /// Environmental waits use a separate persisted ordinal, never the item's finite failure budget.
    private func boundedDeferralIssue(detail: String, previous: BackupIssueRecord?) -> BackupIssueRecord {
        var issue = automaticRetryIssue(kind: .unknown, detail: detail, previous: previous)
        let delay = min(900, max(30, configuration.retry.delay(afterAttempts: issue.automaticRetryAttempt)))
        let due = now().addingTimeInterval(delay)
        issue.nextAttemptAt = max(previous?.nextAttemptAt ?? due, due)
        return issue
    }

    private func deferInterruptedSource(_ entry: UploadBackupSyncQueueEntry, from state: UploadBackupSyncQueueState) {
        rememberDeferredSource(entry)
        let detail = L10n.string("error.upload_cancelled")
        let previous = BackupIssueRecord.decode(entry.lastError)
        // An interruption does not end a bounded wait: the record stays, so the wait keeps its start and its reason. The
        // pause is the one of any first interruption.
        if let previous, previous.waitingSince != nil, BackupItemOutcome.tracksWaitStart(previous) {
            var kept = previous
            kept.nextAttemptAt = boundedDeferralIssue(detail: detail, previous: nil).nextAttemptAt
            deferSource(entry, from: state, until: kept.nextAttemptAt ?? now().addingTimeInterval(30), issue: kept)
            return
        }
        let issue = boundedDeferralIssue(detail: detail, previous: previous?.detail == detail ? previous : nil)
        deferSource(entry, from: state, until: issue.nextAttemptAt ?? now().addingTimeInterval(30), issue: issue)
    }

    /// An item cancellation retries only that item. Stop, task cancellation and setup cancellation end the pass.
    private func recordCancellation(_ error: any Error, for entry: UploadBackupSyncQueueEntry? = nil) -> Bool {
        guard UploadError.isCancellation(error) else { return false }
        if let entry {
            if sourceWasRemoved(entry) { return true }
            guard stopRequested || Task.isCancelled else { return false }
        }
        if runCancellationError == nil { runCancellationError = error }
        stopRequested = true
        return true
    }

    private func retryOrPark(
        _ entry: UploadBackupSyncQueueEntry,
        from oldState: UploadBackupSyncQueueState,
        error reported: Error
    ) {
        endActiveExecution(key: Self.key(entry), publish: false)
        if sourceWasRemoved(entry) { return }
        if reported is UploadRemoteNameConflictError, returnedToDeletionQuestion(entry, from: oldState) { return }
        // Outside the person's question a name conflict stays the backend error that it was before #1648.
        let error = (reported as? UploadRemoteNameConflictError)?.backendError ?? reported
        // A folder file whose read failed while its folder is gone, for example a drive unplugged during the hash,
        // proves neither a deletion nor a failure: the row waits as it was stored (#1583). The file system just
        // answered the read, so this check of the folders returns at once.
        if entry.source.kind == .fileURL, Self.isLocalReadFailure(error),
            resolver.fileClaimFilter()?.admits(path: entry.source.identifier) == false
        {
            waitForUnavailableLocation(entry, from: oldState)
            return
        }
        // Not a failure of this photo: this build cannot read its pending row. It waits without an attempt and
        // without a problem; its rows stay (#982).
        if error is PendingSourceUnreadableError {
            rememberDeferredSource(entry)
            deferSource(entry, from: oldState, until: now().addingTimeInterval(longestRegularRetryWait))
            return
        }
        if error is BackupWorkDeferredError || recordCancellation(error, for: entry) {
            revert(entry, from: oldState)
            return
        }
        if UploadError.isCancellation(error) {
            deferInterruptedSource(entry, from: oldState)
            return
        }
        if case UploadError.fileMissing = error {
            discardMissingSource(entry, from: oldState)
            return
        }
        // Not a failure: the camera still processes the photo. Uploading now would send its preliminary
        // version and then the finished one again. The row waits, without an attempt, until the end of the
        // camera's window: the platform's change notification enqueues the finished photo as a new revision
        // sooner, so no timer re-checks it before that date. Only a one-shot drain that the user waits for checks
        // again sooner. A known state keeps older builds able to read the row.
        if case UploadError.sourceNotReady(_, let until) = error {
            let recheck =
                drainMode == .waitForScheduledRetries
                ? min(until, now().addingTimeInterval(configuration.oneShotSourceRecheckInterval)) : until
            deferSource(
                entry, from: oldState, until: recheck,
                issue: BackupIssueRecord(
                    kind: .unknown, detail: BackupItemOutcome.sourceNotReadyDetail, nextAttemptAt: recheck))
            return
        }
        // Photos cannot hand out the file yet: it waits for iCloud, an offline library volume, or an interrupted read.
        // That says nothing about the Proton connection, so the network streak stays and photos on the device keep
        // their concurrency. The row waits like a network retry, without an attempt. A Photos request that made no
        // progress held the one heavy-work permit until its bound, so that row waits at least five minutes,
        // doubling, before it can hold the permit again (#1674).
        if case UploadError.sourceUnavailable(_, let stalledRequest) = error {
            let detail = BackupItemOutcome.sourceUnavailableDetail
            let attempt = min(32, Self.sourceWaits(of: entry, detail: detail) + 1)
            let delay =
                stalledRequest
                ? stalledSourceRequestWait(afterAttempts: attempt) : configuration.retry.delay(afterAttempts: attempt)
            var eligibleAt = now().addingTimeInterval(delay)
            let earlier = BackupIssueRecord.decode(entry.lastError)
            let since = BackupItemOutcome.waitStart(
                continuing: earlier, sameWait: earlier?.detail == detail, now: now())
            // A one-shot drain (an album sync) waits for the photo at most the longest regular wait in all. Then the row
            // keeps its reason and waits like a long park, so the drain ends without it; the next sync tries it (#1719).
            if drainMode == .waitForScheduledRetries, eligibleAt.timeIntervalSince(since) > longestRegularRetryWait {
                eligibleAt = now().addingTimeInterval(Self.accountStorageRecheckInterval)
            }
            deferSource(
                entry, from: oldState, until: eligibleAt,
                issue: BackupIssueRecord(
                    kind: .unknown, detail: detail, nextAttemptAt: eligibleAt, automaticRetryAttempt: attempt,
                    waitingSince: since, stalledRequest: stalledRequest ? true : nil))
            return
        }
        // Photos reports the file as missing. A short iCloud fault can report that too, so the row checks again
        // a few times, hours apart. The final check keeps a terminal missing row: removing it would let catalog
        // recovery restart the checks indefinitely. A Photos change can reopen the row through the normal upsert.
        // A check that Back Up Now starts before the planned one does not count.
        if case UploadError.sourceReportedMissing = error {
            let detail = BackupItemOutcome.sourceReportedMissingDetail
            if let previous = BackupIssueRecord.decode(entry.lastError), previous.detail == detail,
                let planned = previous.nextAttemptAt, now() < planned
            {
                deferSource(entry, from: oldState, until: planned, issue: previous)
                return
            }
            let checks = Self.sourceWaits(of: entry, detail: detail)
            guard checks < Self.reportedMissingRechecks else {
                persist(
                    entry, from: oldState, to: .sourceMissing, attempts: entry.attempts,
                    lastError: BackupIssueRecord(
                        kind: .sourceMissing, detail: detail, automaticRetryAttempt: checks
                    ).persistedValue,
                    updatedAt: now())
                return
            }
            let eligibleAt = now().addingTimeInterval(
                Self.waitingReplacementDelay(afterWaits: checks, first: Self.reportedMissingRecheckDelay))
            deferSource(
                entry, from: oldState, until: eligibleAt,
                issue: BackupIssueRecord(
                    kind: .unknown, detail: detail, nextAttemptAt: eligibleAt, automaticRetryAttempt: checks + 1))
            return
        }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription

        // Disk-space pressure is not the item's fault: it must never burn the retry budget into a
        // permanent `.failed` (that is exactly what stranded a whole library behind an unactionable
        // "needs attention"). Requeue it runnable with a short backoff, leave its attempt count
        // untouched, and let the pass-level guard end the drain if the volume stays full.
        if Self.isTransientResourcePressure(error) {
            resourcePressureStreak += 1
            let eligibleAt = now().addingTimeInterval(
                max(30, configuration.retry.delay(afterAttempts: resourcePressureStreak))
            )
            persist(
                entry, from: oldState, to: .discovered, attempts: entry.attempts,
                lastError: BackupIssueRecord(
                    kind: .deviceStorage, detail: message, nextAttemptAt: eligibleAt
                ).persistedValue,
                updatedAt: eligibleAt)
            return
        }

        // A transport-level network failure (connection reset, timeout, offline) is environmental, not
        // the item's fault: never burn its retry budget into a permanent `.failed`. Requeue runnable
        // with a short backoff, and grow a network-error streak so the drain throttles its concurrency
        // down; many parallel requests are exactly what provokes NSURLErrorNetworkConnectionLost on a
        // marginal link; then ramps back up as calls start succeeding again.
        if Self.isTransientNetwork(error) {
            networkErrorStreak = min(Self.maxNetworkBackoff, networkErrorStreak + 1)
            let issue = automaticRetryIssue(
                kind: .network,
                detail: message,
                previous: BackupIssueRecord.decode(entry.lastError)
            )
            persist(
                entry, from: oldState, to: .discovered, attempts: entry.attempts, lastError: issue.persistedValue,
                updatedAt: issue.nextAttemptAt ?? now())
            return
        }

        // A full Proton account is not the item's fault either. The item waits without burning its attempts; the
        // check is cheap, but reaching it may download the original from iCloud again, so it recurs only rarely.
        // Freeing space or a larger plan and Back Up Now take it up at once.
        if case UploadError.accountStorageFull = error {
            let eligibleAt = now().addingTimeInterval(Self.accountStorageRecheckInterval)
            persist(
                entry, from: oldState, to: .discovered, attempts: entry.attempts,
                lastError: BackupIssueRecord(
                    kind: .accountStorage, detail: message, nextAttemptAt: eligibleAt
                ).persistedValue,
                updatedAt: eligibleAt)
            return
        }

        // Rate limits and temporary Proton service failures are environmental, just like a lost
        // connection. Keep the item runnable indefinitely with bounded backoff; a healthy photo must
        // never become a permanent failure merely because the service stayed unavailable longer than
        // the ordinary per-item retry budget.
        if case UploadError.retryableBackend = error {
            let issue = automaticRetryIssue(
                kind: .remoteService,
                detail: message,
                previous: BackupIssueRecord.decode(entry.lastError)
            )
            persist(
                entry, from: oldState, to: .discovered, attempts: entry.attempts, lastError: issue.persistedValue,
                updatedAt: issue.nextAttemptAt ?? now())
            return
        }

        // The server holds this name and content behind a link that a completed state read shows as not final yet,
        // typically another device's unfinished upload (#1609). A library pass waits for it without an attempt: the
        // wait doubles from the retry cap up to six hours, spread by the jitter so that rows which started together
        // do not recheck together, because each recheck reads the whole original again. The wait keeps its start and
        // count across other errors between two checks. After a week of waiting the row parks: the record keeps the
        // start of the wait and the time of this check, so a recheck by Back Up Now parks it again at once instead of
        // starting another week, and the status no longer waits for it (#1712, #1732). A one-shot drain that the person
        // waits for (an album or a folder backup) takes the finite attempts instead and ends (#1627).
        var parksNow = false
        var endedRemoteCopyWait: BackupIssueRecord.RemoteCopyWait?
        if case UploadError.internalFailure(.remoteCopyNotFinal) = error, drainMode == .eligibleOnly {
            let earlier = BackupIssueRecord.decode(entry.lastError)
            // A row that the build before this field counted keeps that count while its record shows this wait.
            let counted = earlier.flatMap { record in
                record.detail == message && record.automaticRetryAttempt > 0
                    ? BackupIssueRecord.RemoteCopyWait(
                        since: record.waitingSince ?? now(), waits: record.automaticRetryAttempt)
                    : nil
            }
            let wait = earlier?.remoteCopyWait ?? counted
            let waits = wait?.waits ?? 0
            let since = wait?.since ?? now()
            if now().timeIntervalSince(since) < BackupItemOutcome.longWaitThreshold {
                let delay = Self.waitingReplacementDelay(afterWaits: waits, first: configuration.retry.maxDelay)
                let eligibleAt = now().addingTimeInterval(delay * (1 - min(1, max(0, remoteCopyWaitJitter())) / 2))
                let ordinal = min(32, waits + 1)
                persist(
                    entry, from: oldState, to: .discovered, attempts: entry.attempts,
                    lastError: BackupIssueRecord(
                        kind: .remoteService, detail: message, nextAttemptAt: eligibleAt,
                        automaticRetryAttempt: ordinal, waitingSince: since,
                        remoteCopyWait: .init(since: since, waits: ordinal)
                    ).persistedValue,
                    updatedAt: eligibleAt)
                return
            }
            parksNow = true
            endedRemoteCopyWait = .init(since: since, waits: waits, checkedAt: now())
        }

        let attempts = entry.attempts + 1
        let issue = Self.issueKind(for: error)
        // Proven refusals continue the rounds even when their HTTP status changes; another item failure resets them.
        let earlierRefusal: BackupServiceRejection? =
            if case UploadError.serviceRejected = error {
                BackupIssueRecord.decode(entry.lastError)?.serviceRejection
            } else {
                nil
            }
        if parksNow || configuration.retry.shouldPark(attempts: attempts) {
            var record = BackupIssueRecord(kind: issue, detail: message)
            if let endedRemoteCopyWait {
                record.remoteCopyWait = endedRemoteCopyWait
                record.remoteCopyUnavailable = true
            } else {
                // Another error during the recheck of an unfinished copy keeps the start of its wait, so the next
                // recheck does not start another week (#1712).
                record.remoteCopyWait = BackupIssueRecord.decode(entry.lastError)?.remoteCopyWait
            }
            var parked = UploadBackupSyncQueueState.failed
            if case UploadError.serviceRejected = error {
                let refusal = BackupServiceRejection.afterPark(earlierRefusal, at: now())
                record.serviceRejection = refusal
                // A stopped photo is final: no re-queue picks it up again, and a new revision is a new row.
                if refusal.stopsRetrying { parked = .failedPermanent }
            }
            guard
                queue.updateState(
                    source: entry.source, revision: entry.revision,
                    state: parked,
                    attempts: attempts,
                    lastError: record.persistedValue,
                    updatedAt: now()
                )
            else {
                stopRequested = true
                return
            }
            clearRemoteIndexExecutionFraction()
            adjustProgress(from: oldState, to: parked)
            emitProgress()
        } else {
            let eligibleAt = now().addingTimeInterval(configuration.retry.delay(afterAttempts: attempts))
            persist(
                entry, from: oldState, to: .discovered, attempts: attempts,
                lastError: BackupIssueRecord(
                    kind: issue, detail: message, nextAttemptAt: eligibleAt, serviceRejection: earlierRefusal
                ).persistedValue,
                updatedAt: eligibleAt)
        }
    }

    /// A read of a local file failed: the file system answered for it, so the caller checks the folder. A Cocoa error
    /// counts in full, also `NSUserCancelledError`, for example of a cloud file whose download stopped: it is no
    /// cancellation of the pass (`UploadError.isCancellation`), so it takes the usual retry while its folder is there.
    static func isLocalReadFailure(_ error: any Error) -> Bool {
        if case UploadError.fileMissing = error { return true }
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain || error.domain == NSPOSIXErrorDomain
    }

    /// A file whose folder went away after its claim, for example a drive that was unplugged during the pass, waits for
    /// a later pass exactly as it was stored: same state, record, attempts, date and receipt. It spends no attempt, shows
    /// no new problem and enters no support trail. The claim filter keeps its later claims away while the folder is
    /// gone; the pass also does not read it again, should the filter and the read ever disagree (#1583).
    private func waitForUnavailableLocation(
        _ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState
    ) {
        rememberDeferredSource(entry)
        restoreUnstartedClaim(entry, from: oldState)
    }

    /// Returns a claim at its expected state without discarding its earlier retry or receipt evidence.
    private func restoreUnstartedClaim(_ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState) {
        endActiveExecution(key: Self.key(entry), publish: false)
        if sourceWasRemoved(entry) { return }
        guard let restored = queue.restoreClaimed(entry, whileIn: oldState) else {
            stopRequested = true
            return
        }
        guard restored else { return }
        if !entry.isDismissedSourceRecheck { adjustProgress(from: oldState, to: entry.state) }
        emitProgress()
    }

    /// Stop/cancel path: put the row back where the next pass picks it up, without burning an
    /// attempt (stopping the app is not a failure of the item).
    private func revert(_ entry: UploadBackupSyncQueueEntry, from oldState: UploadBackupSyncQueueState) {
        endActiveExecution(key: Self.key(entry), publish: false)
        if sourceWasRemoved(entry) { return }
        let runnable: UploadBackupSyncQueueState =
            (oldState == .uploading || oldState == .finalizing)
            ? .queuedForUpload
            : .discovered
        persist(
            entry, from: oldState, to: runnable, attempts: nil, lastError: entry.lastError,
            updatedAt: now())
    }

    private func discardMissingSource(
        _ entry: UploadBackupSyncQueueEntry,
        from oldState: UploadBackupSyncQueueState,
        sourceIsUnavailable: Bool = false
    ) {
        endActiveExecution(key: Self.key(entry), publish: false)
        // Only a source that the library no longer lists leaves the catalog, before its row goes, so missing-source
        // recovery does not queue it again on every pass. A file that is gone keeps the earlier recovery. A failed
        // write keeps the earlier behavior too.
        if sourceIsUnavailable { _ = markSourceUnavailable?(entry.source) }
        guard queue.removeMissingSource(source: entry.source, revision: entry.revision) else {
            // Only a row that is certainly gone lets the pass go on; a row that is still there or cannot be read stops it.
            do {
                switch try queue.decisionEntry(for: entry.source, revision: entry.revision) {
                case .absent: break
                case .found, .unknown: stopRequested = true
                }
            } catch {
                stopRequested = true
            }
            return
        }
        addToProgress(oldState, sign: -1)
        progress.total = max(0, progress.total - 1)
        emitProgress()
    }

    private func sourceWasRemoved(_ entry: UploadBackupSyncQueueEntry) -> Bool {
        sourceWasRemoved(entry.source)
    }

    private func sourceWasRemoved(_ source: UploadSourceIdentity) -> Bool {
        removedSources.contains(Self.sourceKey(kind: source.kind, identifier: source.identifier))
    }

    private func currentState(
        of entry: UploadBackupSyncQueueEntry, fallback: UploadBackupSyncQueueState
    ) -> UploadBackupSyncQueueState? {
        do {
            switch try queue.decisionEntry(for: entry.source, revision: entry.revision) {
            case .found(let row): return row.state
            case .absent: return fallback
            case .unknown:
                stopRequested = true
                return nil
            }
        } catch {
            stopRequested = true
            return nil
        }
    }

    private func refreshProgressFromQueue() {
        guard let summary = queue.summary() else { return }
        let previous = progress
        progress = BackupSyncProgress(
            summary: summary,
            currentItemName: previous.currentItemName,
            isRunning: previous.isRunning
        )
        progress.isPausedByPolicy = previous.isPausedByPolicy
        progress.isWaitingForWiFi = previous.isWaitingForWiFi
        progress.remoteIndexPreparation = previous.remoteIndexPreparation
        progress.remoteIndexPreparationFailed = previous.remoteIndexPreparationFailed
        progress.remoteIndexPreparationIssue = previous.remoteIndexPreparationIssue
        progress.remoteContentIndexHealth = previous.remoteContentIndexHealth
        progress.activeTransfer = previous.activeTransfer
        progress.activeExecutionItemEquivalents = previous.activeExecutionItemEquivalents
        progress.outstanding = previous.outstanding
    }

    // MARK: - Progress mirror

    /// Mirrors one persisted row move onto the in-memory snapshot. The runner is the queue's
    /// only writer during a pass, so incremental mirroring stays exact; the final snapshot is
    /// re-read from the store regardless. `oldState == nil` means a row was created.
    private func adjustProgress(from oldState: UploadBackupSyncQueueState?, to newState: UploadBackupSyncQueueState) {
        addToProgress(newState, sign: 1)
        if let oldState {
            addToProgress(oldState, sign: -1)
        } else {
            progress.total += 1
        }
    }

    private func addToProgress(_ state: UploadBackupSyncQueueState, sign: Int) {
        switch state {
        case .discovered:
            progress.waiting += sign
        case .queuedForUpload:
            progress.waiting += sign
            progress.uploadQueued += sign
        case .needsRemoteReconciliation:
            progress.waiting += sign
        case .checking, .hashing, .duplicateChecking:
            progress.checking += sign
        case .uploading, .finalizing:
            progress.uploading += sign
        case .alreadyBackedUp:
            progress.alreadyBackedUp += sign
        case .completed:
            progress.uploaded += sign
        case .skippedRemoteDeletion:
            progress.skippedRemoteDeletions += sign
        case .sourceMissing:
            progress.sourceMissing += sign
        case .blockedByDraft:
            progress.blocked += sign
        case .failed:
            progress.failed += sign
        case .failedPermanent:
            progress.failed += sign
        case .dismissedFailure:
            progress.dismissedFailures += sign
        case .paused:
            progress.paused += sign
        }
    }

    private func emitProgress() {
        // Every rebuild of `progress` starts from a summary; the counter is stamped here, at the one exit.
        progress.transferredByteCount = transferredByteCount
        onProgress?(progress)
    }

    /// Errors that reflect a temporary lack of disk space rather than a bad item. These are
    /// retried indefinitely (with backoff) and never parked as `.failed`.
    private static func isTransientResourcePressure(_ error: Error) -> Bool {
        switch error as? BackupTempFileStore.BackupTempFileError {
        case .diskBudgetExceeded, .needsFreeSpace: true
        case nil: false
        }
    }

    /// How long an item that did not fit into the Proton account waits before the next automatic check.
    static let accountStorageRecheckInterval: TimeInterval = 6 * 3600

    /// The first wait of a row whose Photos request made no progress within its bound (#1674). That request held the
    /// one heavy-work permit for the whole bound while every other photo waited, so the row must not take the permit
    /// again after the regular one-second backoff: five minutes keeps the permit share of one stalled photo at about
    /// one sixth (a 60-second bound plus one 5-second poll per 365 seconds), and the doubling waits lower it further.
    static let stalledSourceRequestWaitFloor: TimeInterval = 300

    /// The wait after the `attempts`-th Photos wait of a row whose last request stalled: the floor, doubled for each
    /// earlier wait of the same kind, and never below the regular backoff. It stays inside `longestRegularRetryWait`, so
    /// a drain that waits for its retries also waits for this one.
    private func stalledSourceRequestWait(afterAttempts attempts: Int) -> TimeInterval {
        let exponent = Double(min(max(1, attempts), 32) - 1)
        let floor = Self.stalledSourceRequestWaitFloor * pow(2, exponent)
        return min(longestRegularRetryWait, max(floor, configuration.retry.delay(afterAttempts: attempts)))
    }

    /// How often a photo that Photos reports as missing is checked again before it counts as gone, and the first wait.
    /// The waits double: one, two, and four hours.
    static let reportedMissingRechecks = 3
    static let reportedMissingRecheckDelay: TimeInterval = 3600

    /// True when the row used its checks of a file that Photos reports missing and its planned last check is due. A
    /// check that Back Up Now starts earlier does not count.
    static func usedReportedMissingChecks(_ entry: UploadBackupSyncQueueEntry, now: Date) -> Bool {
        guard sourceWaits(of: entry, detail: BackupItemOutcome.sourceReportedMissingDetail) >= reportedMissingRechecks
        else { return false }
        guard let planned = BackupIssueRecord.decode(entry.lastError)?.nextAttemptAt else { return true }
        return now >= planned
    }

    /// The note of a photo that backed up without the Live Photo video that Photos still reports missing. It is the
    /// record of a photo that Photos reports missing after its checks, so diagnostics read it as that reason.
    static let missingPairedVideoNote = BackupIssueRecord(
        kind: .sourceMissing, detail: BackupItemOutcome.sourceReportedMissingDetail,
        automaticRetryAttempt: reportedMissingRechecks
    ).persistedValue

    /// The waits for Photos that a row already spent (`backup.issue_source_unavailable`). A photo library resolver
    /// lengthens the no-progress bound of its networked requests with them (#1674). The check of a dismissed photo keeps
    /// its own reason and counts its failed reads in that record, so those count instead.
    public static func photosWaits(of entry: UploadBackupSyncQueueEntry) -> Int {
        if entry.isDismissedSourceRecheck {
            return BackupIssueRecord.decode(entry.lastError)?.automaticRetryAttempt ?? 0
        }
        return sourceWaits(of: entry, detail: BackupItemOutcome.sourceUnavailableDetail)
    }

    /// True for a row whose last wait for Photos came from a request that made no progress within its bound (#1674).
    static func lastPhotosWaitStalled(_ entry: UploadBackupSyncQueueEntry) -> Bool {
        guard let record = BackupIssueRecord.decode(entry.lastError) else { return false }
        return record.detail == BackupItemOutcome.sourceUnavailableDetail && record.stalledRequest == true
    }

    /// Whether another photo of this pass runs, or another row is runnable now that this pass may claim, besides
    /// `source`. Rows that the pass set aside and folder files that the round may not claim do not count. A read that
    /// fails counts as waiting, so the limit holds.
    private func otherWorkWaits(besides source: UploadSourceIdentity) async -> Bool {
        let deferredVideos = await videosDeferredInCurrentGrace()
        let key = Self.sourceKey(kind: source.kind, identifier: source.identifier)
        if runningSources.keys.contains(where: { $0 != key }) { return true }
        let excluded = sourcesAClaimLeavesOut + [source]
        do {
            guard
                let next = try queue.decisionNextRunnableDate(
                    excludingSourcesOf: excluded, admittingFiles: roundFileClaimFilter,
                    deferringGraceVideos: deferredVideos)
            else { return false }
            return next <= now()
        } catch {
            return true
        }
    }

    /// True for a Photos request that made no progress within its bound and so held the heavy-work permit (#1674).
    static func isStalledSourceRequest(_ error: any Error) -> Bool {
        if case UploadError.sourceUnavailable(_, true) = error { return true }
        return false
    }

    /// The waits that a row already spent for the reason `detail`; another reason starts again at zero.
    private static func sourceWaits(of entry: UploadBackupSyncQueueEntry, detail: String) -> Int {
        guard let previous = BackupIssueRecord.decode(entry.lastError), previous.detail == detail else { return 0 }
        return previous.automaticRetryAttempt
    }

    private static func issueKind(for error: Error) -> BackupIssueKind {
        if isTransientResourcePressure(error) { return .deviceStorage }
        if isTransientNetwork(error) { return .network }
        switch error {
        case UploadError.unsupportedFile:
            return .unsupported
        case UploadError.fileMissing:
            return .sourceMissing
        case UploadError.permissionDenied:
            return .permission
        case UploadError.transport:
            return .network
        case UploadError.retryableBackend, UploadError.backend, UploadError.internalFailure,
            UploadError.serviceRejected, UploadError.albumStep:
            return .remoteService
        case UploadError.tagAdderUnavailable:
            return .localState
        case UploadError.accountStorageFull:
            return .accountStorage
        default:
            return .unknown
        }
    }

    /// The stored kind of a failed index preparation. Its record always counts automatic retries, so remoteService is
    /// kept only for a temporary Proton failure; any other backend error would otherwise read as a Proton wait.
    static func indexPreparationIssueKind(for error: any Error) -> BackupIssueKind {
        if case UploadError.retryableBackend = error { return .remoteService }
        let kind = issueKind(for: error)
        return kind == .remoteService ? .unknown : kind
    }

    /// Repeated automatic failures keep a durable backoff ordinal. Network and remote-service outages
    /// intentionally share one domain, while the queue row's finite item-failure budget stays intact.
    private func automaticRetryIssue(
        kind: BackupIssueKind,
        detail: String,
        previous: BackupIssueRecord?
    ) -> BackupIssueRecord {
        func isEnvironmental(_ value: BackupIssueKind) -> Bool {
            value == .network || value == .remoteService
        }
        let previousAttempt: Int
        if let previous,
            previous.kind == kind || (isEnvironmental(previous.kind) && isEnvironmental(kind))
        {
            previousAttempt = previous.automaticRetryAttempt
        } else {
            previousAttempt = 0
        }
        let attempt = min(32, previousAttempt + 1)
        // A lost connection ends a Proton wait. Only another temporary Proton error continues it.
        let continuesProtonWait = previous?.kind == .remoteService && previous?.isUnprovenServiceWait == false
        var retry = BackupIssueRecord(
            kind: kind,
            detail: detail,
            nextAttemptAt: now().addingTimeInterval(configuration.retry.delay(afterAttempts: attempt)),
            automaticRetryAttempt: attempt,
            waitingSince: kind == .remoteService
                ? BackupItemOutcome.waitStart(continuing: previous, sameWait: continuesProtonWait, now: now()) : nil
        )
        // A temporary outage interrupts the original check. Keep its deadline while the outage sets the backoff.
        if isEnvironmental(kind), let previous, let since = previous.waitingSince,
            BackupItemOutcome.isWaitingForOriginal(previous.detail)
        {
            retry.detail = previous.detail
            retry.waitingSince = since
        }
        return retry
    }

    /// Transport-level failures that are the network's fault, not the item's: a dropped/reset
    /// connection, a timeout, or being briefly offline. These must never park an item as `.failed`
    /// (the photo is fine, the link isn't) and they drive the adaptive concurrency backoff. Matches
    /// both `URLError` and an `NSError` in the URL-error domain (as the Proton SDK may surface it).
    public static func isTransientNetwork(_ error: Error) -> Bool {
        let transientCodes: Set<Int> = [
            NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet,
            NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
            NSURLErrorResourceUnavailable, NSURLErrorSecureConnectionFailed, NSURLErrorCannotLoadFromNetwork,
            NSURLErrorInternationalRoamingOff, NSURLErrorDataNotAllowed, NSURLErrorRequestBodyStreamExhausted,
        ]
        if case UploadError.transport(let code, _) = error, transientCodes.contains(code) { return true }
        if let urlError = error as? URLError, transientCodes.contains(urlError.errorCode) { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && transientCodes.contains(ns.code)
    }

    /// Runs one backend transfer with a monotonic inactivity watchdog. This protects the persistent
    /// queue from an SDK continuation that never completes: a stalled transfer is cancelled and
    /// returned as a retryable transport timeout, while a slow transfer can run indefinitely as
    /// long as the backend continues to report progress.
    private func uploadWithWatchdog(
        source: UploadSourceIdentity,
        _ request: PhotoUploadRequest,
        for entry: UploadBackupSyncQueueEntry,
        itemBaseFraction: Double,
        itemFractionWeight: Double
    ) async throws -> PhotoUID {
        // The network reservation comes before the transfer and its watchdog: waiting for an upload that the person
        // started is neither a stall nor a try.
        let reservation = try await reserveNetwork(for: request)
        defer { reservation.release() }
        // The wait can last long. A source that was removed or excluded meanwhile does not upload, and a device that
        // left Wi-Fi while the backup must wait for it does not start. The reservation has the kind that the setting
        // had before the wait: if the setting changed meanwhile, the transfer would run with the wrong kind of access.
        // In each case the row returns to the queue without an attempt and the next claim reserves again.
        // A video can have been prepared in the foreground and still be waiting for this reservation at close.
        let deferredByGrace = await deferVideoInGrace(entry.source)
        guard !stopRequested, !Task.isCancelled else { throw CancellationError() }
        if deferredByGrace { throw BackupGraceVideoDeferred() }
        guard try await admitsTransfer(for: source) else { throw CancellationError() }
        let network = try transferNetwork()
        guard network.usesMobileData == request.allowsExpensiveNetwork else { throw BackupWorkDeferredError() }
        var reservedRequest = request
        reservedRequest.networkReservation = reservation
        let request = reservedRequest
        let progressKey = Self.key(entry)
        let activity = BackupUploadActivity()
        let race = BackupUploadRace()
        let uploader = uploader
        let runner = self
        let timeout = configuration.uploadStallTimeout
        let pollInterval = configuration.uploadStallPollInterval
        beginActiveTransfer(
            key: progressKey,
            generation: request.cancellationToken,
            totalBytes: request.fileSize,
            itemBaseFraction: itemBaseFraction,
            itemFractionWeight: itemFractionWeight
        )
        defer { endActiveTransfer(key: progressKey, generation: request.cancellationToken) }

        let uploadTask = Task { () -> PhotoUID? in
            do {
                // Coalesce byte callbacks before the actor hop; markProgress stays unconditional
                // so the watchdog still treats every raw callback as transfer liveness.
                let progressGate = BackupUploadCallbackGate { progress in
                    Task {
                        await runner.updateActiveTransfer(
                            key: progressKey,
                            generation: request.cancellationToken,
                            progress: progress
                        )
                    }
                }
                let uid = try await uploader.upload(request) { progress in
                    activity.markProgress()
                    progressGate.publish(progress)
                }
                race.resolve(.success(uid))
                return uid
            } catch {
                race.resolve(.failure(error))
                return nil
            }
        }
        let join = BackupUploadJoin(
            uploadTask: uploadTask,
            race: race,
            uploader: uploader,
            token: request.cancellationToken
        )
        inFlightJoins[request.cancellationToken] = join
        defer {
            inFlightJoins[request.cancellationToken] = nil
            policyCancelledTransfers.remove(request.cancellationToken)
        }

        let watchdogTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                guard activity.secondsSinceProgress >= timeout else { continue }
                if race.resolve(.timedOut) {
                    await join.cancelAndJoin()
                }
                return
            }
        }

        let resolution = await withTaskCancellationHandler {
            await race.wait()
        } onCancel: {
            uploadTask.cancel()
            watchdogTask.cancel()
            race.resolve(.cancelled)
        }
        watchdogTask.cancel()

        switch resolution {
        case .success(let uid):
            await join.settle()
            return uid
        case .failure(let error):
            await join.settle()
            if UploadError.isCancellation(error), policyCancelledTransfers.contains(request.cancellationToken) {
                throw BackupWorkDeferredError()
            }
            throw error
        // The upload can return its uid after a timeout or cancellation decided the race: Proton has the file then, and
        // the normal settlement records it before a removed queue row ends settlement as cancelled.
        case .timedOut:
            if let uid = await join.cancelAndJoin() { return uid }
            throw UploadError.transport(
                code: NSURLErrorTimedOut,
                message: URLError(.timedOut).localizedDescription
            )
        case .cancelled:
            if let uid = await join.cancelAndJoin() { return uid }
            if policyCancelledTransfers.contains(request.cancellationToken) { throw BackupWorkDeferredError() }
            throw CancellationError()
        }
    }

    /// Waits for the network reservation of `request`. The wait ends with `CancellationError` when the pass is cancelled
    /// or `stop()` runs.
    private func reserveNetwork(for request: PhotoUploadRequest) async throws -> UploadNetworkReservation {
        let uploader = uploader
        let allowsExpensiveNetwork = request.allowsExpensiveNetwork
        let wait = Task { try await uploader.reserveNetwork(allowsExpensiveNetwork: allowsExpensiveNetwork) }
        networkWaits[request.cancellationToken] = wait
        defer {
            networkWaits[request.cancellationToken] = nil
            policyCancelledTransfers.remove(request.cancellationToken)
        }
        if stopRequested { wait.cancel() }
        let reservation: UploadNetworkReservation
        do {
            reservation = try await withTaskCancellationHandler {
                try await wait.value
            } onCancel: {
                wait.cancel()
            }
        } catch {
            if UploadError.isCancellation(error), policyCancelledTransfers.contains(request.cancellationToken) {
                throw BackupWorkDeferredError()
            }
            throw error
        }
        guard !stopRequested, !Task.isCancelled else {
            reservation.release()
            throw CancellationError()
        }
        return reservation
    }

    private func beginActiveTransfer(
        key: String,
        generation: UUID,
        totalBytes: Int64,
        itemBaseFraction: Double,
        itemFractionWeight: Double
    ) {
        activeTransfers[key] = ActiveTransfer(
            generation: generation,
            totalBytes: max(0, totalBytes),
            byteFraction: 0,
            itemBaseFraction: min(0.999, max(0, itemBaseFraction)),
            itemFractionWeight: max(0, itemFractionWeight)
        )
        updateExecutionUploadFraction(key: key, fraction: itemBaseFraction)
        publishActiveTransferProgress()
    }

    private func updateActiveTransfer(key: String, generation: UUID, progress uploadProgress: UploadProgress) {
        guard uploadProgress.phase == .uploading,
            var transfer = activeTransfers[key],
            transfer.generation == generation
        else { return }
        let clamped = min(1, max(0, uploadProgress.fraction))
        // One-percent quantization bounds actor/UI churn while advancing for each SDK block.
        let quantized = floor(clamped * 100) / 100
        guard quantized > transfer.byteFraction else { return }
        transferredByteCount +=
            Self.bytes(of: transfer, at: quantized) - Self.bytes(of: transfer, at: transfer.byteFraction)
        transfer.byteFraction = quantized
        activeTransfers[key] = transfer
        updateExecutionUploadFraction(
            key: key,
            fraction: transfer.itemBaseFraction + transfer.itemFractionWeight * transfer.byteFraction
        )
        publishActiveTransferProgress()
    }

    private static func bytes(of transfer: ActiveTransfer, at fraction: Double) -> Int64 {
        Int64((Double(transfer.totalBytes) * fraction).rounded(.down))
    }

    private func endActiveTransfer(key: String, generation: UUID) {
        guard activeTransfers[key]?.generation == generation else { return }
        activeTransfers.removeValue(forKey: key)
        publishActiveTransferProgress()
    }

    private func publishActiveTransferProgress() {
        guard !activeTransfers.isEmpty else {
            if progress.activeTransfer != nil {
                progress.activeTransfer = nil
            }
            publishActiveExecutionProgress()
            return
        }
        var totalBytes: Int64 = 0
        var completedBytes: Int64 = 0
        var itemEquivalents = 0.0
        for transfer in activeTransfers.values {
            totalBytes += transfer.totalBytes
            completedBytes += Self.bytes(of: transfer, at: transfer.byteFraction)
            itemEquivalents += min(
                0.999,
                transfer.itemBaseFraction + transfer.itemFractionWeight * transfer.byteFraction
            )
        }
        let candidate = BackupActiveTransferProgress(
            activeItemCount: activeTransfers.count,
            completedBytes: completedBytes,
            totalBytes: totalBytes,
            completedItemEquivalents: itemEquivalents
        )
        guard candidate != progress.activeTransfer else { return }
        progress.activeTransfer = candidate
        publishActiveExecutionProgress()
    }

    private func preparationHandler(for key: String) -> BackupResourcePreparationHandler {
        guard let generation = activeExecutions[key]?.generation else { return { _ in } }
        return preparationHandler(for: key, generation: generation)
    }

    private func preparationHandler(for key: String, generation: UUID) -> BackupResourcePreparationHandler {
        let gate = BackupPreparationCallbackGate { [weak self] fraction in
            Task {
                await self?.updatePreparationProgress(
                    key: key,
                    generation: generation,
                    fraction: fraction
                )
            }
        }
        return { value in gate.publish(value.completedItemEquivalent) }
    }

    private func updatePreparationProgress(key: String, generation: UUID, fraction: Double) {
        guard var execution = activeExecutions[key], execution.generation == generation else { return }
        guard fraction > execution.preparationFraction else { return }
        execution.preparationFraction = fraction
        activeExecutions[key] = execution
        publishActiveExecutionProgress()
    }

    private func updateExecutionUploadFraction(key: String, fraction: Double) {
        guard var execution = activeExecutions[key] else { return }
        let clamped = min(0.999, max(0, fraction))
        guard clamped > execution.uploadFraction else { return }
        execution.uploadFraction = clamped
        activeExecutions[key] = execution
    }

    private func endActiveExecution(key: String, generation: UUID? = nil, publish: Bool = true) {
        if let generation, activeExecutions[key]?.generation != generation { return }
        guard let ended = activeExecutions.removeValue(forKey: key) else { return }
        if ended.reportedStep != nil {
            events?.reportProgress(source: ended.source, revision: ended.revision, step: nil)
        }
        publishActiveExecutionProgress(emit: publish)
    }

    private func clearRemoteIndexExecutionFraction() {
        guard remoteIndexExecutionFraction > 0 else { return }
        remoteIndexExecutionFraction = 0
        publishActiveExecutionProgress(emit: false)
    }

    private func publishActiveExecutionProgress(emit: Bool = true) {
        reportItemProgress()
        let activeFractions = activeExecutions.values.map(Self.fraction)
        var itemEquivalents = activeFractions.reduce(0, +)
        if remoteIndexExecutionFraction > 0 {
            if let handoff = activeFractions.max() {
                itemEquivalents -= handoff
                itemEquivalents +=
                    remoteIndexExecutionFraction
                    + (0.999 - remoteIndexExecutionFraction) * handoff
            } else {
                itemEquivalents = remoteIndexExecutionFraction
            }
        }
        guard itemEquivalents != progress.activeExecutionItemEquivalents else { return }
        progress.activeExecutionItemEquivalents = itemEquivalents
        if emit { emitProgress() }
    }

    private static func fraction(_ execution: ActiveExecution) -> Double {
        let preparation = execution.preparationFraction
        let upload = execution.uploadFraction
        return min(0.999, preparation + (0.999 - preparation) * upload)
    }

    /// Sends each active source's ring step when it changes.
    private func reportItemProgress() {
        guard let events else { return }
        for (key, execution) in activeExecutions {
            let step = BackupProgressStep.step(for: Self.fraction(execution))
            guard step != execution.reportedStep else { continue }
            activeExecutions[key]?.reportedStep = step
            events.reportProgress(source: execution.source, revision: execution.revision, step: step)
        }
    }

    private static func key(_ entry: UploadBackupSyncQueueEntry) -> String {
        "\(entry.source.kind.rawValue)|\(entry.source.identifier)|\(entry.source.resource.rawValue)|\(entry.revision.rawValue)"
    }

    private static func sourceKey(kind: UploadSourceIdentity.Kind, identifier: String) -> String {
        "\(kind.rawValue)|\(identifier)"
    }

    private static func remoteIndexItemEquivalent(
        _ progress: UploadRemoteIndexPreparationProgress
    ) -> Double {
        let fraction: Double
        if let total = progress.total, total > 0 {
            fraction = min(1, max(0, Double(progress.completed) / Double(total)))
        } else {
            fraction = 0
        }
        return switch progress.phase {
        case .loading: 0.01 + 0.07 * fraction
        case .indexing: 0.08 + 0.10 * fraction
        case .applyingChanges: 0.18 + 0.069 * fraction
        case .ready: 0.249
        }
    }
}

/// PhotoKit can call progress handlers for every streamed block. Quantizing before the actor hop keeps
/// preparation liveness bounded to at most 100 callbacks per item while preserving monotonic progress.
private final class BackupPreparationCallbackGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastBucket = -1
    private let handler: @Sendable (Double) -> Void

    init(handler: @escaping @Sendable (Double) -> Void) {
        self.handler = handler
    }

    func publish(_ fraction: Double) {
        let clamped = min(0.999, max(0, fraction))
        let bucket = Int((clamped * 100).rounded(.down))
        let shouldPublish = lock.withLock {
            guard bucket > lastBucket else { return false }
            lastBucket = bucket
            return true
        }
        if shouldPublish { handler(Double(bucket) / 100) }
    }
}

/// Upload backends can call the byte-progress handler for every streamed block, and each forwarded
/// callback spawns a task that hops onto the runner actor. Bucketing uploading phase progress before
/// that hop bounds the spawned-task count to at most 100 per transfer. Only the actor hop is gated;
/// watchdog liveness (`markProgress`) keeps seeing every raw callback, and the original progress
/// value is forwarded unchanged so terminal progress and phase transitions stay accurate.
final class BackupUploadCallbackGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastBucket = -1
    private var lastPhase: UploadProgress.Phase?
    private let handler: @Sendable (UploadProgress) -> Void

    init(handler: @escaping @Sendable (UploadProgress) -> Void) {
        self.handler = handler
    }

    func publish(_ progress: UploadProgress) {
        let shouldPublish = lock.withLock {
            if progress.phase != .uploading {
                guard progress.phase != lastPhase else { return false }
                lastPhase = progress.phase
                return true
            }

            // Keep phase transitions and the terminal 1.0 callback visible, while the byte
            // fraction remains a monotonic high-water mark across any phase restart.
            lastPhase = .uploading
            let clamped = min(1, max(0, progress.fraction))
            let bucket = Int((clamped * 100).rounded(.down))
            guard bucket > lastBucket else { return false }
            lastBucket = bucket
            return true
        }
        if shouldPublish { handler(progress) }
    }
}

private final class BackupUploadActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var lastProgress = ProcessInfo.processInfo.systemUptime

    func markProgress() {
        lock.withLock { lastProgress = ProcessInfo.processInfo.systemUptime }
    }

    var secondsSinceProgress: TimeInterval {
        lock.withLock { max(0, ProcessInfo.processInfo.systemUptime - lastProgress) }
    }
}

enum BackupUploadResolution: @unchecked Sendable {
    case success(PhotoUID)
    case failure(Error)
    case timedOut
    case cancelled
}

/// Requests the native cancellation of one upload token once. Every caller joins the same request.
final class BackupUploadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func request(uploader: any PhotoUploading, token: UUID) async {
        let task: Task<Void, Never> = lock.withLock {
            if let existing = self.task { return existing }
            let created = Task { await uploader.cancel(token: token) }
            self.task = created
            return created
        }
        await task.value
    }
}

private final class BackupUploadJoin: @unchecked Sendable {
    private let uploadTask: Task<PhotoUID?, Never>
    private let race: BackupUploadRace
    private let cancellation = BackupUploadCancellation()
    private let uploader: any PhotoUploading
    private let token: UUID

    init(
        uploadTask: Task<PhotoUID?, Never>,
        race: BackupUploadRace,
        uploader: any PhotoUploading,
        token: UUID
    ) {
        self.uploadTask = uploadTask
        self.race = race
        self.uploader = uploader
        self.token = token
    }

    /// Returns the uid when the upload returned one, also after the cancellation: the bridge returns a uid only after
    /// Proton committed the file.
    @discardableResult
    func cancelAndJoin() async -> PhotoUID? {
        uploadTask.cancel()
        if race.requestCancellation() {
            await cancellation.request(uploader: uploader, token: token)
        }
        return await uploadTask.value
    }

    func settle() async {
        _ = await uploadTask.value
    }
}

final class BackupUploadRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<BackupUploadResolution, Never>?
    private var resolution: BackupUploadResolution?

    func wait() async -> BackupUploadResolution {
        await withCheckedContinuation { continuation in
            let ready: BackupUploadResolution? = lock.withLock {
                if let resolution { return resolution }
                self.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// True only when this call decided the race. A race keeps its first resolution (success, failure, timeout or
    /// cancellation), and a later caller must not act on a decision it did not make.
    @discardableResult
    func resolve(_ value: BackupUploadResolution) -> Bool {
        let result:
            (
                continuation: CheckedContinuation<BackupUploadResolution, Never>?,
                decided: Bool
            ) = lock.withLock {
                guard resolution == nil else { return (nil, false) }
                resolution = value
                defer { self.continuation = nil }
                return (self.continuation, true)
            }
        result.continuation?.resume(returning: value)
        return result.decided
    }

    @discardableResult
    func requestCancellation() -> Bool {
        let result:
            (
                continuation: CheckedContinuation<BackupUploadResolution, Never>?,
                shouldCancel: Bool
            ) = lock.withLock {
                let shouldCancel: Bool
                switch resolution {
                case nil:
                    resolution = .cancelled
                    shouldCancel = true
                case .cancelled, .timedOut:
                    shouldCancel = true
                case .success, .failure:
                    shouldCancel = false
                }
                defer { self.continuation = nil }
                return (self.continuation, shouldCancel)
            }
        result.continuation?.resume(returning: .cancelled)
        return result.shouldCancel
    }
}
