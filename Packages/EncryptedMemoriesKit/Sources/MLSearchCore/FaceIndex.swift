import Foundation
import PhotosCore

/// The people of one account: the face store, the face model and the face pass. It belongs to Smart Search: its
/// lifecycle opens it, runs the pass in the indexing loop and deletes the files when Smart Search is turned off.
public actor FaceIndex {
    /// After this many errors in a row the pass waits for the next wake.
    private static let maximumConsecutiveErrors = 3

    /// What the pass works on. Another model or another library needs a new `prepare`.
    private struct Work: Equatable {
        let model: MLModelCatalogEntry
        let library: UInt64
    }

    /// What the indexing loop does next for the people.
    enum Need: Sendable {
        case nothing
        /// Work waits until this time has passed.
        case rest(Duration)
        /// Call `removeMissingPhotos`. It needs no model and no indexing permission.
        case removal
        /// Call `runStep` for this library.
        case analysis(library: UInt64)
    }

    /// The state of the pass after a step.
    struct Step: Sendable {
        let hasMore: Bool
        let photos: Int
        let remaining: Int
    }

    /// Nil until the first sweep. Unavailable thumbnails still count as unfinished.
    private var fraction: Double?

    func progress(for library: UInt64) -> Double? {
        prepared?.library == library ? fraction : nil
    }

    private let layout: MLModelInstallLayout
    private let installer: MLModelInstaller
    private let makeStore: @Sendable () -> SQLiteFaceStore?
    private let makeAnalyzer: @Sendable (MLInstalledModel) async throws -> any FaceAnalyzer
    private let retryDelay: Duration
    private let restBetweenSweeps: Duration

    private(set) var store: SQLiteFaceStore?
    private var active: (model: MLModelCatalogEntry, pass: FacePass)?
    /// The model whose installed files were checked. An error of the pass asks for a new check.
    private var verified: MLModelCatalogEntry?
    private var installation: Task<Void, Never>?
    private var nextInstallation: ContinuousClock.Instant?
    /// The work of the last successful `prepare`, and its number of photos.
    private var prepared: Work?
    private var photos = 0
    /// The work and the wake at which the pass stopped, and whether photos wait for a later wake.
    private var stopped: (work: Work, wake: UInt64, leftPhotosBehind: Bool)?
    private var consecutiveErrors = 0
    /// The library whose missing photos are gone from the store.
    private var cleanedLibrary: UInt64?
    private var nextSweep = ContinuousClock.now
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// `retryDelay` is the shortest time between two downloads of the model that fail. `restBetweenSweeps` is the
    /// shortest time between two reads of all markers (about 0.2 s for 100,000 photos on a Mac): a new library or new
    /// thumbnails in the meantime wait for the next one.
    package init(
        layout: MLModelInstallLayout, installer: MLModelInstaller, retryDelay: Duration = .seconds(120),
        restBetweenSweeps: Duration = .seconds(60),
        makeStore: @escaping @Sendable () -> SQLiteFaceStore?,
        makeAnalyzer: @escaping @Sendable (MLInstalledModel) async throws -> any FaceAnalyzer
    ) {
        self.layout = layout
        self.installer = installer
        self.retryDelay = retryDelay
        self.restBetweenSweeps = restBetweenSweeps
        self.makeStore = makeStore
        self.makeAnalyzer = makeAnalyzer
    }

    // MARK: - People

    /// Reads people and faces. Nil while Smart Search is off.
    func read<Result: Sendable>(_ body: @Sendable (SQLiteFaceStore) throws -> Result) throws -> Result? {
        try store.map(body)
    }

    /// One element now and one after each change of people or faces.
    func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            observers[id] = continuation
            continuation.yield()
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    func notifyObservers() { for observer in observers.values { observer.yield() } }

    // MARK: - Lifecycle

    func open() {
        guard store == nil else { return }
        store = makeStore()
        notifyObservers()
    }

    /// Call after the indexing loop ended. Ends a model download too, so the caller can delete the files.
    func close() async {
        installation?.cancel()
        await installation?.value
        installation = nil
        nextInstallation = nil
        await releaseMemory()
        active = nil
        verified = nil
        prepared = nil
        stopped = nil
        consecutiveErrors = 0
        cleanedLibrary = nil
        nextSweep = .now
        store?.close()
        store = nil
        fraction = nil
        notifyObservers()
    }

    func releaseMemory() async { await active?.pass.releaseMemory() }

    // MARK: - Pass

    /// The next work for this library. `wake` rises with every change that can make missing images appear. Without an
    /// installed model it starts the download and calls `installed` at its end.
    func need(
        model entry: MLModelCatalogEntry?, allowsInstallation: Bool, library: UInt64, wake: UInt64,
        installed: @escaping @Sendable () async -> Void
    ) -> Need {
        guard store != nil else { return .nothing }
        let rest = ContinuousClock.now.duration(to: nextSweep)
        guard cleanedLibrary == library else {
            guard rest > .zero else { return .removal }
            // A running pass goes on with its library, so frequent changes during a backup do not stop it.
            if let prepared, prepared.model == entry, stopped == nil { return .analysis(library: prepared.library) }
            return .rest(rest)
        }
        guard let entry, let plan = entry.downloadPlan else { return .nothing }
        if let stopped, stopped.work == Work(model: entry, library: library) {
            guard stopped.leftPhotosBehind, stopped.wake != wake else { return .nothing }
            if rest > .zero { return .rest(rest) }
        }
        // This check reads the whole model file, so it runs only when there is work, and once for each model.
        if verified != entry {
            guard installer.installedRecord(for: entry, revision: plan.revision) != nil else {
                if allowsInstallation { install(entry, revision: plan.revision, installed) }
                return .nothing
            }
            verified = entry
        }
        return .analysis(library: library)
    }

    /// Removes the faces of photos that left the library. Only a complete library removes any.
    func removeMissingPhotos(from inventory: MLAssetInventorySnapshot, library: UInt64) {
        cleanedLibrary = library
        guard let store, inventory.isAuthoritativeForFaces else { return }
        nextSweep = .now + restBetweenSweeps
        do {
            let missing = try store.analyzedPhotos().subtracting(inventory.uidsForFaces)
            guard !missing.isEmpty else { return }
            defer { notifyObservers() }
            try store.removePhotos(missing)
        } catch {
            // The next library change removes them.
            PhotoDiagnostics.shared.increment("ml.faces.removalFailed")
        }
    }

    private func install(
        _ entry: MLModelCatalogEntry, revision: String, _ installed: @escaping @Sendable () async -> Void
    ) {
        guard installation == nil, nextInstallation.map({ $0 <= .now }) ?? true else { return }
        nextInstallation = .now + retryDelay
        installation = Task {
            do {
                _ = try await installer.install(entry) { _ in }
                await installer.removeInstalledRevisions(of: entry.id, keeping: revision)
            } catch {
                PhotoDiagnostics.shared.increment("ml.faces.modelInstallFailed")
            }
            installation = nil
            if !Task.isCancelled { await installed() }
        }
    }

    /// Analyses at most `maximumPhotos` photos. Throws only when it is cancelled.
    func runStep(
        model entry: MLModelCatalogEntry, inventory: MLAssetInventorySnapshot, libraryGeneration: UInt64, wake: UInt64,
        maximumPhotos: Int, shouldContinue: @Sendable () -> Bool
    ) async throws -> Step {
        let work = Work(model: entry, library: libraryGeneration)
        do {
            let pass = try await pass(for: entry)
            var before = await pass.remaining
            // A pass that errors stopped goes on with its remaining photos.
            if prepared != work || (stopped != nil && before == 0) {
                let library = inventory.uidsForFaces
                try await pass.prepare(library: library)
                fraction = nil
                prepared = work
                photos = library.count
                before = photos
            }
            stopped = nil
            let hasMore = try await pass.runStep(maximumPhotos: maximumPhotos, shouldContinue: shouldContinue)
            consecutiveErrors = 0
            let remaining = await pass.remaining
            let deferred = await pass.deferredPhotos
            let done = photos - remaining - deferred
            fraction = photos == 0 ? 1 : Double(done) / Double(photos)
            if !inventory.isAuthoritativeForFaces && fraction == 1 { fraction = nil }
            if remaining != before || !hasMore { notifyObservers() }
            if !hasMore { stop(work, wake: wake, leftPhotosBehind: deferred > 0) }
            return Step(hasMore: hasMore, photos: photos, remaining: remaining)
        } catch {
            try Task.checkCancellation()
            fraction = nil
            if let pass = active?.pass, prepared == work, photos > 0 {
                let left = await pass.remaining + pass.deferredPhotos
                if left > 0 { fraction = Double(photos - left) / Double(photos) }
            }
            notifyObservers()
            PhotoDiagnostics.shared.increment("ml.faces.stepFailed")
            verified = nil
            consecutiveErrors += 1
            guard consecutiveErrors == Self.maximumConsecutiveErrors else {
                return Step(hasMore: true, photos: photos, remaining: await active?.pass.remaining ?? 0)
            }
            consecutiveErrors = 0
            stop(work, wake: wake, leftPhotosBehind: true)
            await releaseMemory()
            return Step(hasMore: false, photos: photos, remaining: 0)
        }
    }

    private func stop(_ work: Work, wake: UInt64, leftPhotosBehind: Bool) {
        stopped = (work, wake, leftPhotosBehind)
        if leftPhotosBehind { nextSweep = .now + restBetweenSweeps }
    }

    private func pass(for entry: MLModelCatalogEntry) async throws -> FacePass {
        if let active, active.model == entry { return active.pass }
        guard let store, let record = installer.anyInstalledRecord(for: entry) else { throw FaceStoreError.unavailable }
        let analyzer = try await makeAnalyzer(
            MLInstalledModel(
                entry: entry, record: record,
                installDirectory: layout.installDirectory(for: entry.id, revision: record.revision),
                runtimeCacheDirectory: layout.runtimeCacheDirectory(for: entry.id, revision: record.revision)))
        let pass = FacePass(store: store, analyzer: analyzer)
        active = (entry, pass)
        prepared = nil
        return pass
    }
}
