import Foundation
import PhotosCore
import Synchronization

public struct UploadBackupAssetCandidate: Sendable, Equatable {
    public let snapshot: UploadBackupAssetSnapshot
    public let originalFilename: String
    public let byteCount: Int64?

    public init(snapshot: UploadBackupAssetSnapshot, originalFilename: String, byteCount: Int64? = nil) {
        self.snapshot = snapshot
        self.originalFilename = originalFilename
        self.byteCount = byteCount
    }
}

/// A candidate whose backed-up revision can lack a file that the asset lists now, such as a late rendered file.
public struct UploadBackupReopening: Sendable, Equatable {
    public let candidate: UploadBackupAssetCandidate
    /// The source under which a backup with the late file as main file keeps the former main file. Nil when the
    /// asset lists no such file.
    public let formerMain: UploadSourceIdentity?

    public init(candidate: UploadBackupAssetCandidate, formerMain: UploadSourceIdentity?) {
        self.candidate = candidate
        self.formerMain = formerMain
    }
}

public protocol UploadBackupAssetCatalog: Sendable {
    func candidates() -> AsyncThrowingStream<UploadBackupAssetCandidate, any Error>
}

/// The per-candidate enqueue seam. A scan driver that owns its own loop (the photo catalog sync)
/// depends on this rather than the concrete engine, so its ordering guarantees are testable.
public protocol UploadBackupCandidateEnqueueing: Sendable {
    @discardableResult
    func enqueue(_ candidate: UploadBackupAssetCandidate) async throws -> UploadBackupSyncScanResult
    @discardableResult
    func enqueueBatch(_ candidates: [UploadBackupAssetCandidate]) async throws -> UploadBackupSyncScanResult
    /// A read-only local check for the pending grid. It cannot authorize an upload.
    func localAdditions(_ candidates: [UploadBackupAssetCandidate]) async throws -> [UploadBackupAssetSnapshot]
    /// Re-opens the backed-up revision of each candidate, unless its backup already holds the file that the asset now
    /// lists. Returns the candidates whose revision is pending work. With `deferringWithoutRemoteProof`, a remote proof
    /// that cannot be read throws `UploadBackupRemoteProofUnavailable` and changes nothing; without it, the revisions
    /// that only the proof could settle re-open.
    @discardableResult
    func reopenBackedUpRevisions(
        _ reopenings: [UploadBackupReopening], deferringWithoutRemoteProof: Bool
    ) async throws -> [UploadBackupAssetCandidate]
    /// Requeues terminal missing rows for explicit Photos changes, even when their revision is unchanged.
    /// Dismissed missing rows retain their reason until the runner proves their bytes returned.
    func enqueueChangedMissingSources(_ candidates: [UploadBackupAssetCandidate]) async throws
    /// Local-only recovery. Complete states and sources with any queue row stay untouched.
    func enqueueMissingSources(_ candidates: [UploadBackupAssetCandidate]) async throws
    func missingSourceDiscardGeneration() async throws -> Int64
    /// Makes every queue row written so far survive a power loss. Returns false when that is not certain.
    func synchronizeQueueToDisk() async -> Bool
}

/// The remote proof could not be read, so revisions that only the proof can settle stay as they are for now.
public struct UploadBackupRemoteProofUnavailable: Error, Sendable {
    public init() {}
}

public extension UploadBackupCandidateEnqueueing {
    func localAdditions(_ candidates: [UploadBackupAssetCandidate]) async throws -> [UploadBackupAssetSnapshot] { [] }

    func enqueueChangedMissingSources(_ candidates: [UploadBackupAssetCandidate]) async throws {}

    func enqueueMissingSources(_ candidates: [UploadBackupAssetCandidate]) async throws {
        throw UploadError.internalFailure(.sourceRecoveryUnavailable)
    }
    func missingSourceDiscardGeneration() async throws -> Int64 {
        throw UploadError.internalFailure(.sourceRecoveryUnavailable)
    }

    @discardableResult
    func reopenBackedUpRevisions(
        _ reopenings: [UploadBackupReopening], deferringWithoutRemoteProof: Bool
    ) async throws -> [UploadBackupAssetCandidate] {
        []
    }

    @discardableResult
    func reopenBackedUpRevisions(_ reopenings: [UploadBackupReopening]) async throws -> [UploadBackupAssetCandidate] {
        try await reopenBackedUpRevisions(reopenings, deferringWithoutRemoteProof: false)
    }

