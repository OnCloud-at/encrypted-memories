import Foundation
import PhotosCore

public enum UploadBackupSyncQueueState: String, Sendable, Codable, CaseIterable {
    case discovered
    case checking
    case hashing
    case duplicateChecking
    case queuedForUpload
    case uploading
    case finalizing
    /// Bytes are committed remotely, while local manifest/finalization still needs an idempotent
    /// replay. This state may reconcile metadata but must never upload the resource again.
    case needsRemoteReconciliation
    case alreadyBackedUp
    case completed
    /// Proton proves the identical photo existed and reports it as trashed or deleted remotely.
    /// The deletion is respected: nothing uploads, and the item is a successful policy outcome
    /// without being misrepresented as currently present in Proton Drive.
    case skippedRemoteDeletion
    case sourceMissing
    case blockedByDraft
    case failed
    /// A non-retryable item failure shown until the user acknowledges it.
    case failedPermanent
    /// Acknowledged non-success. It remains durably not backed up but no longer demands attention.
    case dismissedFailure
    case paused

    public var isTerminalSuccess: Bool {
        self == .alreadyBackedUp || self == .completed || self == .skippedRemoteDeletion
    }

    /// The row settled with a backup: uploaded now or found already backed up. A row that the queue skipped as deleted
    /// remotely is not backed up.
    public var isBackedUp: Bool {
        self == .completed || self == .alreadyBackedUp
    }

    public var isActive: Bool {
        switch self {
        case .checking, .hashing, .duplicateChecking, .uploading, .finalizing:
            return true
        default:
            return false
        }
    }
}

/// Exact queue row that owned a new remote commit. Keeping this inside the existing receipt JSON
/// binds descriptor evidence without changing the queue schema.
public struct UploadRemoteCommitQueueBinding: Sendable, Equatable, Codable {
    public let source: UploadSourceIdentity
    public let revision: UploadBackupRevision
    /// The revision whose bytes were uploaded. It can be newer than the row's `revision` when the source changed
    /// after the scan. Receipts of older builds have none; their row revision stands in.
    public let uploadedRevision: UploadBackupRevision?

    public init(
        source: UploadSourceIdentity, revision: UploadBackupRevision, uploadedRevision: UploadBackupRevision? = nil
    ) {
        self.source = source
        self.revision = revision
        self.uploadedRevision = uploadedRevision
    }
}

public struct UploadRemoteCommitReconciliation: Sendable, Equatable, Codable {
    public let source: UploadSourceIdentity
    public let identity: UploadIdentity
    public let receipt: UploadRemoteCommitReceipt
    /// Exact metadata captured before the irreversible upload result. Older persisted receipts do
    /// not have this field and fall back to source rematerialization during settlement recovery.
    public let descriptor: UploadResourceDescriptorSnapshot?
    /// Present for descriptor-bearing receipts written by current runners. Older descriptor-less
    /// receipts decode with no binding and retain their resolver-backed recovery contract.
    public let queueBinding: UploadRemoteCommitQueueBinding?

    public init(
        source: UploadSourceIdentity,
        identity: UploadIdentity,
        receipt: UploadRemoteCommitReceipt,
        descriptor: UploadResourceDescriptorSnapshot? = nil,
        queueBinding: UploadRemoteCommitQueueBinding? = nil
    ) {
        self.source = source
        self.identity = identity
        self.receipt = receipt
        self.descriptor = descriptor
        self.queueBinding = queueBinding
    }
}

public enum UploadRemoteCommitRecoveryError: LocalizedError, Sendable, Equatable {
    case storeUnavailable
    case malformedReceipt(UploadSourceIdentity, UploadBackupRevision)
    case invalidReceipt(UploadSourceIdentity, UploadBackupRevision)
    case descriptorUnavailable(UploadSourceIdentity, UploadBackupRevision)
    case descriptorMismatch(UploadSourceIdentity, UploadBackupRevision)
    case receiptRemovalFailed(UploadSourceIdentity, UploadBackupRevision)

