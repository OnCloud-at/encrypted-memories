import Foundation
import PhotosCore
import Synchronization

/// A runner event after the recorder captured its durable facts and cosmetic replacement state.
public enum PendingRuntimeEvent: Sendable, Equatable {
    case evidence(PendingUploadEvidence)
    case handoff(PendingHandoff, PendingHandoffOutcome)
    /// Handoffs that one batch recorded together.
    case handoffs([PendingRecordedHandoff])
    case progress(PendingSourceKey, UploadBackupRevision, step: Int?)
}

/// A handoff that the store wrote, with the answer of the write.
public struct PendingRecordedHandoff: Sendable, Equatable {
    public let handoff: PendingHandoff
    public let outcome: PendingHandoffOutcome

    public init(handoff: PendingHandoff, outcome: PendingHandoffOutcome) {
        self.handoff = handoff
        self.outcome = outcome
    }
}

/// The runner's event sink. It writes durable facts to the pending store synchronously, then forwards every
/// event to the coordinator without blocking the runner.
public final class PendingBackupEventRecorder: BackupItemEventSink, @unchecked Sendable {
    public let events: AsyncStream<PendingRuntimeEvent>
    private let continuation: AsyncStream<PendingRuntimeEvent>.Continuation
    private let store: any PendingBackupStore
    public let replacementLedger: PendingReplacementLedger
    private let replacementJournal: (any EditReplacementJournaling)?
    private let now: @Sendable () -> Date
    private let handoffCount = Mutex(0)

    /// Backup can start before the host attaches its grid. Keep only the checks still in progress
    /// for this account. A completed page is already in the queue when the grid opens.
    struct PhotoCheck {
        var additions: [UploadBackupAssetSnapshot]
        var metadata: [String: PendingPresentationMetadata]
        // A written page can still be on screen while the next page waits on a proof.
        // Keep its IDs observable until this batch releases its reservations.
        let observed: Set<String>

        mutating func remove(_ identifiers: Set<String>) {
            additions.removeAll { identifiers.contains($0.source.identifier) }
            metadata = metadata.filter { !identifiers.contains($0.key) }
        }
    }

    private struct Checks {
        weak var grid: PendingBackupCoordinator?
        var collecting: [UUID: Set<String>] = [:]
        var active: [UUID: PhotoCheck] = [:]
        var writing: [UUID: Set<String>] = [:]
        var deferred = Set<UUID>()
        var withdrawn: [String: UUID] = [:]
    }
    private let checks = Mutex(Checks())

    func attach(_ grid: PendingBackupCoordinator) -> [UUID: PhotoCheck] {
        checks.withLock {
            $0.grid = grid
            return $0.active
        }
    }

    func detach(_ grid: PendingBackupCoordinator) {
        checks.withLock {
            if $0.grid === grid { $0.grid = nil }
        }
    }

    /// Limit retained metadata after accounting for photos that cannot enter the grid.
    /// The grid repeats the decision against the current state when the group is complete.
    package func boundedAdditions(_ photos: [UploadBackupAssetSnapshot]) async -> [UploadBackupAssetSnapshot]? {
        let grid = checks.withLock { $0.grid }
        let limit = grid?.photoCheckLimit ?? PendingBackupCoordinator.Configuration().uncheckedAdmissionLimit
        guard photos.count > limit else { return photos }
        let eligible: [UploadBackupAssetSnapshot]
        if let grid {
            guard let checked = await grid.eligiblePhotoChecks(photos) else { return nil }
            eligible = checked
        } else {
            // Backup started before the host attached its grid.
            guard let exclusions = store.exclusions(kind: .photoLibraryAsset, among: photos.map(\.source.identifier))
            else { return nil }
            guard let saved = store.savedFromAppIdentifiers() else { return nil }
            let latest = store.latestHandoffsRead(for: photos.map { PendingSourceKey($0.source) })
            guard !exclusions.values.contains(.unreadable), !latest.values.contains(.unreadable),
                photos.allSatisfy({ latest[PendingSourceKey($0.source)] != nil })
            else { return nil }
            eligible = photos.filter {
                let key = PendingSourceKey($0.source)
                guard case .readable(nil)? = latest[key] else { return false }
                return exclusions[key.identifier] == nil && !saved.contains(key.identifier)
            }
        }
        return eligible.count <= limit ? eligible : nil
    }

