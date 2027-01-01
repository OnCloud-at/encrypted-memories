import AVFoundation
import Foundation
import MediaByteCache
import PhotosCore

/// Serves a Proton video to AVFoundation through cleartext byte-range requests.
/// Each request maps to the encrypted blocks that cover it, fetches only those blocks, decrypts them,
/// and returns a contiguous file-order window. Obsolete requests are cancelled on seek; encrypted disk
/// data and a small decrypted-block LRU avoid repeated fetches.
final class ProtonVideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate, VideoStreamReadAheadTuning,
    VideoStreamLifetime,
    @unchecked Sendable, VideoStreamInterruptionReporting
{
    private let prepared: PreparedVideo
    private let source: PhotoVideoStreamSource
    private let crypto: DriveCrypto
    private let cache: VideoByteRangeCache
    private let admission: JoinedShutdownGate
    private let requestCause: ProtonRequestCauseBinding?
    /// Stable owner lease for this loader lifetime. A later lookup after clear cannot authorize an old loader.
    private let ownerGeneration: CacheWriterGeneration.Token
    private let publicationOwner = VideoCacheWriteOwner()
    let decryptedBlocks = RecentDecryptedBlocks()

    // In-flight serving tasks, keyed by the loading request, so a seek can cancel obsolete prefetch.
    let lock = NSLock()
    private var isClosed = false
    private struct RequestTask {
        let id: UUID
        let task: Task<Void, Never>
        let completion: VideoLoadingRequestCompletion
    }
    private var tasks: [ObjectIdentifier: RequestTask] = [:]
    /// Test seam for the `VideoStream` diagnostics. Production passes no sink; the shared
    /// singleton then receives every event exactly as before.
    private let diagnostics: (@Sendable (String, [String: String]) -> Void)?
    struct PrefetchTask {
        let id: UUID
        let task: Task<Void, Never>
    }
    private(set) var prefetchTasks: [Int: PrefetchTask] = [:]
    private struct EncryptedFetch {
        let id: UUID
        let task: Task<VideoByteRangeCache.EncryptedBlock, Error>
        let completion: VideoPrefetchCompletion
        let priorityHandle: ProtonRequestGovernor.PriorityHandle
        let startedAsPrefetch: Bool
    }
    private var encryptedFetches: [Int: EncryptedFetch] = [:]
    /// The block at the served position and the next one stay decrypted. AVFoundation reads several places of a
    /// high-bitrate file in turn, and each place gets this window. The deep window below covers the network.
    private let forwardPrefetchBlockCount = 2
    /// Blocks that stay decrypted ahead while the disk takes no blocks. Then memory alone carries the read-ahead.
    private static let memoryPrefetchBlockCount = 8
    /// Blocks warmed beyond the hot window as encrypted bytes on disk. Deep enough for a high-bitrate clip
    /// to survive a slow stretch, cheap in memory because nothing is decrypted before it is needed.
    /// Sized from the clip's own bitrate once the player reports its duration.
    private var deepPrefetchBlockCount = 8
    /// Bound for a very high bitrate, so one clip cannot queue unbounded fetches.
    private static let deepPrefetchBlockLimit = 48
    var parallelLoads = VideoParallelLoads()
    /// Clear offset the forward read-ahead window was last scheduled from. Lets a repeated request for
    /// the same position skip re-scanning the block map; a seek (any other offset) still re-schedules.
    private var lastForwardPrefetchOffset = -1

    init(
        prepared: PreparedVideo,
        source: PhotoVideoStreamSource,
        crypto: DriveCrypto,
        admission: JoinedShutdownGate,
        requestCause: ProtonRequestCauseBinding? = nil,
        cache: VideoByteRangeCache = .shared,
        diagnostics: (@Sendable (String, [String: String]) -> Void)? = nil
    ) {
        self.prepared = prepared
        self.source = source
        self.crypto = crypto
        self.admission = admission
        self.requestCause = requestCause
        self.cache = cache
        self.diagnostics = diagnostics
        self.ownerGeneration = cache.captureOwnerGeneration()
        super.init()
    }

    /// Sizes the deep read-ahead from the clip's average bitrate. A 4K clip needs several times the bytes of
    /// a 1080p clip for the same seconds of playback, and a small clip needs no deep window at all.
    ///
    /// This never delays playback: the extra blocks are fetched in the background at prefetch priority, and
    /// the player alone decides when it starts. A fast connection with a small clip therefore waits no longer
    /// than before; it simply has the whole file on disk sooner.
    func useReadAhead(forPlaybackDuration seconds: Double) {
        lock.withLock { parallelLoads.canGrow = true }
        guard
            let bounded = VideoReadAheadWindow.blockCount(
                totalSize: prepared.totalSize,
                durationSeconds: seconds,
                blockCount: prepared.blocks.count,
                minimumBlocks: forwardPrefetchBlockCount,
                maximumBlocks: Self.deepPrefetchBlockLimit
            )
        else { return }
        let bytesPerSecond = Double(prepared.totalSize) / seconds
        let changed = lock.withLock { () -> Bool in
            guard !isClosed, bounded > deepPrefetchBlockCount else { return false }
            deepPrefetchBlockCount = bounded
            lastForwardPrefetchOffset = -1  // let the next served range schedule the wider window
            return true
        }
        guard changed else { return }
        emitDiagnostics(
            [
                "strategy": "readAhead",
                "blocks": "\(bounded)",
                "mbitPerSecond": String(format: "%.1f", bytesPerSecond * 8 / 1_000_000),
            ], throttleSeconds: 0.5)
    }

    /// Warms the start of the file and its last block before the player requests anything.
    ///
    /// The start carries the first samples. The last block matters because a container whose moov atom sits
    /// at the end makes AVFoundation read the tail first; serving that from a warm block removes one
    /// network round trip from every open.
    func primePlaybackStart() {
        // Both blocks gate the open, so nothing else shares the connection with them.
        for block in [prepared.blocks.first, prepared.blocks.last].compactMap({ $0 }) {
            schedulePrefetch(block, reason: "open", priority: .userInitiated)
        }
    }

    func close() {
        // Never hold the loader lock while joining a cache publication.
        publicationOwner.close()
        let active = lock.withLock { () -> ([RequestTask], [PrefetchTask], [EncryptedFetch]) in
            guard !isClosed else { return ([], [], []) }
            isClosed = true
            let requests = Array(tasks.values)
            let prefetches = Array(prefetchTasks.values)
            let fetches = Array(encryptedFetches.values)
            tasks.removeAll()
            prefetchTasks.removeAll()
            encryptedFetches.removeAll()
            decryptedBlocks.close()
            return (requests, prefetches, fetches)
        }
        active.0.forEach {
            $0.task.cancel()
            $0.completion.finish(CancellationError())
        }
        active.1.forEach { $0.task.cancel() }
        active.2.forEach {
            $0.task.cancel()
            $0.completion.finish()
        }
    }

    deinit { close() }

    private func checkOpen() throws {
        try Task.checkCancellation()
        try lock.withLock {
            guard !isClosed else { throw CancellationError() }
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !lock.withLock({ isClosed }) else {
            loadingRequest.finishLoading(with: CancellationError() as NSError)
            return true
        }
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = prepared.contentTypeUTI
            info.isByteRangeAccessSupported = true
            info.contentLength = Int64(prepared.totalSize)
            // Without this, AVFoundation reads far ahead into a memory buffer of its own. A clip of a high rate overflows
            // it, so the player reads the same bytes again and can stall although every block is on disk.
            info.isEntireLengthAvailableOnDemand = prepared.blocks.allSatisfy {
                cache.contains(prepared.revision, block: $0.index)
            }
        }
        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let key = ObjectIdentifier(loadingRequest)
        let taskID = UUID()
        let completion = VideoLoadingRequestCompletion { error in
            if let error {
                loadingRequest.finishLoading(with: error as NSError)
            } else {
                loadingRequest.finishLoading()
            }
        }
        let accepted = lock.withLock { () -> Bool in
            guard !isClosed else { return false }
            let task = Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.admitted { [self] in
                        try await self.serve(dataRequest, request: loadingRequest)
                    }
                    self.finishRequest(loadingRequest, id: taskID, error: nil)
                } catch {
                    self.finishRequest(loadingRequest, id: taskID, error: error)
                }
            }
            tasks[key] = RequestTask(id: taskID, task: task, completion: completion)
            return true
        }
        if !accepted { completion.finish(CancellationError()) }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        let request = lock.withLock {
            if interruptedRead?.request == key { interruptedRead = nil }
            return tasks.removeValue(forKey: key)
        }
        request?.completion.cancel()
        request?.task.cancel()
        // The read-ahead stays alive: AVFoundation also cancels for reasons other than a seek (for example
        // a full buffer), and the next served block re-schedules the window without duplicates.
        emitDiagnostics(
            [
                "strategy": "range", "cancelled": "true",
            ])
    }

    private struct InterruptedBlock: Error {
        let cause: any Error
        let failure: ConnectionLossWait.PublishedFailure
    }

    private var interruptedRead: (request: ObjectIdentifier, failure: ConnectionLossWait.PublishedFailure)?
    var playbackInterruption: ConnectionLossWait.PublishedFailure? { lock.withLock { interruptedRead?.failure } }

    private func finishRequest(_ request: AVAssetResourceLoadingRequest, id: UUID, error: Error?) {
        let key = ObjectIdentifier(request)
        let interruption = error as? InterruptedBlock
        let completion = lock.withLock { () -> VideoLoadingRequestCompletion? in
            guard tasks[key]?.id == id else { return nil }
            if !Task.isCancelled, !request.isCancelled {
                if error == nil {
                    interruptedRead = nil
                } else if let interruption, interruptedRead == nil {
                    interruptedRead = (key, interruption.failure)
                }
            }
            return tasks.removeValue(forKey: key)?.completion
        }
        completion?.finish(interruption?.cause ?? error)
    }

    // MARK: - Serving

    private func serve(
        _ dataRequest: AVAssetResourceLoadingDataRequest,
        request: AVAssetResourceLoadingRequest
    ) async throws {
        let offset = Int(dataRequest.currentOffset)
        let total = prepared.totalSize
        // Serve to the end of the resource only when AVFoundation requests it.
        let length =
            dataRequest.requestsAllDataToEndOfResource
            ? total - offset
            : Int(dataRequest.requestedOffset) + dataRequest.requestedLength - offset
        let slices = prepared.blockMap.slices(offset: offset, length: max(0, length))

        // After a jump the read-ahead goes on from here while the first block still loads, not from the old place.
        lock.withLock { lastForwardPrefetchOffset = offset }

        var served = 0
        var cacheHits = 0
        var cacheMisses = 0
        for slice in slices {
            try checkOpen()
            guard let block = prepared.block(at: slice.blockIndex) else {
                throw StreamingError.missingBlockForSlice(slice.blockIndex)
            }
            let (clear, hit) = try await decryptedBlock(block, priority: .immediate)
            if hit { cacheHits += 1 } else { cacheMisses += 1 }
            let from = slice.inBlock.lower
            let to = slice.inBlock.upper
            guard from < to else { continue }
            guard clear.count >= to else {
                throw StreamingError.decryptedBlockLengthMismatch(
                    blockIndex: block.index, expected: block.clearSize, actual: clear.count)
            }
            try lock.withLock {
                guard !isClosed, !Task.isCancelled else { throw CancellationError() }
                dataRequest.respond(with: clear.subdata(in: from..<to))
            }
            served += to - from
            // Per block, not per request: one open-ended request can span the whole file, and the
            // read-ahead must keep moving while it is served.
            scheduleForwardPrefetch(afterClearOffset: offset + served, reason: "blockServed")
        }

        emitDiagnostics(
            [
                "strategy": "range",
                "contentLength": "\(total)",
                "contentType": prepared.contentTypeUTI,
                "rangeRequested": "\(offset)-\(offset + max(0, length))",
                "rangeServed": "\(offset)-\(offset + served)",
                "cacheHit": "\(cacheHits)",
                "cacheMiss": "\(cacheMisses)",
                "bytesServed": "\(served)",
            ])
    }

    /// Demand and prefetch claim the same encrypted fetch before any cache lookup.
    func decryptedBlock(
        _ block: VideoBlock, priority: ProtonRequestPriority
    ) async throws -> (Data, hit: Bool) {
        if priority == .immediate {
            return try await source.withDemandPriority { [self] in
                try await resolvedDecryptedBlock(block, priority: priority)
            }
        }
        return try await resolvedDecryptedBlock(block, priority: priority)
    }

    private func resolvedDecryptedBlock(
        _ block: VideoBlock, priority: ProtonRequestPriority
    ) async throws -> (Data, hit: Bool) {
        try checkOpen()
        if let recent = try await decryptedBlocks.recent(block.index) {
            try checkOpen()
            return (recent, true)
        }
        guard block.clearSize > 0 else { return (Data(), false) }
        let encrypted = try await sharedEncryptedBlock(block, priority: priority)
        try checkOpen()
        let clear = try await decryptedBlocks.block(block.index) { [crypto, prepared, cache] in
            try prepared.decrypt(encrypted, of: block, crypto: crypto, readFrom: cache)
        }
        try checkOpen()
        return (clear, encrypted.cached != nil)
    }

    private func sharedEncryptedBlock(
        _ block: VideoBlock, priority: ProtonRequestPriority, canRetryPrefetch: Bool = true
    ) async throws -> VideoByteRangeCache.EncryptedBlock {
        try checkOpen()
        let fetch = try lock.withLock { () throws -> EncryptedFetch in
            guard !isClosed else { throw CancellationError() }
            if let existing = encryptedFetches[block.index] { return existing }
            let id = UUID()
            let completion = VideoPrefetchCompletion()
            let handle = ProtonRequestGovernor.PriorityHandle(priority: priority)
            let task = Task { [weak self] () throws -> VideoByteRangeCache.EncryptedBlock in
                defer { completion.finish() }
                guard let self else { throw CancellationError() }
                defer {
                    self.lock.withLock {
                        if self.encryptedFetches[block.index]?.id == id {
                            self.encryptedFetches.removeValue(forKey: block.index)
                        }
                    }
                }
                return try await self.admitted { [self] in
                    try await self.fetchEncryptedBlock(block, priority: priority, priorityHandle: handle)
                }
            }
            let created = EncryptedFetch(
                id: id, task: task, completion: completion, priorityHandle: handle,
                startedAsPrefetch: priority != .immediate)
            encryptedFetches[block.index] = created
            return created
        }
        if priority == .immediate { await source.promoteDemand(fetch.priorityHandle) }
        do {
            try await fetch.completion.wait()
            try checkOpen()
            return try await fetch.task.value
        } catch {
            try checkOpen()
            guard priority == .immediate, fetch.startedAsPrefetch, canRetryPrefetch else { throw error }
            // Failed speculative work may be retried once by demand, inside the same upload suspension.
            return try await sharedEncryptedBlock(block, priority: priority, canRetryPrefetch: false)
        }
    }

    private func fetchEncryptedBlock(
        _ block: VideoBlock, priority: ProtonRequestPriority,
        priorityHandle: ProtonRequestGovernor.PriorityHandle
    ) async throws -> VideoByteRangeCache.EncryptedBlock {
        let result = try await cache.encryptedBlock(
            prepared.revision, block: block.index, ownerGeneration: ownerGeneration,
            publicationOwner: publicationOwner
        ) {
            try checkOpen()
            let (start, together) = (ContinuousClock.now, lock.withLock { parallelLoads.count })
            let uid = prepared.revision.uid
            let token = source.connectionLoss.restorationToken(for: uid)
            do {
                let encrypted = try await source.encryptedBlockData(
                    block, priority: priority, priorityHandle: priorityHandle)
                let seconds = (ContinuousClock.now - start) / .seconds(1)
                lock.withLock { parallelLoads.loaded(bytes: encrypted.count, seconds: seconds, together: together) }
                try checkOpen()
                return encrypted
            } catch {
                guard ConnectionLossWait.isConnectionFailure(error),
                    let failure = ConnectionLossWait.PublishedFailure(uid: uid, after: token)
                else { throw error }
                throw InterruptedBlock(cause: error, failure: failure)
            }
        }
        try checkOpen()
        return result
    }

    /// Starts warming the blocks immediately after the bytes AVFoundation just consumed. This matters
    /// on reopen/resume: the first requested range may be fully cached and play instantly, but without
    /// read-ahead the next uncached block is only requested when playback reaches the edge.
    ///
    /// Driven from a single point (after each served block) since served bytes reflect actual progress. The
    /// read-ahead set is found with a binary search instead of a linear filter over every block, and a
    /// repeat at the same `clearOffset` is skipped wholesale (a seek changes the offset and re-schedules).
    /// Returns the blocks whose loading or decryption it started.
    ///
    /// A nil `clearOffset` goes on from the last position. That happens when a load succeeds and leaves room for the next.
    @discardableResult
    func scheduleForwardPrefetch(afterClearOffset clearOffset: Int?, reason: String) -> [Int] {
        let start = lock.withLock { () -> Int? in
            guard !isClosed else { return nil }
            guard let clearOffset else { return lastForwardPrefetchOffset < 0 ? nil : lastForwardPrefetchOffset }
            guard clearOffset != lastForwardPrefetchOffset else { return nil }
            lastForwardPrefetchOffset = clearOffset
            return clearOffset
        }
        guard let clearOffset = start else {
            PhotoDiagnostics.shared.increment("perf.videoPrefetchDeduped")
            emitDiagnostics(
                [
                    "strategy": "prefetch", "reason": reason,
                    "scheduled": "false", "deduped": "true",
                ], throttleSeconds: 0.5)
            return []
        }
        let position = prepared.blockMap.forwardBlocks(afterClearOffset: clearOffset, count: 1).first
        // Scrubbing reads a few bytes at each stop. The deep window starts only where reading goes on into a second
        // block, or the windows of all the stops share the line with the block that the player waits for.
        let isReadingOn =
            position.flatMap { prepared.block(at: $0.index - 1) }.map { decryptedBlocks.contains($0.index) } ?? true
        let storesBlocks = cache.storesBlocks
        let decryptedCount =
            isReadingOn && !storesBlocks
            ? min(Self.memoryPrefetchBlockCount, decryptedBlocks.capacity / 2) : forwardPrefetchBlockCount
        let window = prepared.blockMap
            .forwardBlocks(
                afterClearOffset: clearOffset,
                count: isReadingOn && storesBlocks ? lock.withLock { deepPrefetchBlockCount } : decryptedCount
            )
            .compactMap { prepared.block(at: $0.index) }
        var started: [Int] = []
        for (position, block) in window.enumerated() {
            let isReady = decryptedBlocks.contains(block.index) || cache.contains(prepared.revision, block: block.index)
            guard isReady || lock.withLock({ prefetchTasks.count < parallelLoads.count }) else { break }
            // Beyond the hot window keep the bytes encrypted on disk. Decrypting them early would cost
            // about 4 MB of memory per block for content the player may never reach.
            let isStarted =
                position < decryptedCount
                ? schedulePrefetch(block, reason: reason) : scheduleEncryptedWarm(block, reason: reason)
            if isStarted { started.append(block.index) }
        }
        return started
    }

    /// Fetches one block's encrypted bytes into the disk cache without decrypting them. A block that is there already
    /// needs no work: reading it would only delay the blocks that the player waits for.
    private func scheduleEncryptedWarm(_ block: VideoBlock, reason: String) -> Bool {
        guard !decryptedBlocks.contains(block.index),
            !cache.contains(prepared.revision, block: block.index)
        else { return false }
        let scheduled = startPrefetchTask(for: block) { loader in
            do {
                try await loader.admitted { [loader] in
                    _ = try await loader.sharedEncryptedBlock(block, priority: .foregroundPrefetch)
                }
                return loader.cache.contains(loader.prepared.revision, block: block.index)
            } catch is CancellationError {
            } catch {
                loader.emitDiagnostics(
                    [
                        "strategy": "deepWarm",
                        "block": "\(block.index)", "reason": reason,
                        "error": String(describing: type(of: error)),
                    ], throttleSeconds: 0.5)
            }
            return false
        }
        if scheduled { PhotoDiagnostics.shared.increment("perf.videoDeepWarmScheduled") }
        return scheduled
    }

    /// Registers one background task for `block` unless the loader is closed or already works on that block, and
    /// removes the registration when `work` ends. Returns whether the task started.
    ///
    /// `work` returns whether the block is ready now. Only then the read-ahead goes on by itself. Otherwise it would
    /// load the same block again without end, so it waits for the next block that the player reads.
    private func startPrefetchTask(
        for block: VideoBlock, work: @escaping @Sendable (ProtonVideoResourceLoader) async -> Bool
    ) -> Bool {
        lock.withLock { () -> Bool in
            guard !isClosed, prefetchTasks[block.index] == nil else { return false }
            let taskID = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                let isReady = await work(self)
                self.lock.withLock {
                    guard self.prefetchTasks[block.index]?.id == taskID else { return }
                    self.prefetchTasks.removeValue(forKey: block.index)
                }
                if isReady { self.scheduleForwardPrefetch(afterClearOffset: nil, reason: "blockLoaded") }
            }
            prefetchTasks[block.index] = PrefetchTask(id: taskID, task: task)
            return true
        }
    }

    @discardableResult
    private func schedulePrefetch(
        _ block: VideoBlock,
        reason: String,
        priority: ProtonRequestPriority = .foregroundPrefetch
    ) -> Bool {
        guard !decryptedBlocks.contains(block.index) else {
            PhotoDiagnostics.shared.increment("perf.videoPrefetchDeduped")
            return false
        }

        let scheduled = startPrefetchTask(for: block) { loader in
            do {
                let (_, hit) = try await loader.admitted { [loader] in
                    try await loader.decryptedBlock(block, priority: priority)
                }
                loader.emitDiagnostics(
                    [
                        "strategy": "prefetch",
                        "block": "\(block.index)",
                        "reason": reason,
                        "cacheHit": "\(hit)",
                    ], throttleSeconds: 0.5)
                return true
            } catch is CancellationError {
            } catch {
                loader.emitDiagnostics(
                    [
                        "strategy": "prefetch",
                        "block": "\(block.index)",
                        "reason": reason,
                        "error": String(describing: type(of: error)),
                    ], throttleSeconds: 0.5)
            }
            return false
        }
        if scheduled {
            PhotoDiagnostics.shared.increment("perf.videoPrefetchScheduled")
            emitDiagnostics(
                [
                    "strategy": "prefetch", "reason": reason,
                    "block": "\(block.index)", "scheduled": "true", "deduped": "false",
                ], throttleSeconds: 0.5)
        } else {
            PhotoDiagnostics.shared.increment("perf.videoPrefetchDeduped")
        }
        return scheduled
    }

    /// Sends one `VideoStream` event through the diagnostics seam. Production passes no sink,
    /// so every event reaches the shared singleton with the same fields and throttle as before.
    private func emitDiagnostics(_ fields: [String: String], throttleSeconds: TimeInterval = 0) {
        if let diagnostics {
            diagnostics("VideoStream", fields)
        } else {
            PhotoDiagnostics.shared.emit("VideoStream", fields, throttleSeconds: throttleSeconds)
        }
    }
}