    public var errorDescription: String? {
        switch self {
        case .storeUnavailable:
            "Remote commit reconciliation store is unavailable."
        case .malformedReceipt(let source, _):
            "Remote commit reconciliation is malformed for \(source.identifier)."
        case .invalidReceipt(let source, _):
            "Remote commit receipt is invalid for \(source.identifier)."
        case .descriptorUnavailable(let source, _):
            "Committed resource metadata is unavailable for \(source.identifier)."
        case .descriptorMismatch(let source, _):
            "Committed resource metadata no longer matches \(source.identifier)."
        case .receiptRemovalFailed(let source, _):
            "Settled remote commit receipt could not be removed for \(source.identifier)."
        }
    }
}

public struct UploadBackupSyncQueueEntry: Sendable, Equatable {
    public var source: UploadSourceIdentity
    public var revision: UploadBackupRevision
    public var originalFilename: String
    public var byteCount: Int64?
    public var state: UploadBackupSyncQueueState
    public var attempts: Int
    public var lastError: String?
    public var remoteCommitReconciliation: UploadRemoteCommitReconciliation?
    public var updatedAt: Date

    public init(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        originalFilename: String,
        byteCount: Int64? = nil,
        state: UploadBackupSyncQueueState = .discovered,
        attempts: Int = 0,
        lastError: String? = nil,
        remoteCommitReconciliation: UploadRemoteCommitReconciliation? = nil,
        updatedAt: Date
    ) {
        self.source = source
        self.revision = revision
        self.originalFilename = originalFilename
        self.byteCount = byteCount
        self.state = state
        self.attempts = max(0, attempts)
        self.lastError = lastError
        self.remoteCommitReconciliation = remoteCommitReconciliation
        self.updatedAt = updatedAt
    }
}

extension UploadBackupSyncQueueEntry {
    /// Matches the queue's SQL claim order, including SQLite's byte order for the source key.
    func isClaimedBefore(_ other: UploadBackupSyncQueueEntry) -> Bool {
        if revision != other.revision { return revision > other.revision }
        if updatedAt != other.updatedAt { return updatedAt < other.updatedAt }
        if source.kind != other.source.kind { return source.kind.rawValue < other.source.kind.rawValue }
        if !source.identifier.utf8.elementsEqual(other.source.identifier.utf8) {
            return source.identifier.utf8.lexicographicallyPrecedes(other.source.identifier.utf8)
        }
        return source.resource.rawValue.utf8.lexicographicallyPrecedes(other.source.resource.rawValue.utf8)
    }

    static func inClaimOrder<Element>(
        _ elements: [Element], entry: (Element) -> UploadBackupSyncQueueEntry
    ) -> [Element] {
        elements.sorted { entry($0).isClaimedBefore(entry($1)) }
    }
}

public extension UploadBackupSyncQueueEntry {
    /// A durable check request, not upload permission. Preserve the acknowledged missing reason until bytes return.
    var isDismissedSourceRecheck: Bool {
        Self.isDismissedSourceRecheck(sourceKind: source.kind, state: state, lastError: lastError)
    }

    static func isDismissedSourceRecheck(
        sourceKind: UploadSourceIdentity.Kind, state: UploadBackupSyncQueueState, lastError: String?
    ) -> Bool {
        sourceKind == .photoLibraryAsset && (state == .discovered || state == .checking)
            && BackupIssueRecord.decode(lastError)?.kind == .sourceMissing
    }
}

/// A cheap stamp of the queue file's content: rows this connection changed and commits of other connections.
public struct UploadBackupSyncQueueChangeToken: Sendable, Equatable {
    let changesOfThisConnection: Int64
    let commitsOfOtherConnections: Int64
}

