import Foundation
import Photos
import PhotosCore
import Synchronization
import UploadCore

/// Streams PhotoKit asset metadata in bounded chunks. The offset allows an interrupted full scan to resume
/// without retaining the full library in memory.
public protocol PhotoLibraryAssetEnumerator: Sendable {
    /// `identifiers == nil` enumerates the whole library newest-first; otherwise it fetches exactly
    /// those identifiers. `startOffset` skips that many assets from the start of the fetch, which is
    /// newest-first for the whole library and PhotoKit's order for a targeted fetch, so an interrupted scan
    /// can resume instead of restarting; an offset beyond the fetch yields nothing. Each yielded chunk is at
    /// most `chunkSize` assets so transient PhotoKit objects and catalog writes stay bounded for large
    /// libraries.
    func infoChunks(
        identifiers: [String]?, startOffset: Int, chunkSize: Int
    ) -> AsyncThrowingStream<[PhotoBackupAssetInfo], any Error>
    /// Cheap full-library identifier snapshot. Production reads only `localIdentifier`; source
    /// metadata and resources are materialized later in bounded chunks from the durable snapshot.
    func identifierChunks(chunkSize: Int) -> AsyncThrowingStream<PhotoLibraryIdentifierChunk, any Error>
}

/// A bounded identifier page plus PhotoKit's stable fetch count. The total lets an OS execution
/// window observe real work during the cheap snapshot phase, before metadata creates queue rows.
public struct PhotoLibraryIdentifierChunk: Sendable, Equatable {
    public var identifiers: [String]
    public var totalCount: Int?

    public init(identifiers: [String], totalCount: Int? = nil) {
        self.identifiers = identifiers
        self.totalCount = totalCount.map { max(0, $0) }
    }
}

public extension PhotoLibraryAssetEnumerator {
    func infoChunks(identifiers: [String]?, chunkSize: Int) -> AsyncThrowingStream<[PhotoBackupAssetInfo], any Error> {
        infoChunks(identifiers: identifiers, startOffset: 0, chunkSize: chunkSize)
    }