/// How many blocks the read-ahead loads at the same time. The two blocks that opening needs load alone. After that the
/// number doubles as long as this raises the total rate by a tenth, but at least four load together.
struct VideoParallelLoads {
    private(set) var count = 2
    var canGrow = false
    private var isSettled = false
    private var bestRate = 0.0
    private var roundRate = 0.0
    private var roundLoads = 0

    /// The fastest load of a round stands for all, so one transfer that hangs does not count. `together` is `count` at
    /// the start of the load. A load that started with another number says nothing about this one.
    mutating func loaded(bytes: Int, seconds: Double, together: Int) {
        guard together == count else { return }
        roundRate = max(roundRate, Double(count * bytes) / max(seconds, 0.001))
        roundLoads += 1
        guard canGrow, roundLoads >= count else { return }
        if !isSettled {
            let isFaster = roundRate > bestRate * 1.1
            isSettled = !isFaster || count == 8
            if isFaster { bestRate = roundRate }
            count = isFaster ? min(count * 2, 8) : 4
        } else if !(bestRate / 2...bestRate * 2).contains(roundRate) {
            self = VideoParallelLoads(canGrow: true)  // the connection changed, so measure again
        }
        (roundRate, roundLoads) = (0, 0)
    }
}

extension ProtonVideoResourceLoader {
    /// Range loads run after the viewer's open call returned, so they name their own cause.
    fileprivate func admitted<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let requestCause else { return try await admission.withAdmission(operation) }
        return try await requestCause.run { try await admission.withAdmission(operation) }
    }
}