public struct UploadBackupSyncQueueSummary: Sendable, Equatable {
    public var total = 0
    public var waiting = 0
    /// Subset of `waiting` whose duplicate check already produced an `.upload` decision - these
    /// rows wait for bytes, not for checking. Lets UI say "queued for upload" honestly.
    public var queuedForUpload = 0
    public var active = 0
    /// Active rows in the pre-upload phase (checking/hashing/duplicateChecking).
    public var checkingActive = 0
    /// Active rows pushing or finalizing bytes (uploading/finalizing).
    public var uploadingActive = 0
    public var alreadyBackedUp = 0
    public var uploaded = 0
    /// Deliberately not re-uploaded because Proton proves the identical photo was deleted there.
    public var skippedRemoteDeletions = 0
    public var sourceMissing = 0
    public var blocked = 0
    public var failed = 0
    public var dismissedFailures = 0
    /// Subset of dismissedFailures that still owes an admitted source check. Never another photo or upload.
    public var pendingSourceRechecks = 0
    public var paused = 0
    /// Parked rows (failed, final or missing) that wait for the person's decision or for a cause only the person can
    /// fix. A subset of `failed + sourceMissing`; the rest is not backed up without anything the person can do.
    public var attention = 0
    /// The cause of the attention rows that the status names: the one the person most likely fixes first.
    public var attentionIssue: BackupIssueKind?
    /// Failed rows that the app runs again at its next launch: still waiting work, never a finished backup.
    public var relaunchRetries = 0
    /// Parked rows that the problem list shows without asking the person: deletion choices and final rows. Rows that
    /// are no longer on the device or cannot be backed up are not listed and not counted here.
    public var listedParked = 0
    /// The part of `listedParked` that ended without a deletion choice: after several tries, a refusal or a stale
    /// upload. The list shows them with their reason.
    public var finalParked = 0
    /// `discovered` rows that wait for their next retry and waited at least a week in one wait that does not end by
    /// itself. A subset of `waiting`, so a row counts once; the retries continue.
    public var longWaiting = 0

    public init() {}

    /// The cause that the status names when several kinds ask the person: a full Proton storage first, then a full
    /// device, then Photos access.
    static func attentionIssue(of kinds: [BackupIssueKind: Int]) -> BackupIssueKind? {
        [BackupIssueKind.accountStorage, .deviceStorage, .permission].first { kinds[$0, default: 0] > 0 }
    }

    /// Items that are proven backed up (uploaded by us or confirmed active remotely). This is the
    /// only number UI may present as "gesichert".
    public var resolved: Int {
        alreadyBackedUp + uploaded
    }

    public mutating func include(_ state: UploadBackupSyncQueueState, count: Int = 1) {
        let count = max(0, count)
        total += count
        switch state {
        case .discovered:
            waiting += count
        case .queuedForUpload:
            waiting += count
            queuedForUpload += count
        case .needsRemoteReconciliation:
            waiting += count
        case .checking, .hashing, .duplicateChecking:
            active += count
            checkingActive += count
        case .uploading, .finalizing:
            active += count
            uploadingActive += count
        case .alreadyBackedUp:
            alreadyBackedUp += count
        case .completed:
            uploaded += count
        case .skippedRemoteDeletion:
            skippedRemoteDeletions += count
        case .sourceMissing:
            sourceMissing += count
        case .blockedByDraft:
            blocked += count
        case .failed:
            failed += count
        case .failedPermanent:
            failed += count
        case .dismissedFailure:
            dismissedFailures += count
        case .paused:
            paused += count
        }
    }
}

/// Account-scoped failures that block the queue as a whole rather than one photo. They live beside the
/// durable queue so a process restart cannot turn a concrete failure back into generic "waiting".
public enum BackupRuntimeIssueKey: String, Sendable, Codable {
    case remoteIndexPreparation
}

/// Durable state for rebuilding a reset backup queue from the independent photo-library catalog.
/// `inProgress` is distinct from `notStarted` so an interrupted replay resumes instead of being
/// mistaken for an already-populated queue on the next launch.
public enum UploadBackupCatalogReplayState: Int, Sendable, Codable {
    case notStarted = 0
    case inProgress = 1
    case completed = 2
}

/// A row that a background claim reserved, and whether an earlier background pass found the local read of its photo
/// failing (#274). `found`: the photo is in the loaded list. `absent`: the claim checked the list and the photo is not
/// in it. `unknown`: no list was checked; the runner then treats the row as today.
public struct UploadBackupClaimedEntry: Sendable {
    public let entry: UploadBackupSyncQueueEntry
    public let localReadFailure: StoreLookup<Void>

    public init(entry: UploadBackupSyncQueueEntry, localReadFailure: StoreLookup<Void>) {
        self.entry = entry
        self.localReadFailure = localReadFailure
    }
}

