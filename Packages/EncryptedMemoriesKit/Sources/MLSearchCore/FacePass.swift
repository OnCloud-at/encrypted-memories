import PhotosCore

public enum FacePreviewFailure: Error {
    case undecodable
}

/// Finds the faces of one photo and turns each face into a vector.
public protocol FaceAnalyzer: Sendable {
    var version: FaceAnalysisVersion { get }

    /// The faces of the photo, or nil without a readable image on this device: such a photo keeps the faces that it has.
    /// Check authorization after every suspension, before starting another operation.
    func faces(in input: FaceAnalysisInput, check: @Sendable () async throws -> Void) async throws -> [DetectedFace]?

    /// Drops what the next call can load again.
    func releaseMemory() async
}

/// Analyses the photos of a library in small steps. The caller decides when a step runs, so heat, memory, battery and
/// visible work stay the decision of the shared resource coordinator.
public actor FacePass {
    private let store: SQLiteFaceStore
    private let analyzer: any FaceAnalyzer
    private let access: FaceRecognitionAccess
    private let clock: @Sendable () -> ContinuousClock.Instant
    private var queue: FacePhotoQueue
    private var revision: UInt64 = 0
    var remaining: Int { queue.remaining }
    var deferredPhotos: Int { queue.deferred }
    var nextCheck: ContinuousClock.Instant? { queue.nextCheck }
    private(set) var interrupted: PhotoUID?
    private(set) var inputError: (any Error)?
    private var batchLimit: Int?

    package init(
        store: SQLiteFaceStore, analyzer: any FaceAnalyzer, access: FaceRecognitionAccess,
        delay: Duration = .seconds(60), retryDelay: Duration = .seconds(120),
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.store = store
        self.analyzer = analyzer
        self.access = access
        self.clock = clock
        queue = FacePhotoQueue(delay: delay, retryDelay: retryDelay)
    }

    public func prepare(library: [PhotoUID]) throws {
        try Task.checkCancellation()
        revision &+= 1
        queue.prepare(library, now: clock())
        batchLimit = nil
    }

    private struct Stopped: Error {}

    /// One bounded transaction per turn. Only an authoritative, unchanged inventory may start or commit work.
    /// Cancellation and a failed commit keep all uncommitted inputs.
    public func runStep(
        maximumPhotos: Int, now: ContinuousClock.Instant? = nil,
        isCurrent: @Sendable () async -> Bool = { true }, shouldContinue: @Sendable () -> Bool
    ) async throws -> Bool {
        interrupted = nil
        inputError = nil
        let initial = revision
        @Sendable func check() async throws {
            try Task.checkCancellation()
            guard await isCurrent(), shouldContinue() else { throw Stopped() }
            try access.check()
        }
        guard await isCurrent(), shouldContinue(), initial == revision else { return true }
        try access.check()
        try queue.fill(at: now ?? clock(), previews: access.previews) {
            try store.current($0, version: analyzer.version)
        }
        revision &+= 1
        let turn = revision
        let slots = queue.slots(min(maximumPhotos, batchLimit ?? maximumPhotos))
        var batch: [FaceAnalysis] = []
        var skipped: [PhotoUID: FacePhotoQueue.Hold] = [:]
        var tried = 0
        var sampling = false
        do {
            for slot in slots {
                try await check()
                guard turn == revision else { return remaining > 0 }
                let uid = slot.uid
                tried += 1
                guard try store.canAnalyze(uid) else {
                    skipped[uid] = .later
                    continue
                }
                do {
                    let found = try await analyzer.faces(in: access.previews.begin(uid), check: check)
                    if let found, found.allSatisfy({ $0.normalized(for: analyzer.version) != nil }) {
                        batch.append(FaceAnalysis(uid: uid, faces: found))
                    } else {
                        skipped[uid] = found == nil ? .missed : .failed
                    }
                } catch FacePreviewFailure.undecodable {
                    skipped[uid] = .parked
                } catch let stop as Stopped {
                    throw stop
                } catch is CancellationError {
                    // A purge can interrupt the model load. Leave this photo due and recheck before writing.
                    interrupted = uid
                    tried -= 1
                    break
                } catch {
                    skipped[uid] = .failed
                    if inputError == nil { inputError = error }
                }
            }
            repeat {
                try await check()
                guard turn == revision else { return remaining > 0 }
                if batch.isEmpty { break }
                if let damaged = try store.writeBatch(
                    batch, version: analyzer.version, in: queue.library, access: access)
                {
                    for uid in damaged { skipped[uid] = .later }
                    break
                }
                sampling = true
                await Task.yield()
            } while true
        } catch is Stopped {
            // Sampling retains its cursor. Only expire inputs while the same library is still authorized.
            guard tried > 0, !sampling, await isCurrent(), turn == revision, !Task.isCancelled else {
                return remaining > 0
            }
            guard slots.count == 1, batchLimit == 1 else {
                batchLimit = max(1, slots.count / 2)
                return remaining > 0
            }
            skipped[slots[0].uid] = .later
        }
        for slot in slots.prefix(tried) {
            let hold = skipped[slot.uid]
            if hold == nil { access.previews.committed(slot.uid) }
            queue.retire(slot, hold: hold)
        }
        queue.finish(clock())
        if remaining == 0 { await releaseMemory() }
        return remaining > 0
    }

    public func releaseMemory() async {
        store.releaseMemory()
        await analyzer.releaseMemory()
    }
}
