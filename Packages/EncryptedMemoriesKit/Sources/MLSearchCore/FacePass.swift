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
    private var due: [PhotoUID] = []
    /// Photos of the library that wait for a step.
    var remaining: Int { due.count }
    /// A photo without an image or with an error waits for the next `prepare`.
    private(set) var leftPhotosBehind = false

    public init(store: SQLiteFaceStore, analyzer: any FaceAnalyzer) {
        self.store = store
        self.analyzer = analyzer
    }

    /// Finds the photos without a current analysis. It reads the marker of every photo, so call it after a library
    /// change or a run of new thumbnails, not for each thumbnail. `library` is in the order of the analysis, lists each
    /// photo once and uses the photo IDs of the store.
    public func prepare(library: [PhotoUID]) throws {
        let current = try store.analyzedPhotos(version: analyzer.version)
        due = library.reversed().filter { !current.contains($0) }
        leftPhotosBehind = false
    }

    /// Analyses at most `maximumPhotos` photos, each with its own commit. Returns false when no photo is left. Run one
    /// step at a time.
    ///
    /// Each photo is tried at most once per `prepare`. A photo without an image, or with an error, waits for the next
    /// `prepare` and never blocks the others. After an error the caller pauses and then goes on with the next step. A
    /// cancelled step throws and keeps its photo. A locked library has no images: do not run a step then. Call
    /// `releaseMemory` when the steps stop early or memory is low.
    public func runStep(maximumPhotos: Int, shouldContinue: @Sendable () -> Bool) async throws -> Bool {
        for _ in 0..<maximumPhotos {
            guard shouldContinue(), let uid = due.last else { break }
            do {
                let faces = try await analyzer.faces(in: uid)
                // A cancelled read looks like a missing image.
                try Task.checkCancellation()
                // `prepare` can run during the analysis: a photo that it dropped is not stored.
                guard let index = due.lastIndex(of: uid) else { continue }
                if let faces {
                    try store.replaceFaces([FaceAnalysis(uid: uid, faces: faces)], version: analyzer.version)
                } else {
                    leftPhotosBehind = true
                }
                due.remove(at: index)
            } catch {
                try Task.checkCancellation()
                due.removeAll { $0 == uid }
                leftPhotosBehind = true
                throw error
            }
        }
        if due.isEmpty { await releaseMemory() }
        return !due.isEmpty
    }

    public func releaseMemory() async {
        store.releaseMemory()
        await analyzer.releaseMemory()
    }
}