public protocol UploadBackupSyncQueueStore: Sendable {
    /// Optional atomic restore recheck capability. Nil means unsupported, without changing the store.
    /// The operation returns true after the exact terminal row reopens, false after a lost CAS, or nil on failure.
    var restoredCompoundReopener: (@Sendable (UploadBackupSyncQueueEntry, Date) -> Bool?)? { get }
    /// Reopens every photo-library row whose stored record says Photos counted the photo as missing after its
    /// checks (#1607). Runs once per store; see the concrete store. Answers how many rows reopened, or nil after a
    /// failed write, which fails the caller's scan. The default answers 0: a store without the sweep reopens
    /// nothing, and the caller keeps the rows as they are.
    func reopenPhotosThatPhotosCountedMissingOnce(at date: Date) -> Int?
    /// Makes every photo-library row that ended or waits with the reason Photos reported a file missing due now,
    /// once per store, with the checks it used (#1615). Runs once per store; see the concrete store. Answers how
    /// many rows became due, or nil after a failed write, which fails the caller's scan. The default answers 0: a
    /// store without the sweep makes nothing due, and the caller keeps the rows as they are.
    func reopenPhotosThatPhotosReportedMissingOnce(at date: Date) -> Int?
    /// False after a SQLite operation failed or the store was closed. An empty read is safe to
    /// interpret as "drained" only while this remains true.
    func isOperational() -> Bool
    /// How many failures the store recorded so far, also the ones that its health check forgot since. The runner notes
    /// the count when a pass starts and compares it at every health guard of the pass, so a write or read that failed
    /// during the pass, also one of another reader of the same store, ends the pass as unknown (#1004). Every store
    /// implements it; a store that answers a constant switches that guard off.
    func recordedFailureCount() -> UInt64
    /// Makes every committed change survive a power loss. Returns false when that is not certain.
    func synchronizeToDisk() -> Bool
    /// Persists one row. The row survives a power loss once this returns true.
    @discardableResult
    func upsert(_ entry: UploadBackupSyncQueueEntry) -> Bool
    /// Persists one discovery chunk atomically. The rows survive a power loss once this returns true. The SQLite
    /// store reuses one statement and one transaction for the whole chunk.
    @discardableResult
    func upsertBatch(_ entries: [UploadBackupSyncQueueEntry]) -> Bool
    /// Conditional durable transition for an acknowledged missing-source check, and for the dismissal of a permanent
    /// failure: it writes `entry` only while the row still has `matchingState` and `matchingLastError` and holds no
    /// remote receipt. Nil means a failed write; false means the row changed or gained a remote receipt. Only the
    /// runner can release the saved reason.
    func updateDismissedSourceRecheck(
        _ entry: UploadBackupSyncQueueEntry, matchingState: UploadBackupSyncQueueState, matchingLastError: String?
    ) -> Bool?
    /// Puts a claimed row back exactly as `entry` was stored before the claim, while the row is still in `state`, the
    /// active state of its run and still holds a receipt exactly when `entry` does: same state, attempts, record and
    /// date, and its receipt stays. Observers hear of it as of the claim; the support trail records nothing, because
    /// nothing changed for the person (#1583). Nil means a failed write; false means the row moved on.
    func restoreClaimed(_ entry: UploadBackupSyncQueueEntry, whileIn state: UploadBackupSyncQueueState) -> Bool?
    /// The keyed read for a decision: found, absent, or unknown. A read that could not run (a closed store, a failed
    /// bind or statement, a row that does not decode) answers unknown and never proves the row absent (#1004). The
    /// store itself does not throw. A test double may throw a foreign error, a cancellation for example, and the
    /// callers let it propagate; only the callers that already ended such a read in their failure path catch it.
    func decisionEntry(
        for source: UploadSourceIdentity, revision: UploadBackupRevision
    ) throws -> StoreLookup<UploadBackupSyncQueueEntry>
    /// Every row of the given sources, from a complete read. Throws when the read cannot return a complete result.
    func decisionRows(kind: UploadSourceIdentity.Kind, identifiers: Set<String>) throws -> [UploadBackupQueueRowState]
    /// Bounded, strict scan of every row carrying durable remote-commit evidence, independent of
    /// queue state. A malformed non-null payload is an error, never ordinary no-receipt work.
    func entriesWithRemoteCommitReconciliation(limit: Int) throws -> [UploadBackupSyncQueueEntry]
    /// True when any row carries one of `states`. Throws `SQLiteStoreUnknownReadError` when the read could not run,
    /// so a caller never treats a failed read as "no such rows" (#1004).
    func containsAny(in states: [UploadBackupSyncQueueState]) throws -> Bool
    /// Atomically reserves runnable rows for one runner. Returned entries keep their pre-claim
    /// state so the runner can mirror progress accurately; the store has already moved them to an
    /// active state, so another runner cannot take the same work. Crash recovery demotes these
    /// active rows back to runnable via `requeueStaleActive`. Rows of a source in `excludedSources` (same kind and
    /// identifier, any resource or revision) stay unclaimed: the runner passes the sources it processes, because
    /// their rows can be runnable for a moment, for example while the paired video of an uploaded photo uploads.
    /// Nil means the claim failed and changed nothing; an empty claim is only an empty array. With `files`, a folder
    /// row that the filter does not admit stays unclaimed and unchanged (#1583).
    func claimRunnable(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?, deferringGraceVideos pass: UUID?
    ) -> [UploadBackupSyncQueueEntry]?
    /// The same claim for a background pass (#274): rows of photos in the loaded local read failure list come after all
    /// other runnable rows, and each claimed row says whether its photo is in that list. Without a loaded list the order
    /// is the one of `claimRunnable`, and every answer is `unknown`.
    func claimRunnableOrderingLocalReadFailuresLast(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?, deferringGraceVideos pass: UUID?
    ) -> [UploadBackupClaimedEntry]?
    /// Adds one video to the connection's temporary list for this pass. A new pass replaces the previous list.
    func deferGraceVideo(_ source: UploadSourceIdentity, pass: UUID) -> Bool
    /// Replaces the local read failure list that only background claims read. The list lives with this connection,
    /// never in the queue file. False leaves no list: the claims then keep the normal order.
    func loadLocalReadFailureHints(_ sources: [UploadSourceIdentity]) -> Bool
    /// Adds photos to a loaded list. False when no list is loaded or the write failed; a failed write drops the list.
    func addLocalReadFailureHints(_ sources: [UploadSourceIdentity]) -> Bool
    /// Drops the list: later background claims answer `unknown` until the next load.
    func dropLocalReadFailureHints()
    /// Nil means the write failed and changed nothing; the caller must not continue as if stale rows were requeued.
    @discardableResult
    func requeueStaleActive(before cutoff: Date, updatedAt: Date) -> Int?
    /// Makes every non-active retryable row immediately eligible for an explicit user retry.
    /// Terminal successes, respected remote deletions, and missing local sources are untouched.
    @discardableResult
    func makeRetryableWorkEligible(updatedAt: Date) -> Int
    /// Removes one source revision that no longer belongs to the local backup set. Local deletion
    /// is user intent, not a terminal backup failure.
    @discardableResult
    func remove(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool
    /// Removes a resolver-reported missing source and durably requests another catalog reconciliation.
    @discardableResult
    func removeMissingSource(source: UploadSourceIdentity, revision: UploadBackupRevision) -> Bool
    /// Monotonic count of missing Photo Library sources removed from this queue. Nil means a failed read.
    func missingSourceDiscardGeneration() -> Int64?
    /// Sources with a queue row outside `excludedStates`, across resources and revisions. Nil means a failed read.
    func sourcesWithEntries(
        _ sources: [UploadSourceIdentity], outside excludedStates: [UploadBackupSyncQueueState]
    ) -> Set<UploadSourceIdentity>?
    /// Inserts only sources without any queue row. Existing rows, including user decisions, stay untouched.
    @discardableResult
    func insertMissingSources(_ entries: [UploadBackupSyncQueueEntry]) -> Bool
    /// Removes the backed-up rows of every other revision of the source. An edit replaced its earlier upload, so a
    /// later return to an earlier revision, for example undoing the edit, must start as new work.
    @discardableResult
    func removeSettledRevisions(of source: UploadSourceIdentity, except revision: UploadBackupRevision) -> Bool
    /// Removes the rows of earlier revisions that ended without a backup (skipped as deleted, parked, or dismissed)
    /// once a later revision is backed up: the photo is in Proton Drive again, so they no longer ask or count.
    @discardableResult
    func removeUnsavedEarlierRevisions(
        of source: UploadSourceIdentity, through revision: UploadBackupRevision, except kept: UploadBackupRevision
    ) -> Bool
    /// Applies the same obsolete-revision rules to each successful entry in a scan batch.
    @discardableResult
    func removeUnsavedEarlierRevisions(of entries: [UploadBackupSyncQueueEntry]) -> Bool
    /// Removes every queued revision/resource for the supplied source identifiers. This is used by
    /// live catalog change delivery so a deletion also cancels work already claimed by the runner.
    @discardableResult
    func removeSources(kind: UploadSourceIdentity.Kind, identifiers: [String]) -> Int
    @discardableResult
    func updateState(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        state: UploadBackupSyncQueueState,
        attempts: Int?,
        lastError: String?,
        updatedAt: Date
    ) -> Bool
    /// Atomically records proof of an irreversible server commit before local manifest settlement.
    /// A runner claiming this row may only replay local reconciliation, never upload its bytes.
    @discardableResult
    func markNeedsRemoteReconciliation(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        reconciliation: UploadRemoteCommitReconciliation,
        lastError: String?,
        updatedAt: Date
    ) -> Bool
    /// Nil means the durable queue could not be read, not that it is empty (#1004).
    func summary() -> UploadBackupSyncQueueSummary?
    /// Photos per group, each counted once by its newest revision. Nil means the queue could not be read.
    func photoGroupCounts() -> BackupPhotoGroupCounts?
    /// Changes whenever any connection may have changed the queue file. Equal tokens mean an equal `summary()`.
    /// Nil means unknown; a caller then reads the queue again.
    func changeToken() -> UploadBackupSyncQueueChangeToken?
    /// Nil means the durable queue could not be read, not that it is empty (#1004).
    func count() -> Int?
    @discardableResult
    func setRuntimeIssue(_ issue: BackupIssueRecord?, for key: BackupRuntimeIssueKey) -> Bool
    /// The reads below are complete. Each throws `SQLiteStoreUnknownReadError` when the read could not run completely,
    /// so a caller never treats a failed read as "nothing waits" (#1004).
    ///
    /// Earliest persisted eligibility time for any runnable row outside `excludedSources` (same kind and identifier,
    /// as in `claimRunnable`). Retry delays survive process death, so a restarted runner can wait for due work
    /// instead of declaring the queue drained. With `files`, only rows that a claim with the same filter can take count.
    func decisionNextRunnableDate(
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?,
        deferringGraceVideos pass: UUID?
    ) throws -> Date?
    /// Earliest eligible or backoff row for status and scheduling. Unlike `claimRunnable`, this is ordered by
    /// eligibility rather than newest-photo execution priority.
    /// With `files`, only rows that a claim with the same filter can take count (#1583).
    func decisionEarliestRunnableEntry(
        admittingFiles files: BackupFileClaimFilter?
    ) throws -> UploadBackupSyncQueueEntry?
    func decisionEarliestEntry(in state: UploadBackupSyncQueueState) throws -> UploadBackupSyncQueueEntry?
    /// Rows currently in `state` whose `updatedAt` is older than `updatedBefore`, newest revision first and, for equal
    /// revisions, oldest update first. The runner uses this to find parked `blockedByDraft` rows whose re-check
    /// backoff elapsed. A row of `excludedSources` or a row that a claim with the same `files` filter refuses stays out
    /// of the read and out of its limit, so the first rows are rows that a claim can take.
    func decisionEntries(
        in state: UploadBackupSyncQueueState, updatedBefore: Date, limit: Int,
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?,
        deferringGraceVideos pass: UUID?
    ) throws -> [UploadBackupSyncQueueEntry]
    func decisionRuntimeIssue(for key: BackupRuntimeIssueKey) throws -> BackupIssueRecord?
    /// Streams the rows that keep the backup incomplete until `body` returns false; the store names the rows.
    /// `body` runs under the store's lock and must not call the store. After a throw the caller must discard every
    /// row it received.
    func decisionForEachProblemEntry(_ body: (UploadBackupSyncQueueEntry) -> Bool) throws
}

public extension UploadBackupSyncQueueStore {
    /// A store without the sweep reopens nothing; the caller keeps the rows as they are (#1607). Nil would say that
    /// a write failed and would fail every scan.
    func reopenPhotosThatPhotosCountedMissingOnce(at date: Date) -> Int? { 0 }

