import Foundation
import PhotosCore

@testable import MLSearchCore

public final class InMemoryMLDerivedPipelineStore: MLDerivedPipelineStore, @unchecked Sendable {
    @TaskLocal static var enqueueFails = false
    private enum State: Equatable {
        case pending
        case completed
        case skipped(MLPipelineSkipReason)
        case permanentFailure(MLPipelineFailureReason)
        case retry(Date)
    }

    private struct Key: Hashable {
        let accountIdentifier: String
        let namespace: String
        let uid: PhotoUID
    }

    private struct Record {
        var asset: MLPipelineAssetRevision
        let artifact: MLDerivedArtifactIdentity
        var state: State
        var attempts: Int
        var output: MLDerivedPipelineOutput?
    }

    private let lock = NSLock()
    private var records: [Key: Record] = [:]
    private var generations: [String: UInt64] = [:]
    private var enqueued = 0
    private var planned = 0

    /// Assets that callers submitted, also the ones that the store knew already.
    var enqueuedAssetCount: Int { lock.withLock { enqueued } }
    /// Work items that `nextWorkBatch` returned.
    var plannedItemCount: Int { lock.withLock { planned } }

    public init() {}

    @discardableResult
    public func enqueue(_ assets: [MLPipelineAssetRevision], for key: MLPipelineExecutionKey) -> Bool {
        guard !Self.enqueueFails else { return false }
        return lock.withLock {
            enqueued += assets.count
            let existingArtifacts = Set(
                records.compactMap { storedKey, record in
                    storedKey.accountIdentifier == key.accountIdentifier
                        && record.artifact.pipelineID == key.pipelineID
                        ? record.artifact
                        : nil
                })
            let staleArtifacts = MLDerivedArtifactInvalidationPolicy.staleArtifacts(
                existing: existingArtifacts,
                current: key.artifacts
            )
            let obsoleteKeys = records.compactMap { storedKey, record in
                storedKey.accountIdentifier == key.accountIdentifier
                    && staleArtifacts.contains(record.artifact)
                    ? storedKey
                    : nil
            }
            for obsoleteKey in obsoleteKeys { records.removeValue(forKey: obsoleteKey) }
            var changed = !obsoleteKeys.isEmpty
            for asset in Set(assets) {
                for artifact in key.artifacts {
                    let recordKey = Key(
                        accountIdentifier: key.accountIdentifier,
                        namespace: artifact.stableNamespace,
                        uid: asset.uid
                    )
                    if var record = records[recordKey] {
                        guard record.asset.sourceRevision != asset.sourceRevision else { continue }
                        record.asset = asset
                        record.state = .pending
                        record.attempts = 0
                        record.output = nil
                        records[recordKey] = record
                    } else {
                        records[recordKey] = Record(
                            asset: asset,
                            artifact: artifact,
                            state: .pending,
                            attempts: 0,
                            output: nil
                        )
                    }
                    changed = true
                }
            }
            if changed { bumpGeneration(key) }
            return true
        }
    }

    public func nextWorkBatch(
        for key: MLPipelineExecutionKey,
        limit: Int,
        now: Date
    ) throws -> [MLDerivedPipelineWorkItem] {
        guard limit > 0 else { return [] }
        return lock.withLock {
            let batch = records.compactMap { storedKey, record -> MLDerivedPipelineWorkItem? in
                guard storedKey.accountIdentifier == key.accountIdentifier,
                    key.artifacts.contains(record.artifact)
                else { return nil }
                switch record.state {
                case .pending: break
                case .retry(let retryAt) where retryAt <= now: break
                default: return nil
                }
                return MLDerivedPipelineWorkItem(
                    asset: record.asset,
                    artifact: record.artifact,
                    attempts: record.attempts
                )
            }
            .sorted(by: Self.workOrder)
            .prefix(limit)
            planned += batch.count
            return Array(batch)
        }
    }

    @discardableResult
    public func commit(
        _ results: [MLPipelineStageResult],
        for key: MLPipelineExecutionKey,
        now: Date
    ) -> Bool {
        lock.withLock {
            var changed = false
            for result in results {
                let work = result.workItem
                guard key.artifacts.contains(work.artifact) else { continue }
                let recordKey = Key(
                    accountIdentifier: key.accountIdentifier,
                    namespace: work.artifact.stableNamespace,
                    uid: work.asset.uid
                )
                guard var record = records[recordKey], record.asset == work.asset else { continue }
                switch result.outcome {
                case .completed(let output):
                    record.state = .completed
                    record.output = output
                case .completedEmpty:
                    record.state = .completed
                    record.output = nil
                case .skipped(let reason):
                    record.state = .skipped(reason)
                    record.output = nil
                case .deferred(_, let retryAfter):
                    record.state = .retry(retryAfter ?? now)
                    record.output = nil
                case .retryableFailure(_, let retryAfter):
                    record.state = .retry(retryAfter ?? now)
                    record.output = nil
                case .permanentInputFailure(let reason):
                    record.state = .permanentFailure(reason)
                    record.output = nil
                case .cancelled, .suspended:
                    continue
                }
                if result.outcome.consumesAttempt { record.attempts += 1 }
                records[recordKey] = record
                changed = true
            }
            if changed { bumpGeneration(key) }
            return true
        }
    }