    /// Register the fetch before local preflight can suspend. A later Photos notification
    /// must cover these photos even if the host has not yet attached its grid.
    package func collectPhotoCheck(_ batch: UUID, identifiers: [String]) {
        let keys = Set(identifiers)
        checks.withLock { $0.collecting[batch] = keys }
    }

    package var activePhotoChecks: [UUID: Set<String>] {
        checks.withLock { state in
            var groups = state.collecting
            for (batch, check) in state.active { groups[batch] = check.observed }
            return groups
        }
    }

    func isWithdrawn(_ key: PendingSourceKey) -> Bool {
        key.kind == .photoLibraryAsset && checks.withLock { $0.withdrawn[key.identifier] != nil }
    }

    /// A thumbnail lookup can discover a loss before the scanner does. A fetch that already
    /// owns this source may still write its old result. Only a later fetch can restore it.
    func notePhotoMiss(_ keys: [PendingSourceKey], from grid: PendingBackupCoordinator) {
        guard !keys.isEmpty else { return }
        checks.withLock { state in
            guard state.grid === grid else { return }
            for key in keys where state.withdrawn[key.identifier] == nil {
                let id = key.identifier
                let owner =
                    state.writing.first { $0.value.contains(id) }?.key
                    ?? state.collecting.first { $0.value.contains(id) }?.key
                state.withdrawn[id] = owner ?? UUID()
            }
        }
    }

    func defersAdmission(_ key: PendingSourceKey) -> Bool {
        key.kind == .photoLibraryAsset
            && checks.withLock { state in
                state.deferred.contains { state.writing[$0]?.contains(key.identifier) == true }
            }
    }

    /// The new grid counted the committed pages and the remaining previews together.
    func admitAfterAttachment(_ batch: UUID, to grid: PendingBackupCoordinator) -> Set<String>? {
        checks.withLock { state in
            guard state.grid === grid, state.deferred.remove(batch) != nil else { return nil }
            return state.writing[batch]
        }
    }

    /// A page can already have omitted a deleted source when the person restores it.
    /// Until the write finishes, a missing catalog row cannot settle that return.
    func awaitsCatalogWrite(_ key: PendingSourceKey) -> Bool {
        key.kind == .photoLibraryAsset
            && checks.withLock { state in
                state.collecting.values.contains { $0.contains(key.identifier) }
                    || state.writing.values.contains { $0.contains(key.identifier) }
            }
    }

    /// A newer fetch can withdraw a tentative photo while the older pass is still awaiting a proof.
    package func withdrawPhotoCheck(_ batch: UUID, missing: Set<String>) async {
        let grid = checks.withLock { state -> PendingBackupCoordinator? in
            guard state.active[batch] != nil || state.collecting[batch] != nil else { return nil }
            for id in missing { state.withdrawn[id] = batch }
            state.active[batch]?.remove(missing)
            return state.grid
        }
        await grid?.withdrawPhotoCheck(batch, missing: missing)
    }

    /// Reservations prevent a newer writer from observing the same photo until this one
    /// finishes. Only the next fetch can restore access, including for an unchanged revision.
    package func confirmPhotoAccess(_ batch: UUID?, present: [PhotoLibraryCatalogEntry]) async {
        let (grid, restored) = checks.withLock { state -> (PendingBackupCoordinator?, Set<String>) in
            guard !state.withdrawn.isEmpty else { return (nil, []) }
            var restored = Set<String>()
            for entry in present {
                let id = entry.localIdentifier
                if let original = state.withdrawn[id], original != batch {
                    state.withdrawn[id] = nil
                    restored.insert(id)
                }
            }
            return (state.grid, restored)
        }
        if !restored.isEmpty { await grid?.restorePhotoAccess(restored) }
    }