    /// A store without the read answers unknown, so a wrapper that does not forward it can never look like an empty
    /// queue. A handoff takeover then takes nothing over.
    func decisionRows(kind: UploadSourceIdentity.Kind, identifiers: Set<String>) throws -> [UploadBackupQueueRowState] {
        throw SQLiteStoreUnknownReadError()
    }

    /// A store without the sweep makes nothing due; the caller keeps the rows as they are (#1615). Nil would say
    /// that a write failed and would fail every scan.
    func reopenPhotosThatPhotosReportedMissingOnce(at date: Date) -> Int? { 0 }

    /// The stored issue of a queue-wide key as a typed answer (#1154): `found` holds the issue, `absent` says that a
    /// complete read found none, and `unknown` says that the read failed. A caller never takes an unknown answer for
    /// no issue.
    func runtimeIssueLookup(for key: BackupRuntimeIssueKey) -> StoreLookup<BackupIssueRecord> {
        StoreLookup(catching: { try decisionRuntimeIssue(for: key) })
    }

    /// Sources with any queue row, across resources and revisions. Nil means a failed read.
    func sourcesWithEntries(_ sources: [UploadSourceIdentity]) -> Set<UploadSourceIdentity>? {
        sourcesWithEntries(sources, outside: [])
    }

    func claimRunnable(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?
    ) -> [UploadBackupSyncQueueEntry]? {
        claimRunnable(
            limit: limit, claimedAt: claimedAt, excludingSourcesOf: excludedSources, admittingFiles: files,
            deferringGraceVideos: nil)
    }