    public func progress(for key: MLPipelineExecutionKey) throws -> MLDerivedPipelineProgress {
        lock.withLock {
            var completed = 0
            var skipped = 0
            var permanent = 0
            var retry = 0
            var total = 0
            var unavailableAssets = Set<PhotoUID>()
            for (storedKey, record) in records
            where storedKey.accountIdentifier == key.accountIdentifier && key.artifacts.contains(record.artifact) {
                total += 1
                switch record.state {
                case .completed: completed += 1
                case .skipped: skipped += 1
                case .permanentFailure:
                    permanent += 1
                    unavailableAssets.insert(record.asset.uid)
                case .retry: retry += 1
                case .pending: break
                }
            }
            return MLDerivedPipelineProgress(
                total: total,
                completed: completed,
                skipped: skipped,
                permanentFailure: permanent,
                retryPending: retry,
                unavailableAssets: unavailableAssets.count,
                generation: generations[generationKey(key)] ?? 0
            )
        }
    }

    public func unavailableAssetUIDs(for key: MLPipelineExecutionKey) -> Set<PhotoUID> {
        lock.withLock {
            Set(
                records.compactMap { storedKey, record in
                    guard storedKey.accountIdentifier == key.accountIdentifier,
                        key.artifacts.contains(record.artifact),
                        case .permanentFailure = record.state
                    else { return nil }
                    return record.asset.uid
                })
        }
    }

    /// The smart collection tests use the SQLite store.
    public func wordCount(
        for uid: PhotoUID, artifact: MLDerivedArtifactIdentity, accountIdentifier: String
    ) throws -> Int? {
        throw MLDerivedPipelineStoreError.storageUnavailable
    }

    public func stageResults(
        for artifact: MLDerivedArtifactIdentity, accountIdentifier: String
    ) throws -> MLDerivedStageResults? {
        throw MLDerivedPipelineStoreError.storageUnavailable
    }

    public func output(
        for uid: PhotoUID,
        artifact: MLDerivedArtifactIdentity,
        accountIdentifier: String
    ) -> MLDerivedPipelineOutput? {
        lock.withLock {
            records[
                Key(
                    accountIdentifier: accountIdentifier,
                    namespace: artifact.stableNamespace,
                    uid: uid
                )]?.output
        }
    }

    public func search(
        normalizedTokens: [String],
        in key: MLPipelineExecutionKey,
        limit: Int
    ) -> [MLDerivedSearchHit] {
        let query = Set(normalizedTokens.filter { !$0.isEmpty })
        guard !query.isEmpty, limit > 0 else { return [] }
        return lock.withLock {
            var indexedTokens: [PhotoUID: Set<String>] = [:]
            for (storedKey, record) in records
            where storedKey.accountIdentifier == key.accountIdentifier && key.artifacts.contains(record.artifact) {
                guard case .completed = record.state, let output = record.output else { continue }
                indexedTokens[record.asset.uid, default: []].formUnion(output.normalizedSearchTokens)
            }
            return indexedTokens.compactMap { uid, tokens in
                query.isSubset(of: tokens)
                    ? MLDerivedSearchHit(uid: uid, matchedTokenCount: query.count)
                    : nil
            }
            .sorted { Self.uidOrder($0.uid, $1.uid) }
            .prefix(limit)
            .map { $0 }
        }
    }

    public func hasIndexedEntries(for key: MLPipelineExecutionKey) -> Bool {
        lock.withLock {
            records.contains { storedKey, record in
                storedKey.accountIdentifier == key.accountIdentifier
                    && key.artifacts.contains(record.artifact)
                    && record.state == .completed
                    && !(record.output?.normalizedSearchTokens.isEmpty ?? true)
            }
        }
    }

    @discardableResult
    public func reconcile(liveUIDs: Set<PhotoUID>, for key: MLPipelineExecutionKey) -> Bool {
        lock.withLock {
            let staleKeys = records.compactMap { storedKey, record in
                storedKey.accountIdentifier == key.accountIdentifier
                    && key.artifacts.contains(record.artifact)
                    && !liveUIDs.contains(storedKey.uid)
                    ? storedKey
                    : nil
            }
            guard !staleKeys.isEmpty else { return true }
            for staleKey in staleKeys { records.removeValue(forKey: staleKey) }
            bumpGeneration(key)
            return true
        }
    }

    public func purge(artifact: MLDerivedArtifactIdentity, accountIdentifier: String) {
        lock.withLock {
            records = records.filter {
                $0.key.accountIdentifier != accountIdentifier || $0.value.artifact != artifact
            }
        }
    }

    public func purge(pipelineID: MLPipelineID, accountIdentifier: String) {
        lock.withLock {
            records = records.filter {
                $0.key.accountIdentifier != accountIdentifier || $0.value.artifact.pipelineID != pipelineID
            }
        }
    }

    private func bumpGeneration(_ key: MLPipelineExecutionKey) {
        generations[generationKey(key), default: 0] &+= 1
    }

    private func generationKey(_ key: MLPipelineExecutionKey) -> String {
        let namespaces = key.artifacts.map(\.stableNamespace).sorted().joined(separator: "|")
        return "\(key.accountIdentifier)|\(key.pipelineID.rawValue)|\(key.schemaVersion)|\(namespaces)"
    }

    private static func workOrder(_ lhs: MLDerivedPipelineWorkItem, _ rhs: MLDerivedPipelineWorkItem) -> Bool {
        if lhs.asset.uid != rhs.asset.uid { return uidOrder(lhs.asset.uid, rhs.asset.uid) }
        return lhs.artifact.stableNamespace < rhs.artifact.stableNamespace
    }

    private static func uidOrder(_ lhs: PhotoUID, _ rhs: PhotoUID) -> Bool {
        lhs.volumeID != rhs.volumeID ? lhs.volumeID < rhs.volumeID : lhs.nodeID < rhs.nodeID
    }
}