    package func beginPhotoCheck(
        _ batch: UUID, additions: [UploadBackupAssetSnapshot], metadata: [String: PendingPresentationMetadata],
        deferAdmission: Bool = false
    ) async {
        let grid = checks.withLock { state -> PendingBackupCoordinator? in
            state.writing[batch] = state.collecting.removeValue(forKey: batch)
            if deferAdmission { state.deferred.insert(batch) }
            guard !metadata.isEmpty else { return nil }
            state.active[batch] = PhotoCheck(additions: additions, metadata: metadata, observed: Set(metadata.keys))
            return state.grid
        }
        await grid?.beginPhotoCheck(batch, additions: additions, metadata: metadata)
    }

    package func endPhotoCheck(_ batch: UUID, written: Set<String> = []) async {
        let (grid, deferred) = checks.withLock { state in
            if written.isEmpty {
                state.collecting[batch] = nil
                state.active[batch] = nil
            } else {
                state.active[batch]?.remove(written)
            }
            let group = written.isEmpty ? state.writing.removeValue(forKey: batch) : nil
            return (state.grid, written.isEmpty && state.deferred.remove(batch) != nil ? group : nil)
        }
        await grid?.endPhotoCheck(batch, written: written, deferred: deferred)
    }

    /// Handoffs saved since launch. The backup pass logs the ones that it recorded.
    public var recordedHandoffs: Int { handoffCount.withLock { $0 } }

    public init(
        store: any PendingBackupStore,
        replacementLedger: PendingReplacementLedger = PendingReplacementLedger(),
        replacementJournal: (any EditReplacementJournaling)? = nil,
        now: @Sendable @escaping () -> Date = { Date() }
    ) {
        self.store = store
        self.now = now
        self.replacementLedger = replacementLedger
        self.replacementJournal = replacementJournal
        (events, continuation) = AsyncStream.makeStream(of: PendingRuntimeEvent.self, bufferingPolicy: .unbounded)
    }

    deinit { continuation.finish() }

    public func finish() { continuation.finish() }

    public func recordUploadEvidence(
        source: UploadSourceIdentity, revision: UploadBackupRevision, replaces: [PhotoUID] = []
    ) {
        let key = PendingSourceKey(source)
        let replaces = source.kind == .photoLibraryAsset && source.resource == .primary ? replaces : []
        guard store.recordUploadEvidence(key, revision: revision, at: now()) else { return }
        replacementLedger.record(key, revision: revision, replaces: replaces)
        let evidence =
            replacementLedger.evidence(for: key, revision: revision)
            ?? PendingUploadEvidence(key: key, revision: revision, replaces: nil)
        continuation.yield(.evidence(evidence))
    }

    public func settleUploadEvidence(
        source: UploadSourceIdentity, revision: UploadBackupRevision, retired: Set<String>
    ) {
        let key = PendingSourceKey(source)
        if let replaces = replacementLedger.settle(key, revision: revision, retired: retired) {
            continuation.yield(.evidence(PendingUploadEvidence(key: key, revision: revision, replaces: replaces)))
        }
    }

    @discardableResult
    public func recordHandoff(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        remote: PhotoUID,
        kind: PendingHandoffKind
    ) -> PendingHandoffOutcome {
        record(source: source, revision: revision, remote: remote, kind: kind, trashesExcluded: true)
    }

    public func recordFoundHandoff(
        source: UploadSourceIdentity, revision: UploadBackupRevision, remote: PhotoUID
    ) -> PendingHandoffOutcome {
        recordFoundHandoff(source: source, revision: revision, remote: remote, kind: .deduplicated)
    }

    public func recordFoundHandoff(
        source: UploadSourceIdentity,
        revision: UploadBackupRevision,
        remote: PhotoUID,
        kind: PendingHandoffKind
    ) -> PendingHandoffOutcome {
        record(source: source, revision: revision, remote: remote, kind: kind, trashesExcluded: false)
    }