    func enqueueBatch(_ candidates: [UploadBackupAssetCandidate]) async throws -> UploadBackupSyncScanResult {
        var result = UploadBackupSyncScanResult()
        for candidate in candidates {
            try Task.checkCancellation()
            result.merge(try await enqueue(candidate))
        }
        return result
    }
}

public struct UploadBackupSyncScanResult: Sendable, Equatable {
    public var scanned = 0
    public var alreadyBackedUp = 0
    public var queuedForWork = 0
    public var pendingResources = 0
    public var backendChecksRequired = 0

    public init() {}

    /// Folds a per-candidate delta into a running total (used when the loop is driven externally).
    public mutating func merge(_ delta: UploadBackupSyncScanResult) {
        scanned += delta.scanned
        alreadyBackedUp += delta.alreadyBackedUp
        queuedForWork += delta.queuedForWork
        pendingResources += delta.pendingResources
        backendChecksRequired += delta.backendChecksRequired
    }
}

/// Shared sync scanner. Platform adapters enumerate assets; this actor owns the safe local
/// decision and persistent queue update so iOS/iPadOS/macOS never fork backup semantics.
public actor UploadBackupSyncEngine: UploadBackupCandidateEnqueueing {
    private static let scanBatchSize = 128

    private let preflight: UploadBackupPreflightIndex
    private let queue: any UploadBackupSyncQueueStore
    private let remoteProofResolver: (any UploadIdentityResolving)?
    private let exclusions: (any UploadBackupExclusionFiltering)?
    /// Saves the handoff of a photo that a remote proof settles, like the runner does for its duplicate check.
    private let events: (any BackupItemEventSink)?
    private var beforeFirstEnqueue: (@Sendable () throws -> Void)?
    private let now: @Sendable () -> Date
    private nonisolated let settledCount = Mutex(0)

    /// Rows that settled as backed up when they were queued, since launch. The backup pass logs its share.
    public nonisolated var rowsSettledAtEnqueue: Int { settledCount.withLock { $0 } }

    public init(
        preflight: UploadBackupPreflightIndex,
        queue: any UploadBackupSyncQueueStore,
        remoteProofResolver: (any UploadIdentityResolving)? = nil,
        exclusions: (any UploadBackupExclusionFiltering)? = nil,
        events: (any BackupItemEventSink)? = nil,
        beforeFirstEnqueue: (@Sendable () throws -> Void)? = nil,
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        self.preflight = preflight
        self.queue = queue
        self.remoteProofResolver = remoteProofResolver
        self.exclusions = exclusions
        self.events = events
        self.beforeFirstEnqueue = beforeFirstEnqueue
        self.now = now
    }

    /// The scan, live changes and returns to backup use one engine. The first caller records
    /// whether the photo queue needs recovery before any of them can fill an empty queue.
    /// Keep the check on failure so the next caller cannot bypass it.
    package func prepareQueueForWrites() throws {
        try beforeFirstEnqueue?()
        beforeFirstEnqueue = nil
    }

    public func scan(_ catalog: any UploadBackupAssetCatalog) async throws -> UploadBackupSyncScanResult {
        try await scan(catalog, preservingReceiptsFor: [])
    }

    package func scan(
        _ catalog: any UploadBackupAssetCatalog, preservingReceiptsFor deferred: Set<PendingSourceKey>
    ) async throws -> UploadBackupSyncScanResult {
        var result = UploadBackupSyncScanResult()
        var batch: [UploadBackupAssetCandidate] = []
        batch.reserveCapacity(Self.scanBatchSize)
        var iterator = catalog.candidates().makeAsyncIterator()

        while true {
            let candidate: UploadBackupAssetCandidate?
            do {
                candidate = try await iterator.next()
            } catch {
                if !batch.isEmpty {
                    result.merge(try await enqueueBatch(batch))
                }
                throw error
            }
            guard let candidate else { break }

            try Task.checkCancellation()
            guard !deferred.contains(PendingSourceKey(candidate.snapshot.source)) else { continue }
            batch.append(candidate)
            if batch.count == Self.scanBatchSize {
                result.merge(try await enqueueBatch(batch))
                batch.removeAll(keepingCapacity: true)
            }
        }

        if !batch.isEmpty {
            result.merge(try await enqueueBatch(batch))
        }
        return result
    }

    /// Classifies one candidate against the preflight and durably records its queue row. The single
    /// safe decision + queue write, shared by `scan` and by callers that drive the loop themselves
    /// (the photo catalog sync interleaves this with its own persistence so the queue row is written
    /// before the catalog marks the asset seen). Returns the per-candidate result delta.
    @discardableResult
    public func enqueue(_ candidate: UploadBackupAssetCandidate) async throws -> UploadBackupSyncScanResult {
        try await enqueueBatch([candidate])
    }

    public func synchronizeQueueToDisk() -> Bool {
        queue.synchronizeToDisk()
    }

    public func localAdditions(
        _ candidates: [UploadBackupAssetCandidate]
    ) async throws -> [UploadBackupAssetSnapshot] {
        let included = try withoutExcludedSources(candidates)
        let fresh = try await preflight.newAssets(in: included.map(\.snapshot))
        guard !fresh.isEmpty else { return [] }
        let rows = try queue.decisionRows(
            kind: .photoLibraryAsset, identifiers: Set(fresh.map(\.source.identifier)))
        let existing = Set(rows.map(\.source))
        return fresh.filter { $0.source.kind == .photoLibraryAsset && !existing.contains($0.source) }
    }

    public func enqueueBatch(_ candidates: [UploadBackupAssetCandidate]) async throws -> UploadBackupSyncScanResult {
        try prepareQueueForWrites()
        // A photo the person deleted before upload stays out of the backup, also when a rescan offers it again.
        let included = try withoutExcludedSources(candidates)
        guard !included.isEmpty else { return UploadBackupSyncScanResult() }
        var candidates: [UploadBackupAssetCandidate] = []
        var result = UploadBackupSyncScanResult()
        let mayHaveDismissals = try readQueue {
            try queue.containsAny(in: [.dismissedFailure, .discovered, .checking])
        }
        guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
        for candidate in included {
            try Task.checkCancellation()
            if mayHaveDismissals {
                let row = try keyedRow(candidate.snapshot)
                guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
                if let row, row.isDismissedSourceRecheck || row.state == .dismissedFailure {
                    result.scanned += 1
                    if row.state == .dismissedFailure, row.source.kind == .photoLibraryAsset,
                        let reason = row.lastError, BackupIssueRecord.decode(reason)?.kind == .sourceMissing,
                        row.remoteCommitReconciliation == nil
                    {
                        var pending = row
                        pending.state = .discovered
                        pending.updatedAt = now()
                        guard
                            queue.updateDismissedSourceRecheck(
                                pending, matchingState: .dismissedFailure, matchingLastError: reason) != nil
                        else { throw Self.localStateError("Backup queue could not persist a source check") }
                    }
                    continue
                }
            }
            candidates.append(candidate)
        }
        guard !candidates.isEmpty else { return result }
        var decisions = try await preflight.classifyBatch(
            candidates.map(\.snapshot), requiresCurrentRemoteProof: remoteProofResolver != nil)
        try Task.checkCancellation()
        guard decisions.count == candidates.count else {
            throw UploadError.internalFailure(.preflightClassificationIncomplete)
        }

        var droppedProofs = Set<Int>()
        for (index, candidate) in candidates.enumerated() {
            let file = candidate.snapshot.source.kind == .fileURL
            let needsProof = remoteProofResolver != nil && decisions[index] == .alreadyBackedUp
            guard file || needsProof else { continue }
            let row = try keyedRow(candidate.snapshot)
            guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
            // A completion can reach the state store before its queue write. On replay it still needs proof.
            guard let row, row.state.isBackedUp else {
                if needsProof { decisions[index] = .needsBackendCheck(.unverifiedRemoteBackup) }
                continue
            }
            // A new export can keep the file's modification date. A restart can find preflight already pending.
            if file, let size = candidate.byteCount, let previous = row.byteCount, size != previous {
                decisions[index] = .pendingUpload(remainingResources: candidate.snapshot.resourceCount)
                guard row.remoteCommitReconciliation == nil,
                    try await reopenTerminalRow(row, of: candidate, isCurrent: { true }, restoresRecord: true)
                else {
                    result.scanned += 1
                    droppedProofs.insert(index)
                    continue
                }
            }
        }

        // A trusted external identity can prove an existing active remote compound before any
        // original bytes are requested. This is optional: a missing, stale, or unavailable remote
        // proof falls through to the normal SHA-1 + Proton duplicate path.
        var settledByProof = Set<Int>()
        var refusedProofs: [Int] = []
        if let remoteProofResolver {
            let identities: [UploadBackupExternalIdentity] = candidates.indices.compactMap {
                index -> UploadBackupExternalIdentity? in
                guard Self.remoteProofCanSettle(decisions[index]) else { return nil }
                return candidates[index].snapshot.externalIdentity
            }
            if !identities.isEmpty {
                let proofs: [UploadBackupExternalIdentity: UploadRemoteAssetIndexRecord]
                do {
                    proofs = try await remoteProofResolver.remoteAssetProofs(for: identities)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if UploadError.isCancellation(error) { throw error }
                    proofs = [:]
                }
                try Task.checkCancellation()
                if !proofs.isEmpty {
                    // A current proof and resource count can still match two different local sources.
                    let sourcesByIdentity = Dictionary(
                        grouping: candidates.compactMap {
                            candidate -> (UploadBackupExternalIdentity, UploadSourceIdentity)? in
                            let snapshot = candidate.snapshot
                            guard let identity = snapshot.externalIdentity,
                                proofs[identity]?.resourceCount == snapshot.resourceCount
                            else { return nil }
                            return (identity, snapshot.source)
                        }, by: \.0
                    ).mapValues { Set($0.map(\.1)) }
                    var provenSnapshots: [UploadBackupAssetSnapshot] = []
                    var provable: [Int] = []
                    var found: [BackupFoundHandoff] = []
                    for index in candidates.indices {
                        guard Self.remoteProofCanSettle(decisions[index]),
                            let identity = candidates[index].snapshot.externalIdentity,
                            sourcesByIdentity[identity]?.count == 1,
                            let proof = proofs[identity],
                            proof.externalIdentity == identity,
                            proof.resourceCount == candidates[index].snapshot.resourceCount
                        else {
                            continue
                        }
                        // The proof names the Proton photo (main link first). With a pending grid its handoff is
                        // saved before the row settles, so the grid keeps the photo until it is listed. A proof
                        // without a link and a handoff that cannot be saved leave the photo to the runner's checks.
                        // Without an event sink (album sync has no pending grid) the proof settles alone.
                        let snapshot = candidates[index].snapshot
                        if events != nil {
                            guard let link = proof.remoteLinkIDs.first else { continue }
                            found.append(
                                BackupFoundHandoff(
                                    source: snapshot.source, revision: snapshot.revision,
                                    remote: PhotoUID(volumeID: "", nodeID: link)))
                        }
                        provable.append(index)
                    }
                    // One write for the batch. An answer that is missing counts as a refusal.
                    let recorded = events?.recordFoundHandoffs(found)
                    for (position, index) in provable.enumerated() {
                        if let recorded {
                            guard recorded.indices.contains(position), recorded[position] != .failed else {
                                refusedProofs.append(index)
                                continue
                            }
                        }
                        decisions[index] = .alreadyBackedUp
                        settledByProof.insert(index)
                        provenSnapshots.append(candidates[index].snapshot)
                    }
                    try await preflight.markBackedUpBatch(provenSnapshots)
                    try Task.checkCancellation()
                }
            }
        }
        for index in refusedProofs {
            switch events?.exclusion(of: candidates[index].snapshot.source) {
            case .included?: break
            case .excluded?: droppedProofs.insert(index)
            case .unreadable?, nil:
                // Retry the catalog batch when the exclusion can be read.
                throw Self.localStateError("Backup source exclusion could not be read")
            }
        }
        try recordHandoffsOfLocalSettles(candidates, decisions: decisions, except: settledByProof)
        var entries: [UploadBackupSyncQueueEntry] = []
        entries.reserveCapacity(candidates.count)
        for (index, (candidate, decision)) in zip(candidates, decisions).enumerated()
        where !droppedProofs.contains(index) {
            let prepared = prepare(candidate, decision: decision)
            result.merge(prepared.delta)
            entries.append(prepared.entry)
        }
        try Task.checkCancellation()
        guard queue.upsertBatch(entries) else {
            throw Self.localStateError("Backup queue could not persist an asset batch")
        }
        let settled = entries.filter { $0.state == .alreadyBackedUp }
        settledCount.withLock { $0 += settled.count }
        try removeUnsavedEarlierRevisions(of: settled)
        return result
    }

    /// Carry a handoff across metadata revisions while each settled predecessor still names the same unlisted photo.
    /// A missing, acknowledged or different predecessor leaves that photo to the Proton listing.
    private func recordHandoffsOfLocalSettles(
        _ candidates: [UploadBackupAssetCandidate], decisions: [UploadBackupCheckDecision], except proven: Set<Int>
    ) throws {
        guard let events else { return }
        let settled = candidates.indices.filter { index in
            guard !proven.contains(index), case .alreadyBackedUp = decisions[index] else { return false }
            return true
        }
        guard !settled.isEmpty else { return }
        let handoffs = try events.latestUnacknowledgedHandoffs(of: settled.map { candidates[$0].snapshot.source })
        let withHandoff = settled.filter { handoffs[candidates[$0].snapshot.source] != nil }
        guard !withHandoff.isEmpty else { return }
        var rows: [UploadBackupQueueRowState] = []
        for (kind, indices) in Dictionary(grouping: withHandoff, by: { candidates[$0].snapshot.source.kind }) {
            let identifiers = Set(indices.map { candidates[$0].snapshot.source.identifier })
            rows += try queue.decisionRows(kind: kind, identifiers: identifiers)
        }
        let settledRowsBySource = Dictionary(grouping: rows.filter { $0.state.isBackedUp }, by: \.source)
        var found: [BackupFoundHandoff] = []
        var priorRevisions: [PendingSourceKey: Set<UploadBackupRevision>] = [:]
        for index in withHandoff {
            let snapshot = candidates[index].snapshot
            guard let handoff = handoffs[snapshot.source] else { continue }
            let settledRevisions = settledRowsBySource[snapshot.source, default: []].map(\.revision)
            guard !settledRevisions.isEmpty, !settledRevisions.contains(snapshot.revision) else { continue }
            // A crash can leave the inherited handoff ahead of its queue row. Its UID must still match each
            // settled revision with a handoff before the next revision can inherit it.
            let chain = Set(settledRevisions).union([handoff.revision])
            guard try events.canInheritHandoff(handoff, revisions: chain) else { continue }
            priorRevisions[handoff.key] = chain
            found.append(
                BackupFoundHandoff(
                    source: snapshot.source, revision: snapshot.revision, remote: handoff.remote, kind: handoff.kind))
        }
        let recorded = events.recordFoundHandoffs(found, inheriting: priorRevisions)
        guard recorded.count == found.count else { throw UploadError.internalFailure(.pendingHandoffNotSaved) }
        for (index, item) in found.enumerated() where recorded[index] == .failed {
            if events.exclusion(of: item.source) != .excluded {
                throw UploadError.internalFailure(.pendingHandoffNotSaved)
            }
        }
    }

    public func missingSourceDiscardGeneration() async throws -> Int64 {
        guard let generation = queue.missingSourceDiscardGeneration(), queue.isOperational() else {
            throw Self.localStateError("Backup queue could not be read")
        }
        return generation
    }

    /// The pending decision remains durable until a real pass rechecks this exact compound.
    public func reopenRestoredCompound(
        _ candidate: UploadBackupAssetCandidate, isCurrent: @Sendable () -> Bool
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard isCurrent() else { return false }
        guard let row = try keyedRow(candidate.snapshot) else {
            guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
            try await preflight.markPending(candidate.snapshot)
            return isCurrent()
        }
        guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
        guard row.state.isTerminalSuccess else {
            guard row.remoteCommitReconciliation == nil, !row.state.isActive else { return false }
            try await preflight.markPending(candidate.snapshot)
            return isCurrent()
        }
        return try await reopenTerminalRow(row, of: candidate, isCurrent: isCurrent, restoresRecord: false)
    }

    /// Reopens the settled row of exactly this revision for a new duplicate check, because Proton no longer shows the
    /// photo that settled it. A row that is not settled, holds an upload receipt or has a newer revision stays, and
    /// then the backup record of the revision stays as it was too: a pending record, for example one that a restore
    /// check left, stays pending.
    public func reopenSettledRow(
        _ candidate: UploadBackupAssetCandidate, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard isCurrent() else { return false }
        guard let row = try keyedRow(candidate.snapshot), row.state.isBackedUp, row.remoteCommitReconciliation == nil
        else {
            guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
            return false
        }
        return try await reopenTerminalRow(row, of: candidate, isCurrent: isCurrent, restoresRecord: true)
    }

    /// Marks the revision pending, then reopens exactly `row`: the runner can claim the reopened row at once and must
    /// not settle it from the backup record. With `restoresRecord`, a reopen that does not take effect marks the
    /// revision backed up again while its row is still settled, so nothing changes. The actor can run another call
    /// during an await, and that call may have reopened the row meanwhile: then the record stays pending.
    private func reopenTerminalRow(
        _ row: UploadBackupSyncQueueEntry, of candidate: UploadBackupAssetCandidate,
        isCurrent: @Sendable () -> Bool, restoresRecord: Bool
    ) async throws -> Bool {
        guard let reopen = queue.restoredCompoundReopener else {
            throw Self.localStateError("Backup queue does not support a restored compound recheck")
        }
        let invalidated = try await preflight.invalidateProof(candidate.snapshot, marksAbsentRevisionPending: true)
        var reopened: Bool? = false
        do {
            try Task.checkCancellation()
            if isCurrent() { reopened = reopen(row, now()) }
        } catch {
            if restoresRecord, isStillSettled(candidate) { try await preflight.restoreProof(invalidated) }
            throw error
        }
        if restoresRecord, reopened != true, isStillSettled(candidate) {
            try await preflight.restoreProof(invalidated)
        }
        guard let reopened else { throw Self.localStateError("Backup queue could not recheck a restored compound") }
        return reopened
    }

    /// The row of this revision is settled as backed up. An unreadable row counts as not settled, so its record stays
    /// pending and the next pass checks the photo once more.
    private func isStillSettled(_ candidate: UploadBackupAssetCandidate) -> Bool {
        guard let row = try? keyedRow(candidate.snapshot) else { return false }
        return row.state.isBackedUp && row.remoteCommitReconciliation == nil
    }

    public func enqueueChangedMissingSources(_ candidates: [UploadBackupAssetCandidate]) async throws {
        var missing: [UploadBackupAssetCandidate] = []
        for candidate in candidates {
            try Task.checkCancellation()
            let row = try keyedRow(candidate.snapshot)
            guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
            if row?.state == .sourceMissing || row?.state == .dismissedFailure { missing.append(candidate) }
        }
        if !missing.isEmpty { _ = try await enqueueBatch(missing) }
    }

    public func enqueueMissingSources(_ candidates: [UploadBackupAssetCandidate]) async throws {
        try prepareQueueForWrites()
        let included = try withoutExcludedSources(candidates)
        guard !included.isEmpty else { return }
        guard let existing = queue.sourcesWithEntries(included.map(\.snapshot.source)), queue.isOperational() else {
            throw Self.localStateError("Backup queue could not be read")
        }
        let missing = included.filter { !existing.contains($0.snapshot.source) }
        let decisions = try await preflight.classifyBatch(
            missing.map(\.snapshot), requiresCurrentRemoteProof: remoteProofResolver != nil)
        try Task.checkCancellation()
        guard decisions.count == missing.count else {
            throw UploadError.internalFailure(.preflightClassificationIncomplete)
        }
        let entries = zip(missing, decisions).compactMap { candidate, decision -> UploadBackupSyncQueueEntry? in
            if decision == .alreadyBackedUp {
                guard remoteProofResolver != nil else { return nil }
                return prepare(candidate, decision: .needsBackendCheck(.unverifiedRemoteBackup)).entry
            }
            return prepare(candidate, decision: decision).entry
        }
        // The conditional insert also protects a row added while the preflight actor was awaited.
        guard queue.insertMissingSources(entries) else {
            throw Self.localStateError("Backup queue could not persist missing sources")
        }
    }

    /// Requeues, once per store, every photo-library row whose stored record says Photos counted the photo as
    /// missing after its checks (#1607). Those rows ended before the backup could leave out an edit recipe that
    /// Photos cannot serve. Each reopened row starts its checks again, and a photo that Proton already holds, or
    /// whose bytes never return, settles through the ordinary runner path. A store without the sweep reopens
    /// nothing and answers 0. Throws when the queue could not persist the sweep.
    @discardableResult
    public func reopenPhotosThatPhotosCountedMissingSources() throws -> Int? {
        guard let reopened = queue.reopenPhotosThatPhotosCountedMissingOnce(at: now()),
            queue.isOperational()
        else { throw Self.localStateError("Backup queue could not be reopened") }
        return reopened
    }

    /// Makes, once per store, every photo-library row that ended or waits with the reason Photos reported a file
    /// missing due now, with the checks it used (#1615): an edit recipe that Photos lists without its file no longer
    /// needs every planned check, so the rows must not sit out their planned waits. A store without the sweep makes
    /// nothing due and answers 0. Throws when the queue could not persist the sweep.
    @discardableResult
    public func reopenPhotosThatPhotosReportedMissing() throws -> Int {
        guard let reopened = queue.reopenPhotosThatPhotosReportedMissingOnce(at: now()),
            queue.isOperational()
        else { throw Self.localStateError("Backup queue could not be reopened") }
        return reopened
    }

    /// A complete revision becomes pending work again; its settled queue row goes away, so the next `enqueueBatch`
    /// queues the upload. A revision whose backup already holds the late file as main file, or that has no state,
    /// keeps the usual classification. So does a revision that the remote proof settled on this device and still
    /// settles.
    @discardableResult
    public func reopenBackedUpRevisions(
        _ reopenings: [UploadBackupReopening], deferringWithoutRemoteProof: Bool
    ) async throws -> [UploadBackupAssetCandidate] {
        var pending: [UploadBackupAssetCandidate] = []
        let kept = Set(try withoutExcludedSources(reopenings.map(\.candidate)).map(\.snapshot.source))
        let offered = reopenings.filter { kept.contains($0.candidate.snapshot.source) }
        let proven = try await settledByRemoteProof(offered, deferringWithoutProof: deferringWithoutRemoteProof)
        for reopening in offered {
            let snapshot = reopening.candidate.snapshot
            if proven.contains(snapshot.source) { continue }
            if await backupHoldsLateMain(snapshot.source, formerMain: reopening.formerMain) { continue }
            try Task.checkCancellation()
            _ = try keyedRow(snapshot)
            guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
            guard try await preflight.reopen(snapshot) else { continue }
            pending.append(reopening.candidate)
            try Task.checkCancellation()
            let row = try keyedRow(snapshot)
            guard queue.isOperational() else { throw Self.localStateError("Backup queue could not be read") }
            guard let row, row.state.isBackedUp else { continue }
            guard queue.remove(source: snapshot.source, revision: snapshot.revision) else {
                throw Self.localStateError("Backup queue could not re-open an asset")
            }
        }
        return pending
    }

    /// The manifest proves that the backup holds the late file as main file: the main file has a proven upload, and
    /// the former main file, which such a backup keeps as a related file, has other bytes. A backup with the former
    /// main file as main file has no such related record, or the same bytes in both records. Without proof, the
    /// revision re-opens; the duplicate check then keeps an upload that is already there.
    private func backupHoldsLateMain(_ source: UploadSourceIdentity, formerMain: UploadSourceIdentity?) async -> Bool {
        guard let remoteProofResolver, let formerMain,
            let main = await remoteProofResolver.identityRecord(for: source), main.provesUpload,
            let former = await remoteProofResolver.identityRecord(for: formerMain)
        else {
            return false
        }
        return former.sha1Hex != main.sha1Hex
    }

    /// The sources whose complete revision the remote proof settles. A revision qualifies when this device holds no
    /// manifest record for its former main file: such a record marks a backup with the late file as main file that
    /// this device made, which `backupHoldsLateMain` checks. A record for the main file alone, such as the unedited
    /// original hashed before another device uploaded the edit, does not tell what the backup holds. The proof counts
    /// the files of the backup, so a backup without the late file settles nothing. An identity that two photos share
    /// proves neither. When the proof cannot be read, `deferringWithoutProof` throws
    /// `UploadBackupRemoteProofUnavailable` before anything changes; otherwise those revisions re-open as usual.
    private func settledByRemoteProof(
        _ reopenings: [UploadBackupReopening], deferringWithoutProof: Bool
    ) async throws -> Set<UploadSourceIdentity> {
        guard let remoteProofResolver, !reopenings.isEmpty else { return [] }
        let complete = try await preflight.completeStates(reopenings.map(\.candidate.snapshot))
        var unhashed: [UploadBackupExternalIdentity: [UploadBackupAssetSnapshot]] = [:]
        for (reopening, isComplete) in zip(reopenings, complete) where isComplete {
            try Task.checkCancellation()
            let snapshot = reopening.candidate.snapshot
            guard let identity = snapshot.externalIdentity else { continue }
            if let formerMain = reopening.formerMain, await remoteProofResolver.identityRecord(for: formerMain) != nil {
                continue
            }
            unhashed[identity, default: []].append(snapshot)
        }
        guard !unhashed.isEmpty else { return [] }
        let proofs: [UploadBackupExternalIdentity: UploadRemoteAssetIndexRecord]
        do {
            proofs = try await remoteProofResolver.remoteAssetProofs(for: Array(unhashed.keys))
        } catch {
            // A cancelled index build ends the lookup with a cancellation error even when this pass goes on.
            if Task.isCancelled { throw CancellationError() }
            if !(error is CancellationError), UploadError.isCancellation(error) { throw error }
            if deferringWithoutProof { throw UploadBackupRemoteProofUnavailable() }
            return []
        }
        try Task.checkCancellation()
        var proven: Set<UploadSourceIdentity> = []
        for (identity, snapshots) in unhashed {
            guard snapshots.count == 1, let snapshot = snapshots.first,
                let proof = proofs[identity], proof.externalIdentity == identity,
                proof.resourceCount == snapshot.resourceCount
            else { continue }
            proven.insert(snapshot.source)
        }
        return proven
    }

    private func prepare(
        _ candidate: UploadBackupAssetCandidate,
        decision: UploadBackupCheckDecision
    ) -> (delta: UploadBackupSyncScanResult, entry: UploadBackupSyncQueueEntry) {
        var delta = UploadBackupSyncScanResult()
        delta.scanned = 1
        let state: UploadBackupSyncQueueState
        switch decision {
        case .alreadyBackedUp:
            delta.alreadyBackedUp = 1
            state = .alreadyBackedUp

        case .pendingUpload(let remainingResources):
            delta.pendingResources = remainingResources
            delta.queuedForWork = 1
            state = .queuedForUpload

        case .newAsset:
            delta.queuedForWork = 1
            state = .discovered

        case .needsBackendCheck:
            delta.backendChecksRequired = 1
            delta.queuedForWork = 1
            state = .checking
        }
        return (delta, entry(for: candidate, state: state))
    }

    /// A remote proof settles a photo that this device knows nothing about. A pending state record means
    /// unfinished work for this exact revision, such as an earlier photo that still waits for its replacement;
    /// the uploaded files alone do not finish that.
    private static func remoteProofCanSettle(_ decision: UploadBackupCheckDecision) -> Bool {
        switch decision {
        case .alreadyBackedUp, .pendingUpload: false
        case .newAsset, .needsBackendCheck: true
        }
    }

    private func withoutExcludedSources(
        _ candidates: [UploadBackupAssetCandidate]
    ) throws -> [UploadBackupAssetCandidate] {
        guard let exclusions, !candidates.isEmpty else { return candidates }
        var answers: [UploadSourceIdentity.Kind: [String: BackupSourceExclusion]] = [:]
        for kind in Set(candidates.map(\.snapshot.source.kind)) {
            let identifiers = candidates.filter { $0.snapshot.source.kind == kind }.map(\.snapshot.source.identifier)
            guard let kindAnswers = exclusions.exclusions(kind: kind, among: identifiers) else {
                throw UploadError.internalFailure(.exclusionsUnavailable)
            }
            answers[kind] = kindAnswers
        }
        // A photo whose pending row this build cannot read is queued like an included one; the runner lets it wait
        // before its file is read, so no scan, reopening or repair loses it (#982).
        return candidates.filter { candidate in
            answers[candidate.snapshot.source.kind]?[candidate.snapshot.source.identifier] != .excluded
        }
    }

    public func markCompleted(_ candidate: UploadBackupAssetCandidate) async throws {
        try await preflight.markBackedUp(candidate.snapshot)
        try Task.checkCancellation()
        let completed = entry(for: candidate, state: .completed)
        guard queue.upsert(completed) else {
            throw Self.localStateError("Backup queue could not persist completion")
        }
        try removeUnsavedEarlierRevisions(of: [completed])
    }

    private func removeUnsavedEarlierRevisions(of entries: [UploadBackupSyncQueueEntry]) throws {
        for start in stride(from: 0, to: entries.count, by: Self.scanBatchSize) {
            let batch = Array(entries[start..<min(start + Self.scanBatchSize, entries.count)])
            guard queue.removeUnsavedEarlierRevisions(of: batch) else {
                throw Self.localStateError("Backup queue could not remove obsolete failures")
            }
        }
    }

    /// The row of a snapshot, nil when it is absent. An unknown read stops the decision with the local-state error.
    private func keyedRow(_ snapshot: UploadBackupAssetSnapshot) throws -> UploadBackupSyncQueueEntry? {
        switch try queue.decisionEntry(for: snapshot.source, revision: snapshot.revision) {
        case .found(let row): return row
        case .absent: return nil
        case .unknown: throw Self.localStateError("Backup queue could not be read")
        }
    }

    private func readQueue<Value>(_ read: () throws -> Value) throws -> Value {
        do {
            return try read()
        } catch is SQLiteStoreUnknownReadError {
            throw Self.localStateError("Backup queue could not be read")
        }
    }

    private static func localStateError(_ diagnostic: StaticString) -> UploadError {
        PhotoDiagnostics.shared.increment("backup.queue.localStateUnavailable")
        PhotoDiagnostics.shared.emitDebug("BackupSync", ["error": String(describing: diagnostic)])
        return .internalFailure(.localStateUnavailable)
    }

    private func entry(
        for candidate: UploadBackupAssetCandidate,
        state: UploadBackupSyncQueueState
    ) -> UploadBackupSyncQueueEntry {
        UploadBackupSyncQueueEntry(
            source: candidate.snapshot.source,
            revision: candidate.snapshot.revision,
            originalFilename: candidate.originalFilename,
            byteCount: candidate.byteCount,
            state: state,
            updatedAt: now()
        )
    }
}