    func claimRunnableOrderingLocalReadFailuresLast(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity],
        admittingFiles files: BackupFileClaimFilter?
    ) -> [UploadBackupClaimedEntry]? {
        claimRunnableOrderingLocalReadFailuresLast(
            limit: limit, claimedAt: claimedAt, excludingSourcesOf: excludedSources, admittingFiles: files,
            deferringGraceVideos: nil)
    }

    func decisionNextRunnableDate(
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?
    ) throws -> Date? {
        try decisionNextRunnableDate(
            excludingSourcesOf: excludedSources, admittingFiles: files, deferringGraceVideos: nil)
    }

    func claimRunnable(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity]
    ) -> [UploadBackupSyncQueueEntry]? {
        claimRunnable(limit: limit, claimedAt: claimedAt, excludingSourcesOf: excludedSources, admittingFiles: nil)
    }

    func claimRunnableOrderingLocalReadFailuresLast(
        limit: Int, claimedAt: Date, excludingSourcesOf excludedSources: [UploadSourceIdentity]
    ) -> [UploadBackupClaimedEntry]? {
        claimRunnableOrderingLocalReadFailuresLast(
            limit: limit, claimedAt: claimedAt, excludingSourcesOf: excludedSources, admittingFiles: nil)
    }

    func decisionNextRunnableDate(excludingSourcesOf excludedSources: [UploadSourceIdentity]) throws -> Date? {
        try decisionNextRunnableDate(excludingSourcesOf: excludedSources, admittingFiles: nil)
    }

    func decisionEarliestRunnableEntry() throws -> UploadBackupSyncQueueEntry? {
        try decisionEarliestRunnableEntry(admittingFiles: nil)
    }

    func decisionEntries(
        in state: UploadBackupSyncQueueState, updatedBefore: Date, limit: Int,
        excludingSourcesOf excludedSources: [UploadSourceIdentity], admittingFiles files: BackupFileClaimFilter?
    ) throws -> [UploadBackupSyncQueueEntry] {
        try decisionEntries(
            in: state, updatedBefore: updatedBefore, limit: limit, excludingSourcesOf: excludedSources,
            admittingFiles: files, deferringGraceVideos: nil)
    }

    func decisionEntries(
        in state: UploadBackupSyncQueueState, updatedBefore: Date, limit: Int
    ) throws -> [UploadBackupSyncQueueEntry] {
        try decisionEntries(
            in: state, updatedBefore: updatedBefore, limit: limit, excludingSourcesOf: [], admittingFiles: nil)
    }
}
