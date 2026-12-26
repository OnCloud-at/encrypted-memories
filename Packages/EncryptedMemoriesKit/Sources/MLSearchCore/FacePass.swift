import PhotosCore

/// Finds the faces of one photo and turns each face into a vector.
public protocol FaceAnalyzer: Sendable {
    var version: FaceAnalysisVersion { get }

    /// The faces of the photo, or nil without a readable image on this device: such a photo keeps the faces that it has.
    /// Throws when the analysis fails.
    func faces(in uid: PhotoUID) async throws -> [DetectedFace]?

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
    /// Photos of the library that wait for a step.
    var remaining: Int { due.count }
    /// A photo without an image or with an error waits for the next `prepare`.
    private(set) var deferredPhotos = 0

    package init(store: SQLiteFaceStore, analyzer: any FaceAnalyzer) {
        self.store = store
        self.analyzer = analyzer
    }

    /// Finds the photos without a current analysis. It reads the marker of every photo, so call it after a library
    /// change or a run of new thumbnails, not for each thumbnail. `library` is in the order of the analysis, lists each
    /// photo once and uses the photo IDs of the store.
    public func prepare(library: [PhotoUID]) throws {
        let current = try store.analyzedPhotos(version: analyzer.version)
        due = library.reversed().filter { !current.contains($0) }
        deferredPhotos = 0
    }

    /// One bounded transaction per turn. Only an authoritative, unchanged inventory may start or commit work.
    /// Deferred photos wait for the next sweep. Cancellation and a failed commit keep all uncommitted inputs.
    public func runStep(
        maximumPhotos: Int, isCurrent: @Sendable () async -> Bool = { true }, shouldContinue: @Sendable () -> Bool
    ) async throws -> Bool {
        let queue = revision
        var batch: [FaceAnalysis] = []
        var failure: (any Error)?
        var tried = 0
        for _ in 0..<maximumPhotos {
            guard tried < due.count, shouldContinue(), await isCurrent() else { break }
            try Task.checkCancellation()
            guard queue == revision else { return !due.isEmpty }
            let uid = due[due.count - tried - 1]
            do {
                let found = try await analyzer.faces(in: uid)
                try Task.checkCancellation()
                guard queue == revision else { return !due.isEmpty }
                if let found { batch.append(FaceAnalysis(uid: uid, faces: found)) }
            } catch {
                try Task.checkCancellation()
                failure = error
            }
            tried += 1
            if failure != nil { break }
        }
        repeat {
            guard await isCurrent(), queue == revision else { return !due.isEmpty }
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
        if due.isEmpty { await releaseMemory() }
        return !due.isEmpty
    }

    public func releaseMemory() async {
        store.releaseMemory()
        await analyzer.releaseMemory()
    }
}
