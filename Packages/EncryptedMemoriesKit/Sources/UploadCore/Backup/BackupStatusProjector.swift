import Foundation
import PhotosCore

/// Photo-only display knowledge. The controller carries its existing scan outcome and resets the
/// identity when backup is disabled. Folder and manual backup keep their existing defaults.
public struct BackupPhotoDisplayContext: Sendable, Equatable {
    public var cycleID: UUID
    public var scanFinished: Bool

    public init(cycleID: UUID, scanFinished: Bool = false) {
        self.cycleID = cycleID
        self.scanFinished = scanFinished
    }
}

/// Runtime-only context needed to turn durable queue truth into the shared user-facing status.
/// It deliberately contains no platform types and no asset identifiers.
public struct BackupStatusProjectionContext: Sendable, Equatable {
    public var isScanning: Bool
    public var isRunning: Bool
    public var isUserPaused: Bool
    public var executionOpportunityIssue: BackupExecutionOpportunityIssue?
    public var photoDisplay: BackupPhotoDisplayContext?
    /// The photo backup has no Photos access. See `BackupStatus.isPhotoAccessDenied`.
    public var isPhotoAccessDenied: Bool

    public init(
        isScanning: Bool = false,
        isRunning: Bool = false,
        isUserPaused: Bool = false,
        executionOpportunityIssue: BackupExecutionOpportunityIssue? = nil,
        photoDisplay: BackupPhotoDisplayContext? = nil,
        isPhotoAccessDenied: Bool = false
    ) {
        self.isScanning = isScanning
        self.isRunning = isRunning
        self.isUserPaused = isUserPaused
        self.executionOpportunityIssue = executionOpportunityIssue
        self.photoDisplay = photoDisplay
        self.isPhotoAccessDenied = isPhotoAccessDenied
    }

    public var photoTotalIsKnown: Bool? {
        photoDisplay.map { $0.scanFinished && !isScanning }
    }

    /// Phases in which a running pass without a known total reads "Checking". A paused or waiting pass, and one that
    /// needs attention, keeps its real reason instead.
    private static let checkingPhases: Set<BackupStatus.Phase> = [.idle, .scanning, .checking, .uploading, .completed]

    /// Direct controller publications use the same knowledge gate, but never advance the projector's watermark.
    public func photoProgress(for status: BackupStatus, fraction: Double?) -> BackupPhotoDisplayProgress? {
        guard let known = photoTotalIsKnown else { return nil }
        return BackupPhotoDisplayProgress(
            isTotalKnown: known,
            isChecking: !known && isRunning && Self.checkingPhases.contains(status.phase),
            fraction: known && (status.backupTargetCount ?? 0) > 0 ? fraction : nil)
    }
}

/// Immutable handoff from the off-main projector to a platform UI model.
public struct BackupStatusProjection: Sendable, Equatable {
    public let generation: UUID
    public let revision: UInt64
    public let progress: BackupSyncProgress
    public let status: BackupStatus

    public init(
        generation: UUID,
        revision: UInt64,
        progress: BackupSyncProgress,
        status: BackupStatus
    ) {
        self.generation = generation
        self.revision = revision
        self.progress = progress
        self.status = status
    }
}

