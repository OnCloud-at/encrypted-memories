import Foundation
import PhotosCore

public enum MLIndexStoreReadError: Error, Equatable, Sendable {
    case storageUnavailable
}

/// Batched persistence boundary for ML embeddings and failure state. Keys are
/// `(PhotoUID, MLModelDescriptor)`, writes are first-write-wins, and reads are deterministic.
public protocol MLIndexStore: Sendable {
    /// Insert embeddings for a single model epoch. Idempotent per `(uid, descriptor)`;
    /// first write wins. A present embedding clears failure state for the same key in the
    /// same operation. Dimension-mismatched records are rejected (`permanentFailure`).
    @discardableResult
    func upsert(_ records: [MLEmbeddingRecord]) -> MLIndexBatchReport

    /// Bulk membership check for a model epoch. Returns the subset of `uids` already indexed.
    /// Must not load vectors or scan other epochs.
    func indexedUIDs(for descriptor: MLModelDescriptor, from uids: [PhotoUID]) throws -> Set<PhotoUID>

    /// Reconciles one authoritative inventory. After the first session-local baseline, callers pass
    /// the last successfully reconciled inventory so stores can remove only the exact delta.
    @discardableResult
    func reconcileTrackedUIDs(
        currentAuthoritativeUIDs: [PhotoUID],
        previousAuthoritativeUIDs: [PhotoUID]?,
        descriptor: MLModelDescriptor
    ) -> Bool

    /// The stored vector of one asset in one model epoch. Nil when the asset has none or its row is not readable.
    func vector(for uid: PhotoUID, descriptor: MLModelDescriptor) throws -> ContiguousArray<Float32>?

    /// Visit deterministic, bounded query blocks for one model epoch.
    ///
    /// Stores must keep each block bounded independently of epoch size.
    /// A storage failure throws even if earlier blocks were delivered. Callers must discard partial results.
    func forEachVectorBlock(
        for descriptor: MLModelDescriptor,
        maximumRows: Int, shouldContinue: () -> Bool,
        _ body: (MLVectorBlock) throws -> Void
    ) throws

    /// Remove embeddings and failure state for multiple assets in one durable operation.
    /// Implementations must bump the vector generation at most once for the batch.
    func remove(uids: [PhotoUID], descriptor: MLModelDescriptor)

    /// Atomically drops every embedding and failure record for a model epoch. Callers may retire
    /// external model state only after this returns `true`.
    @discardableResult
    func removeAll(for descriptor: MLModelDescriptor) -> Bool

    /// Total record count for a model epoch.
    func count(for descriptor: MLModelDescriptor) -> Int

    /// Monotonic epoch generation. Callers use it to detect that an epoch's vectors changed.
    func generation(for descriptor: MLModelDescriptor) -> UInt64

    /// Persist retry/permanent failure state independently from embeddings.
    @discardableResult
    func recordFailures(_ records: [MLIndexFailureRecord]) -> Bool
    func failureRecords(
        for descriptor: MLModelDescriptor, from uids: [PhotoUID]
    ) throws -> [PhotoUID: MLIndexFailureRecord]
}

extension MLIndexStore {
    public func forEachVectorBlock(
        for descriptor: MLModelDescriptor, maximumRows: Int, _ body: (MLVectorBlock) throws -> Void
    ) throws {
        try forEachVectorBlock(for: descriptor, maximumRows: maximumRows, shouldContinue: { true }, body)
    }

    public func coverage(for descriptor: MLModelDescriptor, allAssets: [PhotoUID]) throws -> MLIndexCoverage {
        let uniqueAssets = Array(Set(allAssets))
        let indexed = try indexedUIDs(for: descriptor, from: uniqueAssets)
        let failures = try failureRecords(for: descriptor, from: uniqueAssets)
        let permanent = failures.values.reduce(into: 0) { count, failure in
            if failure.kind == .permanent, !indexed.contains(failure.uid) { count += 1 }
        }
        return MLIndexCoverage(total: uniqueAssets.count, indexed: indexed.count, permanentlyUnindexable: permanent)
    }
}
