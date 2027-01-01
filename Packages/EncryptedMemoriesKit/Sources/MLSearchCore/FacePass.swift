import PhotosCore

public enum FacePreviewFailure: Error {
    case undecodable(version: String)
}

/// Finds the faces of one photo and turns each face into a vector.
public protocol FaceAnalyzer: Sendable {
    var version: FaceAnalysisVersion { get }

    /// The faces of the photo, or nil without a readable image on this device: such a photo keeps the faces that it has.
    /// Check authorization after every suspension, before starting another operation.
    func faces(in uid: PhotoUID, check: @Sendable () async throws -> Void) async throws -> [DetectedFace]?

    /// Checks the cached preview identity without decoding it.
    func previewHasChanged(for uid: PhotoUID, since version: String) -> Bool

    /// Drops what the next call can load again.
    func releaseMemory() async
}

/// Analyses the photos of a library in small steps. The caller decides when a step runs, so heat, memory, battery and
/// visible work stay the decision of the shared resource coordinator.
public actor FacePass {
    private let store: SQLiteFaceStore
    private let analyzer: any FaceAnalyzer
    private let access: FaceRecognitionAccess
    /// The photos without a current analysis, next one last.
    private var due: [PhotoUID] = [] {
        didSet { revision &+= 1 }
    }
    private var revision: UInt64 = 0
    private var pending: ArraySlice<PhotoUID> = []
    private var libraryUIDs: Set<PhotoUID> = []
    /// Photos of the library that wait for a step.
    var remaining: Int { due.count + pending.count }
    private var deferred: [PhotoUID] = []
    private var rejectedPreviews: [PhotoUID: String] = [:]
    var deferredPhotos: Int { deferred.count }
    private(set) var interrupted: PhotoUID?
    private var batchLimit: Int?

    package init(store: SQLiteFaceStore, analyzer: any FaceAnalyzer, access: FaceRecognitionAccess) {
        self.store = store
        self.analyzer = analyzer
        self.access = access
    }

    /// Keep a cursor into the immutable inventory. A step opens at most one page of markers.
    public func prepare(library: [PhotoUID]) throws {
        try Task.checkCancellation()
        pending = library[...]
        libraryUIDs = Set(library)
        rejectedPreviews = rejectedPreviews.filter { libraryUIDs.contains($0.key) }
        due = []
        deferred = []
        batchLimit = nil
    }

    /// The caller has verified that the model and the complete library are unchanged.
    func retryDeferred() {
        due = deferred.reversed()
        deferred = []
    }

    private struct Stopped: Error {}

    /// One bounded transaction per turn. Only an authoritative, unchanged inventory may start or commit work.
    /// Deferred photos wait for the next sweep. Cancellation and a failed commit keep all uncommitted inputs.
    public func runStep(
        maximumPhotos: Int, isCurrent: @Sendable () async -> Bool = { true }, shouldContinue: @Sendable () -> Bool
    ) async throws -> Bool {
        interrupted = nil
        @Sendable func check() async throws {
            try Task.checkCancellation()
            guard await isCurrent(), shouldContinue() else { throw Stopped() }
            try access.check()
        }
        if due.isEmpty && !pending.isEmpty {
            let initial = revision
            guard await isCurrent(), shouldContinue(), initial == revision else { return true }
            try Task.checkCancellation()
            let page = pending.prefix(SQLiteFaceStore.photosPerRemoval)
            let current = try store.current(page, version: analyzer.version)
            due = page.reversed().filter { !current.contains($0) }
            pending.removeFirst(page.count)
        }
        let queue = revision
        let count = min(maximumPhotos, batchLimit ?? maximumPhotos, due.count)
        var batch: [FaceAnalysis] = []
        var skipped: [PhotoUID] = []
        var failure: (any Error)?
        var tried = 0
        var sampling = false
        do {
            for _ in 0..<count {
                try await check()
                guard queue == revision else { return remaining > 0 }
                let uid = due[due.count - tried - 1]
                tried += 1
                guard try store.canAnalyze(uid) else {
                    skipped.append(uid)
                    continue
                }
                do {
                    if let rejected = rejectedPreviews[uid], !analyzer.previewHasChanged(for: uid, since: rejected) {
                        skipped.append(uid)
                        continue
                    }
                    rejectedPreviews.removeValue(forKey: uid)
                    let found = try await analyzer.faces(in: uid, check: check)
                    if let found, found.allSatisfy({ $0.normalized(for: analyzer.version) != nil }) {
                        batch.append(FaceAnalysis(uid: uid, faces: found))
                    } else {
                        skipped.append(uid)
                    }
                } catch FacePreviewFailure.undecodable(let version) {
                    rejectedPreviews[uid] = version
                    skipped.append(uid)
                } catch let stop as Stopped {
                    throw stop
                } catch is CancellationError {
                    // A purge can interrupt the model load. Leave this photo due and recheck the step before writing.
                    interrupted = uid
                    tried -= 1
                    break
                } catch {
                    skipped.append(uid)
                    failure = error
                    break
                }
            }
            repeat {
                try await check()
                guard queue == revision else { return remaining > 0 }
                if batch.isEmpty { break }
                if let damaged = try store.writeBatch(batch, version: analyzer.version, in: libraryUIDs, access: access)
                {
                    skipped += damaged
                    break
                }
                sampling = true
                await Task.yield()
            } while true
        } catch is Stopped {
            // Sampling retains its cursor. Only expire inputs while the same library is still authorized.
            guard tried > 0, !sampling, await isCurrent(), queue == revision, !Task.isCancelled else {
                return remaining > 0
            }
            if count == 1, batchLimit == 1 {
                deferred.append(due.removeLast())
                if remaining == 0 { await releaseAnalysisMemory() }
            } else {
                batchLimit = max(1, count / 2)
            }
            return remaining > 0
        }
        deferred += skipped
        due.removeLast(tried)
        if let failure { throw failure }
        if remaining == 0 { await releaseAnalysisMemory() }
        return remaining > 0
    }

    public func releaseMemory() async {
        rejectedPreviews.removeAll()
        await releaseAnalysisMemory()
    }

    private func releaseAnalysisMemory() async {
        store.releaseMemory()
        await analyzer.releaseMemory()
    }
}