/// Reads SQLite queue truth and coalesces high-frequency runner callbacks away from `MainActor`.
///
/// The callback seam is synchronous by design: callers only put the newest ephemeral runner value
/// into a one-element stream. This actor performs every durable `summary()`/outstanding-work read,
/// then delivers one immutable projection to the main actor. Phase changes, terminal/error states,
/// and queue drain publish immediately; ordinary count/byte ticks publish at most every 150 ms.
public actor BackupStatusProjector {
    public typealias Handler = @MainActor @Sendable (BackupStatusProjection) -> Void

    private struct RunnerEvent: Sendable {
        let generation: UUID
        let progress: BackupSyncProgress
        let sequence: UInt64
    }

    private let queue: any UploadBackupSyncQueueStore
    /// The folder filter of the backup's claims; nil for a backup without folders.
    private let fileClaimFilter: (@Sendable () -> BackupFileClaimFilter?)?
    private let firstBackupGuide: BackupFirstBackupGuideStore?
    private let coalescingInterval: TimeInterval
    private let now: @Sendable () -> Date
    private let stream: AsyncStream<RunnerEvent>
    private nonisolated let continuation: AsyncStream<RunnerEvent>.Continuation

    /// Tracks the runner callback sequence number. The sequence is handed out and the matching
    /// stream yield is performed in one locked section, so the sequence order is also the yield
    /// order, which the drain barrier in `drainSubmittedEvents` relies on.
    private final class SubmissionCounters: @unchecked Sendable {
        private let lock = NSLock()
        private var _current = UInt64(0)
        func withNextSequence(_ body: (UInt64) -> Void) {
            lock.withLock {
                _current += 1
                body(_current)
            }
        }
        var current: UInt64 { lock.withLock { _current } }
    }

    private let counters = SubmissionCounters()

    private var generation = UUID()
    private var contextRevision: UInt64 = 0
    private var projectionSequence: UInt64 = 0
    private var latestProjectionTask: Task<BackupStatusProjection?, Never>?
    private var context = BackupStatusProjectionContext()
    private var handler: Handler?
    private var streamTask: Task<Void, Never>?
    private var delayedPublicationTask: Task<Void, Never>?
    private var latestRunnerProgress: BackupSyncProgress?
    private var lastRawPhase: BackupStatus.Phase?
    private var lastPublishedAt = Date.distantPast
    /// The last queue summary and the change token read before it. A runner tick whose token is unchanged reuses it.
    private var cachedSummary:
        (token: UploadBackupSyncQueueChangeToken, summary: UploadBackupSyncQueueSummary, readAt: Date)?
    /// The photo groups of the last read at rest, reused while the queue is unchanged.
    private var cachedPhotoGroups: (token: UploadBackupSyncQueueChangeToken, counts: BackupPhotoGroupCounts)?
    private var speedEstimator = BackupUploadSpeedEstimator()
    private var photoDisplayCycleID: UUID?
    private var photoDisplayHighWatermark: Double?
    private var lastConsumedSequence: UInt64 = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    /// Identifies the current stream consumer; a new `start` bumps the epoch, so a drain that
    /// began against the previous consumer stops waiting instead of blocking a later session.
    private var streamConsumerEpoch: UInt64 = 0
    /// False once the current consumer left its loop, even when its task handle is not cancelled.
    private var streamConsumerActive = false
    #if DEBUG
        @TaskLocal internal static var beforeFileClaimFilter: (@Sendable () async -> Void)?
        private var statusIngestionGateForTesting: (@Sendable () async -> Void)?
        private var statusIngestionObserverForTesting: (@Sendable () async -> Void)?
    #endif

    /// The photo library backup passes its guide store, so the guide follows every status even while the backup
    /// settings are closed (#275). Other backups pass none.
    /// The folder backup passes the folder filter of its claims, so a row of a drive that is away sets no time in the
    /// waiting status (#1583).
    public init(
        queue: any UploadBackupSyncQueueStore,
        firstBackupGuide: BackupFirstBackupGuideStore? = nil,
        fileClaimFilter: (@Sendable () -> BackupFileClaimFilter?)? = nil,
        coalescingInterval: TimeInterval = 0.15,
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        self.queue = queue
        self.fileClaimFilter = fileClaimFilter
        self.firstBackupGuide = firstBackupGuide
        self.coalescingInterval = max(0, coalescingInterval)
        self.now = now
        let pair = AsyncStream.makeStream(
            of: RunnerEvent.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        stream = pair.stream
        continuation = pair.continuation
    }

    /// Safe to call directly from `BackupSyncRunner`'s synchronous progress callback. No task is
    /// allocated per callback and an overwhelmed UI path retains only the newest ephemeral value.
    public nonisolated func submit(_ progress: BackupSyncProgress, generation: UUID) {
        counters.withNextSequence { sequence in
            continuation.yield(RunnerEvent(generation: generation, progress: progress, sequence: sequence))
        }
    }

    #if DEBUG
        /// Test hook: holds each ingested stream event at the consumer before projection.
        public func setIngestionGateForTesting(_ gate: (@Sendable () async -> Void)?) {
            statusIngestionGateForTesting = gate
        }

        /// Test hook: called on the actor after each stream event is fully ingested and published.
        public func setIngestionObserverForTesting(_ observer: (@Sendable () async -> Void)?) {
            statusIngestionObserverForTesting = observer
        }
    #endif

    /// Waits on the current actor context until every runner event already submitted to this
    /// projector has been fully ingested (published or discarded) by the stream consumer, or
    /// until that consumer stops consuming events entirely. The `completeSyncRun` barrier
    /// prevents a starved consumer from applying a straggler snapshot after a pass has already
    /// decided its next attempt date.
    public func drainSubmittedEvents() async {
        let target = counters.current
        let consumerEpoch = streamConsumerEpoch
        guard lastConsumedSequence < target, streamConsumerActive,
            let consumer = streamTask, !consumer.isCancelled
        else { return }
        while lastConsumedSequence < target {
            await withCheckedContinuation { continuation in
                drainWaiters.append(continuation)
            }
            // Wake-ups can also come from a consumer that stopped or was replaced meanwhile.
            guard streamConsumerEpoch == consumerEpoch, streamConsumerActive,
                let active = streamTask, !active.isCancelled
            else { return }
        }
    }

    /// Starts one long-lived stream consumer for an account session and immediately projects the
    /// durable queue. A generation change invalidates every event still buffered from the old session.
    public func start(
        generation: UUID,
        revision: UInt64 = 0,
        context: BackupStatusProjectionContext,
        handler: @escaping Handler
    ) async {
        let previousStreamTask = streamTask
        let previousDelayedTask = delayedPublicationTask
        previousStreamTask?.cancel()
        previousDelayedTask?.cancel()
        await previousStreamTask?.value
        await previousDelayedTask?.value
        streamTask = nil
        delayedPublicationTask = nil
        self.generation = generation
        contextRevision = revision
        self.context = context
        self.handler = handler
        latestRunnerProgress = nil
        lastRawPhase = nil
        lastPublishedAt = .distantPast
        cachedSummary = nil
        cachedPhotoGroups = nil
        speedEstimator.reset()
        photoDisplayCycleID = nil
        photoDisplayHighWatermark = nil

        let stream = self.stream
        streamConsumerEpoch += 1
        let epoch = streamConsumerEpoch
        streamConsumerActive = true
        streamTask = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await self.consumeRunnerEvent(event)
            }
            await self?.consumerDidExit(epoch: epoch)
        }
        _ = await publishNow()
    }

    /// Explicit durable refresh for launch/finalization and the low-frequency one-second truth
    /// heartbeat, which reuses the summary of an unchanged queue. The queue read executes on this actor, never on
    /// `MainActor`.
    @discardableResult
    public func projectNow(
        context: BackupStatusProjectionContext,
        generation: UUID,
        revision: UInt64,
        reusingUnchangedSummary: Bool = false
    ) async -> BackupStatusProjection? {
        guard generation == self.generation, revision >= contextRevision else { return nil }
        if self.context.isRunning != context.isRunning {
            lastRawPhase = nil
        }
        self.context = context
        contextRevision = revision
        delayedPublicationTask?.cancel()
        delayedPublicationTask = nil
        return await publishNow(reusingUnchangedSummary: reusingUnchangedSummary, followingSuccessors: true)
    }

    public func stop() async {
        let activeStreamTask = streamTask
        let activeDelayedTask = delayedPublicationTask
        activeStreamTask?.cancel()
        activeDelayedTask?.cancel()
        streamTask = nil
        delayedPublicationTask = nil
        await activeStreamTask?.value
        await activeDelayedTask?.value
        handler = nil
        latestRunnerProgress = nil
        generation = UUID()
        contextRevision = 0
        latestProjectionTask = nil
        photoDisplayCycleID = nil
        photoDisplayHighWatermark = nil
    }

    /// Single entry point of the stream consumer: gate, ingest, notify.
    private func consumeRunnerEvent(_ event: RunnerEvent) async {
        #if DEBUG
            if let gate = statusIngestionGateForTesting { await gate() }
        #endif
        await ingest(event)
        #if DEBUG
            await statusIngestionObserverForTesting?()
        #endif
    }

    /// Advances the drain barrier and wakes every waiter after a stream event settles.
    private func noteConsumed(_ sequence: UInt64) {
        lastConsumedSequence = max(lastConsumedSequence, sequence)
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Wakes every drain waiter after the stream consumer stops consuming, without advancing
    /// the drain barrier: the waiter re-checks consumer liveness and returns if it stopped.
    private func consumerDidExit(epoch: UInt64) {
        guard epoch == streamConsumerEpoch else { return }
        streamConsumerActive = false
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func ingest(_ event: RunnerEvent) async {
        defer { noteConsumed(event.sequence) }
        guard event.generation == generation else { return }
        let previous = latestRunnerProgress
        latestRunnerProgress = event.progress

        let rawStatus = BackupStatus(
            progress: event.progress,
            isScanning: context.isScanning,
            isUserPaused: context.isUserPaused,
            executionOpportunityIssue: context.executionOpportunityIssue
        )
        // The counter never goes back within one runner, so a sample while nothing is sent adds no speed. Only the
        // published status, which follows the controller's run and not the end of one short runner pass, resets the
        // speed (#1583).
        speedEstimator.record(bytes: event.progress.transferredByteCount, at: now())
        let phaseChanged = rawStatus.phase != lastRawPhase
        lastRawPhase = rawStatus.phase
        let issueChanged =
            previous?.remoteIndexPreparationIssue != event.progress.remoteIndexPreparationIssue
            || previous?.failed != event.progress.failed
            || previous?.sourceMissing != event.progress.sourceMissing
        let unfinishedWorkChanged = (previous?.hasUnfinishedWork ?? false) != rawStatus.hasOutstandingWork
        let terminal = !event.progress.isRunning

        if phaseChanged || issueChanged || unfinishedWorkChanged || terminal {
            delayedPublicationTask?.cancel()
            delayedPublicationTask = nil
            _ = await publishNow(reusingUnchangedSummary: true)
        } else {
            scheduleCoalescedPublication()
        }
    }

    private func scheduleCoalescedPublication() {
        guard delayedPublicationTask == nil else { return }
        let elapsed = now().timeIntervalSince(lastPublishedAt)
        let delay = max(0, coalescingInterval - elapsed)
        delayedPublicationTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self else { return }
            await self.flushCoalescedPublication()
        }
    }

    private func flushCoalescedPublication() async {
        guard !Task.isCancelled else { return }
        delayedPublicationTask = nil
        _ = await publishNow(reusingUnchangedSummary: true)
    }

    /// Runner ticks and the heartbeat reuse the last summary of an unchanged queue for up to a minute; the start and
    /// every other explicit projection read the queue.
    private func publishNow(
        reusingUnchangedSummary: Bool = false, followingSuccessors: Bool = false
    ) async -> BackupStatusProjection? {
        projectionSequence &+= 1
        let sequence = projectionSequence
        let generation = self.generation
        let revision = contextRevision
        let task = Task { [weak self] in
            await self?.readAndPublish(
                generation: generation, revision: revision, sequence: sequence,
                reusingUnchangedSummary: reusingUnchangedSummary)
        }
        latestProjectionTask = task

        var result = await task.value
        guard followingSuccessors else { return result }
        var finishedSequence = sequence
        while result == nil, generation == self.generation, finishedSequence != projectionSequence,
            let latestProjectionTask
        {
            finishedSequence = projectionSequence
            result = await latestProjectionTask.value
        }
        return generation == self.generation ? result : nil
    }

    private func readAndPublish(
        generation: UUID, revision: UInt64, sequence: UInt64, reusingUnchangedSummary: Bool
    ) async -> BackupStatusProjection? {
        guard generation == self.generation, revision == contextRevision, sequence == projectionSequence else {
            return nil
        }
        let context = self.context
        guard queue.isOperational() else { return nil }
        // Read before the summary: a write between the two then changes the token, and the next tick reads again.
        let token = queue.changeToken()
        let summary: UploadBackupSyncQueueSummary
        let readAt = now()
        // The count of long waits also grows with time, so an unchanged queue is read again after a minute.
        if reusingUnchangedSummary, let token, let cached = cachedSummary, cached.token == token,
            readAt.timeIntervalSince(cached.readAt) < 60
        {
            summary = cached.summary
        } else {
            guard let read = queue.summary() else {
                cachedSummary = nil
                return nil
            }
            summary = read
            cachedSummary = token.map { ($0, read, readAt) }
        }
        guard queue.isOperational() else { return nil }

        var progress = latestRunnerProgress ?? BackupSyncProgress()
        progress.applyQueueCounts(summary)
        // A Photo Library pass repeatedly invokes short eligible-only runner drains while its scan
        // runs concurrently. The controller's run context is therefore the stable activity truth;
        // Mirroring each micro-drain's terminal callback would flicker between checking and waiting.
        progress.isRunning = context.isRunning
        // Byte/item liveness belongs to active queue rows, not to the controller's wider orchestration
        // lifetime. The scan/reconcile task can remain alive briefly after the final row settles; retaining
        // its last transfer snapshot would render "N of N", a spinner, and a stale percentage together.
        if summary.waiting + summary.active + summary.blocked == 0 {
            progress.currentItemName = nil
            progress.activeTransfer = nil
            progress.activeExecutionItemEquivalents = 0
        }
        if !context.isRunning {
            progress.currentItemName = nil
            progress.remoteIndexPreparation = nil
            progress.activeTransfer = nil
            progress.activeExecutionItemEquivalents = 0
        }

        // A read that finds no issue or cannot run keeps the issue that the runner reported (#1154).
        if case .found(let stored) = queue.runtimeIssueLookup(for: .remoteIndexPreparation) {
            progress.remoteIndexPreparationIssue = stored
        }
        progress.remoteIndexPreparationFailed = progress.remoteIndexPreparationIssue != nil
        let files = await fileClaimFilterOffActor()
        guard generation == self.generation, revision == contextRevision, sequence == projectionSequence else {
            return nil
        }
        progress.outstanding = outstandingSnapshot(summary: summary, isRunning: context.isRunning, files: files)
        if let issue = progress.remoteIndexPreparationIssue {
            progress.outstanding = BackupOutstandingSnapshot(
                count: max(1, progress.outstanding.count),
                issue: issue.kind,
                nextAttemptAt: issue.nextAttemptAt
            )
        }

        var status = BackupStatus(
            progress: progress,
            isScanning: context.isScanning,
            isUserPaused: context.isUserPaused,
            executionOpportunityIssue: context.executionOpportunityIssue,
            isPhotoAccessDenied: context.isPhotoAccessDenied
        )
        if Self.sendsBytes(status.phase) {
            status.uploadSpeedBytesPerSecond = speedEstimator.speed(at: now())
        } else {
            speedEstimator.reset()
        }
        decoratePhotoDisplay(&status)
        // The photo counts read the whole queue, so only a resting status reads them; a running one shows its progress.
        if !context.isRunning { status.photoGroups = photoGroups(token: token) }
        status.firstBackupGuide = firstBackupGuide?.update(with: status)
        let projection = BackupStatusProjection(
            generation: generation,
            revision: revision,
            progress: progress,
            status: status
        )
        lastPublishedAt = now()
        if let handler {
            await handler(projection)
        }
        return projection
    }

    private func photoGroups(token: UploadBackupSyncQueueChangeToken?) -> BackupPhotoGroupCounts? {
        if let token, let cached = cachedPhotoGroups, cached.token == token { return cached.counts }
        let counts = queue.photoGroupCounts()
        if let token, let counts {
            cachedPhotoGroups = (token, counts)
        } else {
            cachedPhotoGroups = nil
        }
        return counts
    }

    /// One runtime watermark for the whole photo display cycle. Resource turnover and runner
    /// micro-drains cannot reset it; only a controller terminal pass or an explicit identity change can.
    private func decoratePhotoDisplay(_ status: inout BackupStatus) {
        guard let photo = context.photoDisplay else { return }
        if photoDisplayCycleID != photo.cycleID {
            photoDisplayCycleID = photo.cycleID
            photoDisplayHighWatermark = nil
        }
        if !context.isRunning && (status.phase == .completed || status.phase == .needsAttention) {
            photoDisplayHighWatermark = nil
        }
        if context.photoTotalIsKnown == true, status.isActive, let total = status.backupTargetCount, total > 0 {
            let fraction = min(0.99, max(0, Double(status.backedUp) / Double(total)))
            photoDisplayHighWatermark = max(photoDisplayHighWatermark ?? 0, fraction)
        }
        status.photoDisplayProgress = context.photoProgress(for: status, fraction: photoDisplayHighWatermark)
    }

    /// Only these phases can show an upload speed. Every other phase makes the next resume start fresh.
    private static func sendsBytes(_ phase: BackupStatus.Phase) -> Bool {
        phase == .checking || phase == .uploading
    }

    /// The filter checks that each readable folder still exists, so it runs off this actor.
    private nonisolated func fileClaimFilterOffActor() async -> BackupFileClaimFilter? {
        #if DEBUG
            await Self.beforeFileClaimFilter?()
        #endif
        return fileClaimFilter?()
    }

    private func outstandingSnapshot(
        summary: UploadBackupSyncQueueSummary,
        isRunning: Bool,
        files: BackupFileClaimFilter?
    ) -> BackupOutstandingSnapshot {
        let count = summary.waiting + summary.active + summary.blocked + summary.pendingSourceRechecks
        guard count > 0 else { return BackupOutstandingSnapshot() }
        guard !isRunning else { return BackupOutstandingSnapshot(count: count) }

        // The time and the reason need both rows. A failed read of either leaves out both, because the other row alone
        // can name a later time than a row that is due now (#1154, #1619).
        // A row that no claim may take now, for example of a drive that is away, sets no time (#1583).
        let runnable = StoreLookup(catching: { try queue.decisionEarliestRunnableEntry(admittingFiles: files) })
        if case .unknown = runnable { return BackupOutstandingSnapshot(count: count) }
        let draft = StoreLookup(catching: { try queue.decisionEarliestEntry(in: .blockedByDraft) })
        if case .unknown = draft { return BackupOutstandingSnapshot(count: count) }

        var candidates: [(Date, BackupIssueKind)] = []
        if case .found(let entry) = runnable {
            let record = BackupIssueRecord.decode(entry.lastError)
            candidates.append(
                (
                    BackupFailedItem.effectiveNextAttempt(record, entry: entry) ?? entry.updatedAt,
                    record.map { $0.isUnprovenServiceWait ? .unknown : $0.kind } ?? .unknown
                ))
        }
        if case .found(let entry) = draft {
            let record = BackupIssueRecord.decode(entry.lastError)
            if let due = BackupFailedItem.effectiveNextAttempt(record, entry: entry) {
                candidates.append((due, .remoteDraft))
            }
        }
        let earliest = candidates.min { $0.0 < $1.0 }
        return BackupOutstandingSnapshot(count: count, issue: earliest?.1, nextAttemptAt: earliest?.0)
    }
}
