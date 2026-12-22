import Foundation

@testable import UploadCore

/// Forwards the ordinary catalog calls to `inner`; a conformer overrides the calls that a test changes. The naming
/// query and the burst-series calls stay out, so a conformer keeps the protocol defaults unless it answers them itself.
protocol ForwardingCatalogStore: PhotoLibraryCatalogStore {
    var inner: PhotoLibraryCatalogManifestStore { get }
}

extension ForwardingCatalogStore {
    func isOperational() -> Bool { inner.isOperational() }
    func entry(for localIdentifier: String) throws -> PhotoLibraryCatalogEntry? {
        try inner.entry(for: localIdentifier)
    }
    func presence(for localIdentifiers: [String]) -> PhotoLibraryCatalogPresence {
        inner.presence(for: localIdentifiers)
    }
    func presentEntries(afterLocalIdentifier: String?, limit: Int) -> PhotoLibraryCatalogPage? {
        inner.presentEntries(afterLocalIdentifier: afterLocalIdentifier, limit: limit)
    }
    func classifyBatch(_ entries: [PhotoLibraryCatalogEntry]) -> [PhotoLibraryCatalogChange] {
        inner.classifyBatch(entries)
    }
    func upsertBatch(_ entries: [PhotoLibraryCatalogEntry]) -> Bool { inner.upsertBatch(entries) }
    func markRemoved(_ identifiers: [String], removedAt: Date) -> PhotoLibraryCatalogMutationResult {
        inner.markRemoved(identifiers, removedAt: removedAt)
    }
    func sweepRemoved(notSeenAfter cutoff: Date, removedAt: Date) -> PhotoLibraryCatalogMutationResult {
        inner.sweepRemoved(notSeenAfter: cutoff, removedAt: removedAt)
    }
    func snapshot() -> PhotoLibraryCatalogSnapshot? { inner.snapshot() }
    func count() -> Int? { inner.count() }
    func hasCompletedFullScan() -> Bool { inner.hasCompletedFullScan() }
    func markFullScanOwed() -> Bool { inner.markFullScanOwed() }
    func synchronizeToDisk() -> Bool { inner.synchronizeToDisk() }
    func fullScanProgress() throws -> PhotoLibraryFullScanProgress? { try inner.fullScanProgress() }
    func recordFullScanProgress(_ progress: PhotoLibraryFullScanProgress) -> Bool {
        inner.recordFullScanProgress(progress)
    }
    func completeFullScan() -> Bool { inner.completeFullScan() }
    func clearFullScanResumePoint() -> Bool { inner.clearFullScanResumePoint() }
    func hasReconciledLateRenders() -> Bool { inner.hasReconciledLateRenders() }
    func markLateRendersReconciled() -> Bool { inner.markLateRendersReconciled() }
    func lateRenderSweepResumePoint() -> String? { inner.lateRenderSweepResumePoint() }
    func recordLateRenderSweepResumePoint(_ localIdentifier: String) -> Bool {
        inner.recordLateRenderSweepResumePoint(localIdentifier)
    }
    func reconciledMissingSourceGeneration() -> Int64? { inner.reconciledMissingSourceGeneration() }
    func missingSourceSweepProgress() -> PhotoLibraryMissingSourceSweepProgress? {
        inner.missingSourceSweepProgress()
    }
    func recordMissingSourceSweepProgress(_ progress: PhotoLibraryMissingSourceSweepProgress) -> Bool {
        inner.recordMissingSourceSweepProgress(progress)
    }
    func completeMissingSourceSweep(generation: Int64) -> Bool {
        inner.completeMissingSourceSweep(generation: generation)
    }
    func beginFullScanSnapshot(epochStart: Date) -> Bool { inner.beginFullScanSnapshot(epochStart: epochStart) }
    func appendFullScanSnapshotIdentifiers(_ identifiers: [String]) -> Bool {
        inner.appendFullScanSnapshotIdentifiers(identifiers)
    }
    func finishFullScanSnapshot() -> Bool { inner.finishFullScanSnapshot() }
    func fullScanSnapshotIdentifiers(startingAt position: Int, limit: Int) -> [String]? {
        inner.fullScanSnapshotIdentifiers(startingAt: position, limit: limit)
    }
    func fullScanSnapshotCount() -> Int? { inner.fullScanSnapshotCount() }
}

/// Counts the pages that it serves from a real catalog store. A test can also make `isOperational()` answer false
/// from a chosen call on.
final class PageCatalog: ForwardingCatalogStore, @unchecked Sendable {
    let inner: PhotoLibraryCatalogManifestStore
    private let lock = NSLock()
    private var metrics = (pages: 0, maximum: 0, main: false)
    private var operationalCalls = 0
    private var operationalFailure: Int?
    var pages: Int { lock.withLock { metrics.pages } }
    var maximumPageSize: Int { lock.withLock { metrics.maximum } }
    var usedMainThread: Bool { lock.withLock { metrics.main } }
    init(inner: PhotoLibraryCatalogManifestStore) { self.inner = inner }
    func presentEntries(afterLocalIdentifier: String?, limit: Int) -> PhotoLibraryCatalogPage? {
        let page = inner.presentEntries(afterLocalIdentifier: afterLocalIdentifier, limit: limit)
        lock.withLock {
            metrics.pages += 1
            if let page { metrics.maximum = max(metrics.maximum, page.entries.count) }
            metrics.main = metrics.main || Thread.isMainThread
        }
        return page
    }
    /// From this call of `isOperational()` on (1-based) the catalog answers false, whatever the store says.
    var failsOperationalFromCall: Int? {
        get { lock.withLock { operationalFailure } }
        set { lock.withLock { operationalFailure = newValue } }
    }
    func isOperational() -> Bool {
        let failing = lock.withLock {
            operationalCalls += 1
            return operationalFailure.map { operationalCalls >= $0 } ?? false
        }
        return !failing && inner.isOperational()
    }
}