    /// Writes the found handoffs in one transaction and tells the coordinator once. The store keeps the first time of a
    /// repeated upload record, so an uploaded handoff reads its stored time back, as `recordFoundHandoff` does. A read
    /// that fails answers `.failed` for that source only. A handoff of another kind equals the stored row as far as the
    /// stored precision of the time reaches (seconds since 1970 as a double).
    public func recordFoundHandoffs(_ found: [BackupFoundHandoff]) -> [PendingHandoffOutcome] {
        guard !found.isEmpty else { return [] }
        let createdAt = now()
        var handoffs = found.map {
            PendingHandoff(
                key: PendingSourceKey($0.source), revision: $0.revision, remote: $0.remote, kind: $0.kind,
                createdAt: createdAt)
        }
        var outcomes = store.recordFoundHandoffs(handoffs)
        for index in handoffs.indices where outcomes[index] != .failed && handoffs[index].kind == .uploaded {
            let handoff = handoffs[index]
            guard case .readable(let stored?) = store.handoffRead(for: handoff.key, revision: handoff.revision) else {
                outcomes[index] = .failed
                continue
            }
            handoffs[index] = PendingHandoff(
                key: handoff.key, revision: handoff.revision, remote: handoff.remote, kind: handoff.kind,
                createdAt: stored.createdAt)
        }
        var recorded: [PendingRecordedHandoff] = []
        for ((item, handoff), outcome) in zip(zip(found, handoffs), outcomes) where outcome != .failed {
            if item.source.resource == .primary {
                replacementLedger.recordHandoff(handoff) { [replacementJournal] in
                    // Without a journal nothing is superseded.
                    guard let replacementJournal else { return [] }
                    return replacementJournal.entry(for: item.source).allSuperseded
                }
            }
            recorded.append(PendingRecordedHandoff(handoff: handoff, outcome: outcome))
        }
        guard !recorded.isEmpty else { return outcomes }
        handoffCount.withLock { $0 += recorded.count }
        continuation.yield(.handoffs(recorded))
        return outcomes
    }

    private func record(
        source: UploadSourceIdentity, revision: UploadBackupRevision, remote: PhotoUID, kind: PendingHandoffKind,
        trashesExcluded: Bool
    ) -> PendingHandoffOutcome {
        var handoff = PendingHandoff(
            key: PendingSourceKey(source),
            revision: revision,
            remote: remote,
            kind: kind,
            createdAt: now()
        )
        let outcome = store.recordHandoff(handoff, trashesExcluded: trashesExcluded)
        guard outcome != .failed else { return outcome }
        // The store keeps the first time of a repeated upload record, and the coordinator orders by that time.
        guard case .readable(let stored?) = store.handoffRead(for: handoff.key, revision: revision) else {
            return .failed
        }
        if stored.createdAt != handoff.createdAt {
            handoff = PendingHandoff(
                key: handoff.key, revision: revision, remote: remote, kind: kind, createdAt: stored.createdAt)
        }
        if source.resource == .primary {
            replacementLedger.recordHandoff(handoff) { [replacementJournal] in
                // Without a journal nothing is superseded.
                guard let replacementJournal else { return [] }
                return replacementJournal.entry(for: source).allSuperseded
            }
        }
        handoffCount.withLock { $0 += 1 }
        continuation.yield(.handoff(handoff, outcome))
        return outcome
    }

    public func latestUnacknowledgedHandoffs(
        of sources: [UploadSourceIdentity]
    ) -> [UploadSourceIdentity: PendingHandoff] {
        guard !sources.isEmpty else { return [:] }
        let latest = store.latestHandoffs(for: sources.map(PendingSourceKey.init))
        var handoffs: [UploadSourceIdentity: PendingHandoff] = [:]
        for source in sources {
            guard let handoff = latest[PendingSourceKey(source)], !handoff.acknowledged else { continue }
            handoffs[source] = handoff
        }
        return handoffs
    }

    public func exclusion(of source: UploadSourceIdentity) -> BackupSourceExclusion? {
        store.exclusions(kind: source.kind, among: [source.identifier]).map { $0[source.identifier] ?? .included }
    }

    public func reportProgress(source: UploadSourceIdentity, revision: UploadBackupRevision, step: Int?) {
        continuation.yield(.progress(PendingSourceKey(source), revision, step: step))
    }
}
