import PhotosCore

/// Finds the faces of one photo and turns each face into a vector.
public protocol FaceAnalyzer: Sendable {
    var version: FaceAnalysisVersion { get }

    /// The faces of the photo, or nil without a readable image on this device: such a photo keeps the faces that it has.
    /// Check authorization after every suspension, before starting another operation.
    func faces(in uid: PhotoUID, check: @Sendable () async throws -> Void) async throws -> [DetectedFace]?

    /// Drops what the next call can load again.
    func releaseMemory() async
}

/// Analyses the photos of a library in small steps. The caller decides when a step runs, so heat, memory, battery and
/// visible work stay the decision of the shared resource coordinator.
public actor FacePass {
    private let store: SQLiteFaceStore
    private let analyzer: any FaceAnalyzer
    /// The photos without a current analysis, next one last.
    private var due: [PhotoUID] = [] {
        didSet { revision &+= 1 }
    }
    private var revision: UInt64 = 0
    private var pending: ArraySlice<PhotoUID> = []
    /// Photos of the library that wait for a step.
    var remaining: Int { due.count + pending.count }
    /// A photo without an image or with an error waits for the next `prepare`.
    private(set) var deferredPhotos = 0

    package init(store: SQLiteFaceStore, analyzer: any FaceAnalyzer) {
        self.store = store
        self.analyzer = analyzer
    }

    /// Keep a cursor into the immutable inventory. A step opens at most one page of markers.
    public func prepare(library: [PhotoUID]) throws {
        try Task.checkCancellation()
        pending = library[...]
        due = []
        deferredPhotos = 0
    }

    private struct Stopped: Error {}

    /// One bounded transaction per turn. Only an authoritative, unchanged inventory may start or commit work.
    /// Deferred photos wait for the next sweep. Cancellation and a failed commit keep all uncommitted inputs.
    public func runStep(
        maximumPhotos: Int, isCurrent: @Sendable () async -> Bool = { true }, shouldContinue: @Sendable () -> Bool
    ) async throws -> Bool {
        @Sendable func check() async throws {
            try Task.checkCancellation()
            guard await isCurrent(), shouldContinue() else { throw Stopped() }
            try Task.checkCancellation()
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
        var batch: [FaceAnalysis] = []
        var failure: (any Error)?
        var tried = 0
        for _ in 0..<maximumPhotos {
            guard tried < due.count else { break }
            guard await isCurrent(), shouldContinue() else { return true }
            try Task.checkCancellation()
            guard queue == revision else { return remaining > 0 }
            let uid = due[due.count - tried - 1]
            do {
                let found = try await analyzer.faces(in: uid, check: check)
                try Task.checkCancellation()
                guard queue == revision else { return remaining > 0 }
                if let found, found.allSatisfy({ $0.normalized(for: analyzer.version) != nil }) {
                    batch.append(FaceAnalysis(uid: uid, faces: found))
                }
            } catch is Stopped {
                return true
            } catch {
                try Task.checkCancellation()
                failure = error
            }
            tried += 1
            if failure != nil { break }
        }
        repeat {
            guard await isCurrent(), shouldContinue(), queue == revision else { return remaining > 0 }
            try Task.checkCancellation()
            if batch.isEmpty { break }
            if let deferred = try store.writeBatch(batch, version: analyzer.version) {
                deferredPhotos += deferred
                break
            }
            guard shouldContinue() else { return true }
            await Task.yield()
        } while true
        deferredPhotos += tried - batch.count
        due.removeLast(tried)
        if let failure { throw failure }
        if remaining == 0 { await releaseMemory() }
        return remaining > 0
    }

    public func releaseMemory() async {
        store.releaseMemory()
        await analyzer.releaseMemory()
    }
}