    func identifierChunks(chunkSize: Int) -> AsyncThrowingStream<PhotoLibraryIdentifierChunk, any Error> {
        let source = infoChunks(identifiers: nil, startOffset: 0, chunkSize: chunkSize)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await chunk in source {
                        continuation.yield(
                            PhotoLibraryIdentifierChunk(
                                identifiers: chunk.map(\.localIdentifier)
                            ))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Production enumerator over `PHAsset`. Metadata-only: `PHAssetResource.assetResources(for:)` is
/// synchronous and never downloads bytes, and we never touch image/video data or thumbnails here.
public struct PhotoKitAssetEnumerator: PhotoLibraryAssetEnumerator {
    public init() {}

    /// The catalog can outlive a change to the person's limited selection. Only check identifiers
    /// for presentation. An empty result never removes a queue or catalog entry.
    static func accessibleIdentifiers(_ identifiers: [String]) async -> Set<String> {
        guard !identifiers.isEmpty, PhotoLibraryAuthorization.currentState().allowsBackup else { return [] }
        let pageSize = 500
        var visible = Set<String>()
        #if ENCRYPTED_MEMORIES_UPGRADE_TEST
            if UpgradeTestProbe.isRequested {
                do {
                    for try await page in UpgradeTestPhotoLibrary.identifierChunks(chunkSize: pageSize) {
                        visible.formUnion(page.identifiers)
                    }
                    return visible.intersection(identifiers)
                } catch {
                    return []
                }
            }
        #endif
        for start in stride(from: 0, to: identifiers.count, by: pageSize) {
            guard !Task.isCancelled else { return [] }
            autoreleasepool {
                let page = identifiers[start..<min(start + pageSize, identifiers.count)]
                let assets = PhotoKitAssetMapper.fetchAssets(identifiers: Array(page))
                for index in 0..<assets.count {
                    visible.insert(assets.object(at: index).localIdentifier)
                }
            }
        }
        return visible
    }

    public func infoChunks(
        identifiers: [String]?, startOffset: Int, chunkSize: Int
    ) -> AsyncThrowingStream<[PhotoBackupAssetInfo], any Error> {
        #if ENCRYPTED_MEMORIES_UPGRADE_TEST
            if UpgradeTestProbe.isRequested {
                return UpgradeTestPhotoLibrary.infoChunks(
                    identifiers: identifiers, startOffset: startOffset, chunkSize: chunkSize)
            }
        #endif
        // The start offset skips assets that an earlier run of this scan epoch already observed.
        return ChunkedAssetStream.make(
            startOffset: startOffset,
            chunkSize: chunkSize,
            open: { PhotoKitAssetMapper.fetchAssets(identifiers: identifiers) },
            count: { $0.count },
            emit: { fetchResult, range, continuation in
                let assets = range.map { fetchResult.object(at: $0) }
                continuation.yield(PhotoKitAssetMapper.infos(for: assets))
            })
    }

    public func identifierChunks(chunkSize: Int) -> AsyncThrowingStream<PhotoLibraryIdentifierChunk, any Error> {
        #if ENCRYPTED_MEMORIES_UPGRADE_TEST
            if UpgradeTestProbe.isRequested {
                return UpgradeTestPhotoLibrary.identifierChunks(chunkSize: chunkSize)
            }
        #endif
        return ChunkedAssetStream.make(
            chunkSize: chunkSize,
            open: { PhotoKitAssetMapper.fetchAssets() },
            count: { $0.count },
            emit: { result, range, continuation in
                continuation.yield(
                    PhotoLibraryIdentifierChunk(
                        identifiers: range.map { result.object(at: $0).localIdentifier },
                        totalCount: result.count
                    ))
            })
    }
}

/// The live observer can run during the normal pass. Keep each fetch and its queue, catalog and
/// removal effects together. The next reader must open a new PhotoKit fetch after the writer exits.
/// A live batch can still take all unrelated additions immediately.
private final class PhotoScanAccess: Sendable {
    private struct State {
        var active: Set<String> = []
        var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
        var completed: UInt64 = 0
    }

    private let state = Mutex(State())

    var completed: UInt64 { state.withLock { $0.completed } }

    func acquire(_ ids: [String], allowSubset: Bool = false) async throws -> [String] {
        guard !ids.isEmpty else { return [] }
        while true {
            try Task.checkCancellation()
            var granted: [String] = []
            let wait = state.withLock { state -> (UUID, AsyncStream<Void>)? in
                if state.active.isDisjoint(with: ids) {
                    granted = ids
                } else if allowSubset {
                    granted = ids.filter { !state.active.contains($0) }
                }
                if !granted.isEmpty {
                    state.active.formUnion(granted)
                    return nil
                }
                let id = UUID()
                let (stream, continuation) = AsyncStream<Void>.makeStream()
                state.waiters[id] = continuation
                return (id, stream)
            }
            guard let (id, stream) = wait else { return granted }
            // Finishing the stream or cancelling the task wakes the reader without polling.
            for await _ in stream {}
            state.withLock { $0.waiters[id] = nil }
        }
    }

    func release(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let waiting = state.withLock { state in
            state.active.subtract(ids)
            state.completed &+= 1
            defer { state.waiters.removeAll() }
            return state.waiters.values
        }
        for waiter in waiting { waiter.finish() }
    }
}

/// Scans the photo library and persists observations in bounded chunks.
/// It enqueues candidates only for new or changed assets.
/// Queue rows are written, and synced to disk, before catalog rows, so a crash or power loss replays the chunk safely.
/// Removed assets are marked in the catalog and removed from queued or in-flight work.
/// PhotoKit enumeration and SQLite writes run off the main actor.
public struct PhotoLibraryCatalogSync: Sendable {
    private let access = PhotoScanAccess()
    /// Only the copy passed to queue recovery owns the current targeted fetch.
    private var reservedForRecovery: Set<String> = []
    private let store: any PhotoLibraryCatalogStore
    private let enumerator: any PhotoLibraryAssetEnumerator
    private let chunkSize: Int
    private let retryRows: PhotoLibraryCatalogRetryRows
    private let pendingRecorder: PendingBackupEventRecorder?
    private let now: @Sendable () -> Date
    var onProgress: (@Sendable (PhotoLibraryCatalogProgress) -> Void)?
    private let onRemoved: (@Sendable ([String]) async throws -> Void)?

    public init(
        store: any PhotoLibraryCatalogStore,
        enumerator: any PhotoLibraryAssetEnumerator = PhotoKitAssetEnumerator(),
        chunkSize: Int = 200,
        retryRows: PhotoLibraryCatalogRetryRows = PhotoLibraryCatalogRetryRows(),
        pendingRecorder: PendingBackupEventRecorder? = nil,
        now: @Sendable @escaping () -> Date = { Date() },
        onProgress: (@Sendable (PhotoLibraryCatalogProgress) -> Void)? = nil,
        onRemoved: (@Sendable ([String]) async throws -> Void)? = nil
    ) {
        self.store = store
        self.enumerator = enumerator
        self.chunkSize = max(1, chunkSize)
        self.retryRows = retryRows
        self.pendingRecorder = pendingRecorder
        self.now = now
        self.onProgress = onProgress
        self.onRemoved = onRemoved
    }

    /// One backup scan pass for the PhotoKit changes since the stored change token.
    /// Recently added or changed assets are enqueued first, then the full scan runs when the catalog needs one.
    /// `commitChanges` advances the change token once the changes are durably covered.
    ///
    /// A full scan commits the token as soon as its identifier snapshot is saved on disk: every asset that existed
    /// before the token is in that snapshot, and the catalog keeps the scan owed until it completes. The change
    /// history after the token then reports what changes while the scan is interrupted, so the next launch resumes
    /// the snapshot instead of starting again (#309).
    ///
    /// The token moves only when the queue rows of the pass survive a power loss. A catalog row without its queue row
    /// counts as unchanged, so the photo would never be backed up (#352).
    public func runPass(
        engine: any UploadBackupCandidateEnqueueing,
        changes: PhotoLibraryChangeMonitor.ChangeSet,
        prepareQueue: @Sendable (PhotoLibraryCatalogSync) async throws -> Void = { _ in },
        onLibraryChange: @Sendable () async -> Void = {},
        onCatalogPageWritten: @Sendable () async -> Void = {},
        shouldYield: @Sendable () async -> Bool = { false },
        commitChanges: @Sendable () -> Void
    ) async throws {
        guard store.isOperational() else {
            throw PhotoLibraryCatalogSyncError.localStateUnavailable
        }
        // One-time re-scan of burst series that an earlier build's scan fetch omitted entirely: a series
        // in which no member was the representative or a user pick returned no asset from the default
        // fetch, so none of its photos was ever scanned. A catalog that completed a scan before the
        // fetch included all burst assets therefore owes one full scan with the current fetch. The
        // trigger marker is written in the same transaction as the owed flag, so an interrupted trigger
        // stays owed and a completed scan does not repeat it. An in-progress scan epoch is discarded in
        // that transaction as well: an epoch an earlier build started was snapshotted with that build's
        // fetch, and resuming it would complete a scan that never saw the omitted series. A store
        // without a completed scan and without an epoch already owes its first full scan; only the
        // marker is recorded there, so no second scan is added.
        if !store.hasBurstSeriesRescanMarker() {
            let existingEpoch: PhotoLibraryFullScanProgress?
            do {
                existingEpoch = try store.fullScanProgress()
            } catch {
                throw PhotoLibraryCatalogSyncError.localStateUnavailable
            }
            if existingEpoch != nil {
                guard store.markBurstSeriesRescanOwedDiscardingProgress() else {
                    throw PhotoLibraryCatalogSyncError.scanStateNotSaved
                }
            } else if store.hasCompletedFullScan() {
                guard store.markBurstSeriesRescanOwed() else {
                    throw PhotoLibraryCatalogSyncError.scanStateNotSaved
                }
            } else {
                guard store.recordBurstSeriesRescanMarker() else {
                    throw PhotoLibraryCatalogSyncError.scanStateNotSaved
                }
            }
        }
        let needsFullScan = changes.requiresFullRescan || !store.hasCompletedFullScan()
        // A rescan can follow a completed scan, for example after an expired change history. It is the only proof
        // that no asset was missed, so it stays owed even when a later pass stores a newer token.
        if changes.requiresFullRescan {
            guard store.markFullScanOwed() else {
                throw PhotoLibraryCatalogSyncError.scanStateNotSaved
            }
            // A live insertion can fail or be cancelled before the replacement snapshot starts.
            // The old resume point cannot cover the gap in the expired history.
            guard store.clearFullScanResumePoint() else {
                throw PhotoLibraryCatalogSyncError.scanStateNotReset
            }
        }

        // Enqueue recently added or changed assets first on every pass, including during backfill. A photo
        // saved by another app or edited while the initial full scan runs must not wait for it.
        let groups = changes.targetedGroups
        if groups.isEmpty {
            if changes.requiresFullRescan { try await recheckWaitingPhotos(in: [], all: true) }
            try await prepareQueue(self)
        } else {
            _ = try await runTargeted(
                engine: engine, groups: groups, startsWithInsertions: !changes.insertedIdentifiers.isEmpty,
                recheckAll: changes.requiresFullRescan, prepareQueue: prepareQueue, onPageWritten: onCatalogPageWritten)
            await onLibraryChange()
        }

        try Task.checkCancellation()
        guard needsFullScan else {
            if await synchronizeQueueThenCatalog(engine: engine) {
                try Task.checkCancellation()
                commitChanges()
            }
            return
        }
        _ = try await runFullScan(
            engine: engine, onSnapshotReady: commitChanges, onPageWritten: onCatalogPageWritten,
            shouldYield: shouldYield)
        await onLibraryChange()
    }

    /// `identifiers == nil` = full library scan (resumable, mark-and-sweep removals); otherwise a
    /// targeted incremental scan (missing requested ids are marked removed). Returns the final tally.
    @discardableResult
    public func run(
        engine: any UploadBackupCandidateEnqueueing, identifiers: [String]? = nil
    ) async throws -> PhotoLibraryCatalogProgress {
        if let identifiers {
            return try await runTargeted(engine: engine, groups: [identifiers], onPageWritten: {})
        }
        guard store.isOperational() else { throw PhotoLibraryCatalogSyncError.catalogUnavailable }
        return try await runFullScan(engine: engine, onSnapshotReady: {})
    }

    /// A change can arrive while a different pass is waiting for a remote proof. Only a
    /// fresh local fetch can distinguish a removal from an overlapping restoration.
    private func recheckWaitingPhotos(in groups: [[String]], all: Bool) async throws {
        guard let pendingRecorder else { return }
        let checks = pendingRecorder.activePhotoChecks
        guard !checks.isEmpty else { return }
        var missing = Set(checks.values.joined())
        if !all { missing.formIntersection(groups.joined()) }
        guard !missing.isEmpty else { return }
        // This re-check reads without holding the shared scan access on purpose: an id that a
        // concurrent pass currently holds is covered by that pass's own page write, which
        // confirms or withdraws the photo when it finishes. Waiting here would deadlock on a
        // pass that is itself suspended at a remote proof.
        for try await chunk in enumerator.infoChunks(identifiers: Array(missing), chunkSize: chunkSize) {
            missing.subtract(chunk.map(\.localIdentifier))
        }
        try Task.checkCancellation()
        for (batch, identifiers) in checks where !identifiers.isDisjoint(with: missing) {
            await pendingRecorder.withdrawPhotoCheck(batch, missing: identifiers.intersection(missing))
        }
    }

    private struct TargetedPages {
        var first: [PhotoBackupAssetInfo]?
        var remaining: AsyncThrowingStream<[PhotoBackupAssetInfo], any Error>.Iterator

        mutating func next() async throws -> [PhotoBackupAssetInfo]? {
            if let first {
                self.first = nil
                return first
            }
            return try await remaining.next()
        }
    }

    private func targetedPages(_ identifiers: [String]) -> TargetedPages {
        let chunks = enumerator.infoChunks(identifiers: identifiers, chunkSize: chunkSize)
        return TargetedPages(remaining: chunks.makeAsyncIterator())
    }

    /// The first delivery can span several PhotoKit pages even for a few eligible photos.
    /// Keep a single page for the common case. Larger deliveries retain only bounded preview
    /// metadata. The scanner still writes the real pages in order after recovery.
    private func insertionPages(
        _ identifiers: [String], observedAt: Date, engine: any UploadBackupCandidateEnqueueing,
        batch: UUID, recorder: PendingBackupEventRecorder
    ) async throws -> TargetedPages {
        var additions: [UploadBackupAssetSnapshot] = []
        var metadata: [String: PendingPresentationMetadata] = [:]
        var overLimit = false
        recorder.collectPhotoCheck(batch, identifiers: identifiers)
        var pages = targetedPages(identifiers)
        var pageCount = 0
        while let chunk = try await pages.remaining.next() {
            try Task.checkCancellation()
            pageCount += 1
            pages.first = pageCount == 1 ? chunk : nil
            let entries = chunk.map { PhotoLibraryCatalogMapper.entry(for: $0, observedAt: observedAt) }
            let changes = store.classifyBatch(entries)
            guard changes.count == entries.count, store.isOperational() else {
                throw PhotoLibraryCatalogSyncError.catalogClassificationIncomplete
            }
            let inserted = zip(chunk, changes).compactMap { info, change in
                change == .inserted ? PhotoBackupAssetPlanner.candidate(for: info) : nil
            }
            guard !inserted.isEmpty else { continue }
            let fresh = try await engine.localAdditions(inserted)
            guard let bounded = await recorder.boundedAdditions(additions + fresh) else {
                // Do not admit a small prefix of an oversized delivery at a page boundary.
                overLimit = true
                additions.removeAll()
                metadata.removeAll()
                break
            }
            additions = bounded
            let ids = Set(bounded.map(\.source.identifier))
            metadata = metadata.filter { ids.contains($0.key) }
            for entry in entries where ids.contains(entry.localIdentifier) {
                metadata[entry.localIdentifier] = PhotoLibraryPendingMetadataProvider.metadata(for: entry)
            }
        }
        try Task.checkCancellation()
        // The group can fit by itself while other queues occupy some of the slots. Only
        // admit a multi-page group early through the grid's combined preview decision.
        await recorder.beginPhotoCheck(
            batch, additions: additions, metadata: metadata, deferAdmission: overLimit || pageCount > 1)
        // Most imports either fit on the first page or already exceed the limit there.
        // Only a sparse group spanning multiple pages needs another metadata fetch.
        return pageCount > 1 ? targetedPages(identifiers) : pages
    }

    /// Both the live observer and the token owner scan additions first. Track removals and burst
    /// changes across all fetches, since the main and its members can be in different groups.
    func runTargeted(
        engine: any UploadBackupCandidateEnqueueing, groups: [[String]],
        startsWithInsertions: Bool = true, recheckAll: Bool = false,
        prepareQueue: @Sendable (PhotoLibraryCatalogSync) async throws -> Void = { _ in },
        onPageWritten: @Sendable () async -> Void
    ) async throws -> PhotoLibraryCatalogProgress {
        guard store.isOperational() else { throw PhotoLibraryCatalogSyncError.catalogUnavailable }
        try await recheckWaitingPhotos(in: groups, all: recheckAll)
        let identifiers = groups.joined()
        if identifiers.isEmpty {
            try await prepareQueue(self)
            return PhotoLibraryCatalogProgress()
        }
        let count = identifiers.count
        var progress = PhotoLibraryCatalogProgress()
        progress.executionTotalUnitCount = Int64(count)
        onProgress?(progress)
        var seen: Set<String>? = []
        // Photos can report only the series photo that was added, deleted or picked, not the other photos of the
        // series whose plan it changes. Those photos are read once more after this pass (#1624).
        var seriesFollowUps: Set<String> = []
        // Mains that a deletion or a new pick replaced. Their other photos still name them in their stored rows.
        var replacedMains: Set<String> = []
        var remaining = groups.enumerated().reversed().filter { !$0.element.isEmpty }
        var prepared = false
        while let (index, requested) = remaining.popLast() {
            let group = try await access.acquire(requested, allowSubset: true)
            defer { access.release(group) }
            if group.count < requested.count {
                let granted = Set(group)
                remaining.append((index, requested.filter { !granted.contains($0) }))
            }
            let observedAt = now()
            let batch = UUID()
            do {
                var pages: TargetedPages
                if index == 0, startsWithInsertions, let pendingRecorder {
                    pages = try await insertionPages(
                        group, observedAt: observedAt, engine: engine, batch: batch, recorder: pendingRecorder)
                } else {
                    pages = targetedPages(group)
                }
                if !prepared {
                    try Task.checkCancellation()
                    var recovery = self
                    recovery.reservedForRecovery = Set(group)
                    try await prepareQueue(recovery)
                    prepared = true
                }
                while let chunk = try await pages.next() {
                    try Task.checkCancellation()
                    seriesFollowUps.formUnion(
                        chunk.compactMap(PhotoBurstUploadPlanner.mainLocalIdentifier(referencedBy:)))
                    // A photo that became the main of its series names its former main only in its stored row, which
                    // this chunk overwrites. The former main is now a member and must lose its member list.
                    let currentMains = chunk.filter(PhotoBurstUploadPlanner.isMain).map(\.localIdentifier)
                    let formerMains = try storedSeries(of: Set(currentMains)).namedMains
                    seriesFollowUps.formUnion(formerMains)
                    replacedMains.formUnion(formerMains)
                    // A main that lost its pick is now a member. The other photos of its series still name it.
                    let currentMembers = chunk.compactMap { info in
                        PhotoBurstUploadPlanner.mainLocalIdentifier(referencedBy: info).map { _ in info.localIdentifier
                        }
                    }
                    replacedMains.formUnion(try storedSeries(of: Set(currentMembers)).mains)
                    try await ingest(
                        chunk, observedAt: observedAt, engine: engine, progress: &progress, seen: &seen,
                        recheckMissingSources: true, batch: batch)
                    await onPageWritten()
                    progress.executionCompletedUnitCount = Int64(min(count, seen?.count ?? 0))
                    onProgress?(progress)
                }
                try Task.checkCancellation()
                let missing = Set(group).subtracting(seen ?? [])
                if !missing.isEmpty {
                    // A deleted series photo names its former main only in its stored row, so read it before removal.
                    let stored = try storedSeries(of: missing)
                    seriesFollowUps.formUnion(stored.namedMains)
                    replacedMains.formUnion(stored.mains)
                    let result = store.markRemoved(Array(missing), removedAt: observedAt)
                    guard result.succeeded else {
                        throw PhotoLibraryCatalogSyncError.removalsNotSaved
                    }
                    try await onRemoved?(Array(missing))
                    try Task.checkCancellation()
                    progress.removed += result.affectedRows
                }
            } catch {
                await pendingRecorder?.endPhotoCheck(batch)
                throw error
            }
            await pendingRecorder?.endPhotoCheck(batch)
        }
        try Task.checkCancellation()
        // The other photos of a replaced main still name it in their stored rows; one of them can be the new main.
        seriesFollowUps.formUnion(try survivingPhotos(of: replacedMains))
        try await ingestSeriesFollowUps(
            seriesFollowUps.subtracting(identifiers), engine: engine, progress: &progress,
            onPageWritten: onPageWritten)
        progress.executionCompletedUnitCount = progress.executionTotalUnitCount ?? Int64(count)
        onProgress?(progress)
        return progress
    }

    /// The full library scan. `onSnapshotReady` runs once the identifier snapshot of the scan is saved and synchronized
    /// to disk, before the first metadata read of this pass. When the synchronization fails, it runs after the scan
    /// completes and a second synchronization succeeds; otherwise it does not run.
    /// `onPageWritten` follows the catalog write of each page: a photo whose queue row came before its catalog row
    /// shows then, not only after the whole scan.
    private func runFullScan(
        engine: any UploadBackupCandidateEnqueueing,
        onSnapshotReady: @Sendable () -> Void,
        onPageWritten: @Sendable () async -> Void = {},
        shouldYield: @Sendable () async -> Bool = { false }
    ) async throws -> PhotoLibraryCatalogProgress {
        let observedAt = now()
        var progress = PhotoLibraryCatalogProgress()

        // Full library scan: stable and resumable across interruptions.
        // A numeric cursor over a live PHFetchResult is unsafe: deleting an earlier item shifts an
        // unseen item behind the cursor. Persist the epoch's identifiers first, then resolve that
        // immutable list in chunks. New assets are handled independently by persistent changes.
        // An unknown resume point must not start a new epoch over the saved one (#1004).
        let existingProgress = try readOrUnavailable { try store.fullScanProgress() }
        guard store.isOperational() else {
            throw PhotoLibraryCatalogSyncError.scanStateUnavailable
        }
        var snapshotWorkUnits = 0
        let buildsSnapshotThisPass = existingProgress == nil
        if buildsSnapshotThisPass {
            guard store.beginFullScanSnapshot(epochStart: observedAt) else {
                throw PhotoLibraryCatalogSyncError.scanSnapshotNotStarted
            }
            do {
                for try await chunk in enumerator.identifierChunks(chunkSize: chunkSize) {
                    try Task.checkCancellation()
                    guard store.appendFullScanSnapshotIdentifiers(chunk.identifiers) else {
                        throw PhotoLibraryCatalogSyncError.scanSnapshotNotSaved
                    }
                    snapshotWorkUnits += chunk.identifiers.count
                    if let totalCount = chunk.totalCount {
                        progress.executionTotalUnitCount = Int64(totalCount * 2)
                    }
                    progress.executionCompletedUnitCount = Int64(snapshotWorkUnits)
                    onProgress?(progress)
                }
                try Task.checkCancellation()
                guard store.finishFullScanSnapshot() else {
                    throw PhotoLibraryCatalogSyncError.scanSnapshotNotPublished
                }
            } catch {
                _ = store.clearFullScanResumePoint()
                throw error
            }
        }

        guard let resume = try readOrUnavailable({ try store.fullScanProgress() }) else {
            throw PhotoLibraryCatalogSyncError.scanSnapshotUnavailable
        }
        guard store.isOperational() else {
            throw PhotoLibraryCatalogSyncError.scanStateUnavailable
        }
        // The token may move past the reason for this scan only when the owed scan, its snapshot, and the queue of this
        // pass survive a power loss; SQLite keeps most WAL commits durable only across app crashes.
        let snapshotIsDurable = await synchronizeQueueThenCatalog(engine: engine)
        try Task.checkCancellation()
        if snapshotIsDurable { onSnapshotReady() }
        let epochStart = resume.epochStart
        // An unknown size is no empty snapshot: it must never reach the removal sweep or complete the scan (#1004).
        guard let total = store.fullScanSnapshotCount(), store.isOperational() else {
            throw PhotoLibraryCatalogSyncError.scanSnapshotNotRead
        }
        var cursor = resume.cursor
        let metadataWorkBase = buildsSnapshotThisPass ? total : 0
        progress.executionTotalUnitCount = Int64(total + metadataWorkBase)
        progress.executionCompletedUnitCount = Int64(metadataWorkBase + cursor)
        onProgress?(progress)
        while cursor < total {
            try Task.checkCancellation()
            // A voluntary yield can reuse this published snapshot and the previous page's saved cursor.
            if await shouldYield() { throw CancellationError() }
            // An unknown page keeps the snapshot and its cursor; only a page that answers empty proves it incomplete.
            guard let identifiers = store.fullScanSnapshotIdentifiers(startingAt: cursor, limit: chunkSize),
                store.isOperational()
            else {
                throw PhotoLibraryCatalogSyncError.scanSnapshotNotRead
            }
            guard !identifiers.isEmpty else {
                _ = store.clearFullScanResumePoint()
                throw PhotoLibraryCatalogSyncError.scanSnapshotIncomplete
            }

            let page = try await access.acquire(identifiers)
            defer { access.release(page) }
            var seen: Set<String>? = []
            for try await chunk in enumerator.infoChunks(identifiers: identifiers, startOffset: 0, chunkSize: chunkSize)
            {
                try Task.checkCancellation()
                try await ingest(chunk, observedAt: observedAt, engine: engine, progress: &progress, seen: &seen)
            }
            try Task.checkCancellation()
            let missing = Set(identifiers).subtracting(seen ?? [])
            if !missing.isEmpty {
                let result = store.markRemoved(Array(missing), removedAt: observedAt)
                guard result.succeeded else {
                    throw PhotoLibraryCatalogSyncError.removalsNotSaved
                }
                try await onRemoved?(Array(missing))
                try Task.checkCancellation()
                progress.removed += result.affectedRows
            }
            cursor += identifiers.count
            guard store.recordFullScanProgress(PhotoLibraryFullScanProgress(epochStart: epochStart, cursor: cursor))
            else {
                throw PhotoLibraryCatalogSyncError.scanProgressNotSaved
            }
            progress.executionCompletedUnitCount = Int64(metadataWorkBase + cursor)
            onProgress?(progress)
            await onPageWritten()
        }

        // The enumeration reached the end, so the epoch is complete.
        try Task.checkCancellation()
        let sweep = store.sweepRemoved(notSeenAfter: epochStart, removedAt: observedAt)
        guard sweep.succeeded else {
            throw PhotoLibraryCatalogSyncError.removalSweepNotSaved
        }
        progress.removed += sweep.affectedRows
        guard store.completeFullScan() else {
            throw PhotoLibraryCatalogSyncError.scanNotCompleted
        }
        // A token that stays is safe: the next pass reads the same changes again.
        let completionIsDurable = await synchronizeQueueThenCatalog(engine: engine)
        try Task.checkCancellation()
        if !snapshotIsDurable && completionIsDurable { onSnapshotReady() }
        progress.executionCompletedUnitCount = progress.executionTotalUnitCount ?? 0
        onProgress?(progress)
        return progress
    }

    /// Makes the queue durable first and then the catalog, before the change token moves. Queue rows of new or changed
    /// photos are already durable when their commit returns, so a catalog row on disk never lacks its queue row (#352).
    private func synchronizeQueueThenCatalog(engine: any UploadBackupCandidateEnqueueing) async -> Bool {
        await engine.synchronizeQueueToDisk() && store.synchronizeToDisk()
    }

    /// Recovery can suspend during a proof. Protect the exact rows until their queue writes finish.
    /// Retry the read from the same cursor if a scan finished before we reserved those rows.
    func recoverPage(
        _ progress: inout PhotoLibraryCatalogPassProgress, limit: Int? = nil,
        apply: @Sendable ([PhotoLibraryCatalogEntry]) async throws -> Void
    ) async throws -> PhotoLibraryCatalogPassProgress.Step? {
        while true {
            try Task.checkCancellation()
            let completed = access.completed
            var next = progress
            guard let page = next.readPage(from: store, limit: limit ?? chunkSize), store.isOperational() else {
                return nil
            }
            let step = next.advance(past: page)
            if case .advanced = step {
                let keys = page.entries.map(\.localIdentifier).filter { !reservedForRecovery.contains($0) }
                let reserved = try await access.acquire(keys)
                defer { access.release(reserved) }
                guard completed == access.completed else { continue }
                try Task.checkCancellation()
                try await apply(page.entries)
            }
            progress = next
            return step
        }
    }

    /// Runs once per catalog. An earlier build can store an entry that lists a late rendered file next to a backup
    /// with the original as main photo; the scan then sees no change. This pass offers each stored edit that lists its
    /// rendered file to `reopenBackedUpRevisions` and queues the revisions it re-opens. It reads local stores, and the
    /// remote proof only for a photo that an earlier build settled through it.
    /// The flag is set only after the last page. Each page is saved as checked once its revisions are queued, so a
    /// later pass, also after a cancellation or a relaunch, continues after the last checked page (#356). When the
    /// remote proof cannot be read, the pass stops without an error and leaves the flag unset; the next pass starts at
    /// the failed page (#343).
    public func reconcileLateRendersOnce(engine: any UploadBackupCandidateEnqueueing) async throws {
        guard !store.hasReconciledLateRenders() else { return }
        // A failed read leaves the store not operational, and the first page below throws.
        var progress = PhotoLibraryCatalogPassProgress(
            after: store.lateRenderSweepResumePoint(), retrying: retryRows.identifiers(for: .lateRenders))
        while true {
            try Task.checkCancellation()
            let step: PhotoLibraryCatalogPassProgress.Step?
            do {
                step = try await recoverPage(&progress) { entries in
                    let reopenings = entries.compactMap { entry -> UploadBackupReopening? in
                        let info = PhotoLibraryCatalogMapper.info(for: entry)
                        // A listed render next to the original marks an edit in the catalog.
                        guard PhotoBackupAssetPlanner.listsRender(info),
                            let formerMain = PhotoBackupAssetPlanner.originalSecondarySource(for: info),
                            let candidate = PhotoBackupAssetPlanner.candidate(for: info)
                        else { return nil }
                        return UploadBackupReopening(candidate: candidate, formerMain: formerMain)
                    }
                    guard !reopenings.isEmpty else { return }
                    let pending = try await engine.reopenBackedUpRevisions(
                        reopenings, deferringWithoutRemoteProof: true)
                    if !pending.isEmpty { _ = try await engine.enqueueBatch(pending) }
                }
            } catch is UploadBackupRemoteProofUnavailable {
                return
            }
            // An unknown page is not the end of the catalog; the pass stays owed (#1004).
            guard let step else { throw PhotoLibraryCatalogSyncError.catalogNotRead }
            guard case .advanced(let resumePoint) = step else { break }
            // The durable resume point stays before the first unknown page for the next launch. This controller
            // retries the unknown rows through its memory after the walk finishes (#1201).
            if let resumePoint {
                guard store.recordLateRenderSweepResumePoint(resumePoint) else {
                    throw PhotoLibraryCatalogSyncError.catalogNotUpdated
                }
            }
        }
        retryRows.remember(progress, for: .lateRenders)
        // While a row is unknown, the pass cannot be recorded as reconciled; it stays owed (#1160).
        guard progress.mayComplete(countingUnknownRowsAs: "backup.lateRenders.undecodableRow") else { return }
        guard store.markLateRendersReconciled() else {
            throw PhotoLibraryCatalogSyncError.catalogNotUpdated
        }
    }

    /// Recovers unchanged catalog photos dropped by older builds or by a later missing-source discard.
    /// Reads only local stores. A page advances only after durable conditional queue inserts.
    /// A drop during the sweep changes the queue generation, so another pass checks the earlier pages again.
    public func reconcileMissingSources(engine: any UploadBackupCandidateEnqueueing) async throws {
        let generation = try await engine.missingSourceDiscardGeneration()
        let completed = store.reconciledMissingSourceGeneration()
        let savedProgress = store.missingSourceSweepProgress()
        guard store.isOperational() else { throw PhotoLibraryCatalogSyncError.catalogNotRead }
        var sweep: PhotoLibraryMissingSourceSweepProgress
        if retryRows.needsMissingSourceRestart(for: generation) {
            sweep = PhotoLibraryMissingSourceSweepProgress(generation: generation)
            guard store.recordMissingSourceSweepProgress(sweep) else {
                throw PhotoLibraryCatalogSyncError.catalogNotUpdated
            }
            retryRows.forgetMissingSources()
        } else if let savedProgress {
            sweep = savedProgress
        } else {
            guard completed != generation else { return }
            sweep = PhotoLibraryMissingSourceSweepProgress(generation: generation)
            guard store.recordMissingSourceSweepProgress(sweep) else {
                throw PhotoLibraryCatalogSyncError.catalogNotUpdated
            }
        }
        var progress = PhotoLibraryCatalogPassProgress(
            after: sweep.afterLocalIdentifier, retrying: retryRows.identifiers(for: .missingSources))
        while true {
            try Task.checkCancellation()
            // An unknown page is not the end of the catalog; the sweep stays owed (#1004).
            let step = try await recoverPage(&progress) { entries in
                let candidates = entries.compactMap {
                    PhotoBackupAssetPlanner.candidate(for: PhotoLibraryCatalogMapper.info(for: $0))
                }
                try await engine.enqueueMissingSources(candidates)
            }
            guard let step else { throw PhotoLibraryCatalogSyncError.catalogNotRead }
            guard case .advanced(let resumePoint) = step else { break }
            // The durable progress stays before the first unknown page for the next launch. This controller
            // retries the unknown rows through its memory after the walk finishes (#1201).
            if let resumePoint {
                sweep.afterLocalIdentifier = resumePoint
                guard store.recordMissingSourceSweepProgress(sweep) else {
                    throw PhotoLibraryCatalogSyncError.catalogNotUpdated
                }
            }
            await Task.yield()
        }
        retryRows.remember(progress, for: .missingSources, generation: sweep.generation)
        // While a row is unknown, the sweep cannot record itself complete; it stays owed (#1160).
        guard progress.mayComplete(countingUnknownRowsAs: "backup.missingSources.undecodableRow") else {
            // A discard since this sweep began can drop photos on pages before the saved progress. The next sweep
            // then starts again on the first page for the current generation and still reads the unknown row.
            if generation != sweep.generation {
                let restart = PhotoLibraryMissingSourceSweepProgress(generation: generation)
                guard store.recordMissingSourceSweepProgress(restart) else {
                    throw PhotoLibraryCatalogSyncError.catalogNotUpdated
                }
            }
            return
        }
        guard store.completeMissingSourceSweep(generation: sweep.generation) else {
            throw PhotoLibraryCatalogSyncError.catalogNotUpdated
        }
    }

    /// Classifies + enqueues one chunk, then durably advances the catalog. Queue rows are written
    /// before the catalog (`upsertBatch`) so a crash re-yields the asset rather than stranding it.
    private func ingest(
        _ chunk: [PhotoBackupAssetInfo],
        observedAt: Date,
        engine: any UploadBackupCandidateEnqueueing,
        progress: inout PhotoLibraryCatalogProgress,
        seen: inout Set<String>?,
        recheckMissingSources: Bool = false,
        batch: UUID? = nil
    ) async throws {
        let entries = chunk.map { PhotoLibraryCatalogMapper.entry(for: $0, observedAt: observedAt) }
        let changes = store.classifyBatch(entries)
        guard store.isOperational(), changes.count == entries.count else {
            throw PhotoLibraryCatalogSyncError.catalogClassificationIncomplete
        }
        var candidates: [UploadBackupAssetCandidate] = []
        var arrivals = Set<String>()
        var reopened: [UploadBackupReopening] = []
        var unchanged: [UploadBackupAssetCandidate] = []
        candidates.reserveCapacity(entries.count)
        for (info, change) in zip(chunk, changes) {
            progress.scanned += 1
            if seen != nil { seen!.insert(info.localIdentifier) }
            switch change {
            case .inserted: progress.discovered += 1
            case .changed: progress.changed += 1
            case .unchanged:
                if recheckMissingSources, let candidate = PhotoBackupAssetPlanner.candidate(for: info) {
                    unchanged.append(candidate)
                }
                continue
            }
            if let candidate = PhotoBackupAssetPlanner.candidate(for: info) {
                candidates.append(candidate)
                if recheckMissingSources, pendingRecorder != nil, change == .inserted {
                    arrivals.insert(info.localIdentifier)
                }
                if change == .changed, try rendersLate(info) {
                    reopened.append(
                        UploadBackupReopening(
                            candidate: candidate,
                            formerMain: PhotoBackupAssetPlanner.originalSecondarySource(for: info)))
                }
            }
        }
        guard store.isOperational() else {
            throw PhotoLibraryCatalogSyncError.catalogNotRead
        }
        if !reopened.isEmpty { try await engine.reopenBackedUpRevisions(reopened) }
        if !unchanged.isEmpty { try await engine.enqueueChangedMissingSources(unchanged) }
        _ = try await engine.enqueueBatch(candidates)
        try Task.checkCancellation()
        guard store.upsertBatch(entries) else {
            throw PhotoLibraryCatalogSyncError.catalogNotUpdated
        }
        await pendingRecorder?.confirmPhotoAccess(batch, present: entries)
        if let batch, !arrivals.isEmpty { await pendingRecorder?.endPhotoCheck(batch, written: arrivals) }
    }

    /// An edit whose rendered file Photos lists only now. When Photos leaves the dates alone, its revision can
    /// equal one that an earlier build recorded as complete with the original as main photo. A failed read of the
    /// stored row stops the chunk: answering false would record the render without its reopening (#1004).
    /// A stored row that cannot be decoded may have recorded the original as main photo, so the edit re-opens. The
    /// engine keeps a backup that already holds the render, and the chunk then rewrites the row (#1212).
    private func rendersLate(_ info: PhotoBackupAssetInfo) throws -> Bool {
        guard PhotoBackupAssetPlanner.listsRender(info) else { return false }
        let stored: PhotoLibraryCatalogEntry?
        do {
            stored = try store.entry(for: info.localIdentifier)
        } catch is PhotoLibraryCatalogUndecodableRowError {
            return true
        } catch {
            throw PhotoLibraryCatalogSyncError.localStateUnavailable
        }
        guard let stored else { return false }
        return !PhotoBackupAssetPlanner.listsRender(PhotoLibraryCatalogMapper.info(for: stored))
    }

    /// What the stored rows of some photos say about their series.
    private struct StoredSeries {
        /// The mains that the rows name.
        var namedMains: Set<String> = []
        /// The photos whose row is the main of a series.
        var mains: Set<String> = []
    }

    /// Reads the stored rows of these photos. A failed read stops the pass before the removal, so the next pass reads
    /// the same change again (#1004). A row that cannot be decoded names nothing it can prove; its series keeps the
    /// stored plan until a full scan (#1624).
    private func storedSeries(of identifiers: Set<String>) throws -> StoredSeries {
        var series = StoredSeries()
        for identifier in identifiers {
            let stored: PhotoLibraryCatalogEntry?
            do {
                stored = try store.entry(for: identifier)
            } catch is PhotoLibraryCatalogUndecodableRowError {
                continue
            } catch {
                throw PhotoLibraryCatalogSyncError.localStateUnavailable
            }
            guard let stored else { continue }
            let info = PhotoLibraryCatalogMapper.info(for: stored)
            if let main = PhotoBurstUploadPlanner.mainLocalIdentifier(referencedBy: info) {
                series.namedMains.insert(main)
            } else if PhotoBurstUploadPlanner.isMain(info) {
                series.mains.insert(identifier)
            }
        }
        return series
    }

    /// The present photos whose stored rows name one of these mains. An unknown answer stops the pass (#1004).
    private func survivingPhotos(of mains: Set<String>) throws -> Set<String> {
        guard !mains.isEmpty else { return [] }
        guard
            let photos = store.presentIdentifiers(
                namingAnyOf: mains, inResourceRole: PhotoBackupAssetInfo.Resource.Role.burstMainReference.rawValue)
        else { throw PhotoLibraryCatalogSyncError.localStateUnavailable }
        return photos
    }

    /// Reads the other photos of a changed series once more, so the series' plan follows it (#1624): the main that a
    /// changed or deleted photo names, the former main of a photo that became the main, and the surviving photos of a
    /// deleted main. An unchanged series gives unchanged photos and queues nothing. A photo that the library does not
    /// return is not marked removed here: only its own change or a full scan removes it.
    private func ingestSeriesFollowUps(
        _ photos: Set<String>,
        engine: any UploadBackupCandidateEnqueueing,
        progress: inout PhotoLibraryCatalogProgress,
        onPageWritten: @Sendable () async -> Void
    ) async throws {
        guard !photos.isEmpty else { return }
        progress.executionTotalUnitCount = (progress.executionTotalUnitCount ?? 0) + Int64(photos.count)
        onProgress?(progress)
        // `ingest` takes the set of seen photos in place; nil records none, because nothing here is marked removed.
        var untracked: Set<String>? = nil
        let page = try await access.acquire(photos.sorted())
        defer { access.release(page) }
        let observedAt = now()
        for try await chunk in enumerator.infoChunks(identifiers: page, startOffset: 0, chunkSize: chunkSize) {
            try Task.checkCancellation()
            try await ingest(chunk, observedAt: observedAt, engine: engine, progress: &progress, seen: &untracked)
            await onPageWritten()
        }
        try Task.checkCancellation()
    }

    /// A strict catalog read; its unknown result stops the pass with the local-state error.
    private func readOrUnavailable<Value>(_ read: () throws -> Value) throws -> Value {
        do { return try read() } catch {
            throw PhotoLibraryCatalogSyncError.localStateUnavailable
        }
    }
}
