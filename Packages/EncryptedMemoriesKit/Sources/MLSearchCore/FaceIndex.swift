import Foundation
import PhotosCore

/// One account's permission to recognize faces. Closing it orders the last request and commit
/// against the switch. The lifecycle joins the old work before opening another session.
package final class FaceRecognitionAccess: @unchecked Sendable {
    struct Session: Sendable, Equatable {
        let id = UUID()
        let work = JoinedShutdownGate()
        let presentation = MLNameRevision()

        static func == (lhs: Session, rhs: Session) -> Bool { lhs.id == rhs.id }
    }

    private let lock = NSLock()
    private var active: Session?
    var session: Session? { lock.withLock { active } }
    package var isEnabled: Bool { session != nil }

    package init() {}

    func enable() {
        lock.withLock { if active == nil { active = Session() } }
    }

    func revoke() -> JoinedShutdownGate? {
        let closing = lock.withLock {
            active?.work.closeAdmission()
            defer { active = nil }
            return active
        }
        closing?.presentation.invalidate()
        return closing?.work
    }

    package func check() throws {
        guard !Task.isCancelled, isEnabled else { throw CancellationError() }
    }

    package func start(_ operation: () -> Void) -> Bool {
        lock.withLock {
            guard active != nil else { return false }
            operation()
            return true
        }
    }

    /// Called as the last operation inside the transaction. Release immediately after COMMIT or rollback.
    func holdForCommit() throws -> () -> Void {
        lock.lock()
        guard active != nil else {
            lock.unlock()
            throw CancellationError()
        }
        return { [lock] in lock.unlock() }
    }
}

/// The people of one account: the face store, the face model and the face pass. It belongs to Smart Search: its
/// lifecycle opens it, runs the pass in the indexing loop and deletes the files when Smart Search is turned off.
public actor FaceIndex {
    /// What the pass works on. Another model or another library needs a new `prepare`.
    private struct Work: Equatable {
        let model: MLModelCatalogEntry
        let library: UInt64
        let inventory: MLAssetInventorySnapshot
    }

    /// What the indexing loop does next for the people.
    enum Need: Sendable {
        case nothing
        /// Work waits until this time has passed.
        case rest(Duration)
        /// The sweep is complete except for these known inputs.
        case deferred(Duration, Step?)
        /// Call `removeMissingPhotos`. It needs no model and no indexing permission.
        case removal
        /// Call `runStep` for this library.
        case analysis
    }

    /// The state of the pass after a step.
    struct Step: Equatable, Sendable {
        let photos: Int
        let remaining: Int
        let deferred: Int
        var interrupted: PhotoUID?
        /// Publish the first discoveries promptly, then coalesce background changes by completed progress.
        var directoryCheckpoint: Int? {
            guard photos > 0, remaining > deferred else { return nil }
            let done = photos - remaining
            let earlyPhotos = 20
            return min(done, earlyPhotos) + max(0, done - earlyPhotos) / max(1, photos / 100)
        }
    }

    /// Nil until the first sweep. Unavailable thumbnails still count as unfinished.
    private var fraction: Double?

    func progress(for library: UInt64, model: MLModelCatalogEntry?, inventory: MLAssetInventorySnapshot) -> Double? {
        guard let model, prepared == Work(model: model, library: library, inventory: inventory),
            inventory.isAuthoritativeForFaces
        else { return nil }
        return fraction
    }

    private struct UnavailableInstallation: Equatable {
        let model: MLModelCatalogEntry
        var availability: PeopleDirectory.Availability
    }

    private var unavailableInstallation: UnavailableInstallation? {
        didSet { if unavailableInstallation != oldValue { notifyObservers() } }
    }

    private var unavailableAnalysis: UnavailableInstallation? {
        didSet { if unavailableAnalysis != oldValue { notifyObservers() } }
    }

    func availability(for model: MLModelCatalogEntry) -> PeopleDirectory.Availability {
        guard model.downloadPlan != nil else { return .unavailable }
        if let status = unavailableAnalysis, status.model == model { return status.availability }
        if let status = unavailableInstallation, status.model == model { return status.availability }
        return .pending
    }

    private let layout: MLModelInstallLayout
    nonisolated let access: FaceRecognitionAccess
    private let installer: MLModelInstaller
    private let makeStore: @Sendable () -> SQLiteFaceStore?
    private let makeAnalyzer: @Sendable (MLInstalledModel) async throws -> any FaceAnalyzer
    private let retryDelay: Duration
    private let restBetweenSweeps: Duration

    private(set) var store: SQLiteFaceStore?
    private var active: (model: MLModelCatalogEntry, pass: FacePass)?
    /// The model whose installed files were checked. An error of the pass asks for a new check.
    private var verified: (entry: MLModelCatalogEntry, record: MLModelInstallRecord)?
    private var installing: (id: MLModelID, task: Task<Void, Never>)?
    var installation: Task<Void, Never>? { installing?.task }
    private var nextInstallation: ContinuousClock.Instant?
    /// The work of the last successful `prepare`, and its number of photos.
    private var prepared: Work?
    private var photos = 0
    /// Thumbnail wakes share one deadline for the next sweep.
    private var stopped: Step?
    private(set) var retryAt: ContinuousClock.Instant?
    private struct Removal {
        let library: UInt64
        let inventory: MLAssetInventorySnapshot
        let libraryUIDs: Set<PhotoUID>
        var cursor: Data?
        var refused = false
        var retrying = false
        var resumeAt: ContinuousClock.Instant?
    }
    private var removal: Removal?
    private let permitsDownload: @Sendable () -> Bool
    /// The library whose missing photos are gone from the store.
    private var cleanedLibrary: (generation: UInt64, inventory: MLAssetInventorySnapshot)?
    private var nextSweep = ContinuousClock.now
    private var observers: [UUID: AsyncStream<Void>.Continuation] = [:]

    /// `retryDelay` is the shortest time between two downloads of the model that fail. `restBetweenSweeps` is the
    /// shortest time between two sweeps of the library. A new library or new
    /// thumbnails in the meantime wait for the next one.
    package init(
        layout: MLModelInstallLayout, installer: MLModelInstaller, retryDelay: Duration = .seconds(120),
        restBetweenSweeps: Duration = .seconds(60),
        access: FaceRecognitionAccess = .init(), permitsDownload: @escaping @Sendable () -> Bool = { true },
        makeStore: @escaping @Sendable () -> SQLiteFaceStore?,
        makeAnalyzer: @escaping @Sendable (MLInstalledModel) async throws -> any FaceAnalyzer
    ) {
        self.layout = layout
        self.access = access
        self.installer = installer
        self.retryDelay = retryDelay
        self.restBetweenSweeps = restBetweenSweeps
        self.permitsDownload = permitsDownload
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

    func open(now: ContinuousClock.Instant = .now) {
        guard store == nil, retryAt.map({ now >= $0 }) ?? true else { return }
        // Off may still have data to clean. An unreadable path is not a proof of absence.
        if !access.isEnabled, LocalFileRemoval.isMissing(layout.faceDatabaseURL) { return }
        guard let opened = makeStore() else {
            retryAt = now + max(retryDelay, .seconds(1))
            return
        }
        store = opened
        retryAt = nil
        notifyObservers()
    }

    /// Cancel only the face transfer. A semantic download can still be active.
    func cancelInstallation() async {
        guard let installing else { return }
        installing.task.cancel()
        await installer.cancelInstall(of: installing.id)
        await installing.task.value
    }

    func stopRecognition() async {
        await cancelInstallation()
        await releaseMemory()
        active = nil
        verified = nil
        unavailableInstallation = nil
        unavailableAnalysis = nil
        prepared = nil
        stopped = nil
        fraction = nil
        notifyObservers()
    }

    func close() async {
        await stopRecognition()
        retryAt = nil
        removal = nil
        cleanedLibrary = nil
        nextSweep = .now
        store?.close()
        store = nil
        notifyObservers()
    }

    func releaseMemory() async {
        if let active {
            await active.pass.releaseMemory()
        } else {
            store?.releaseMemory()
        }
    }

    // MARK: - Pass

    /// Reconciliation never waits for a model or an indexing permit. A retry always has a deadline.
    func need(
        model entry: MLModelCatalogEntry?, allowsInstallation: Bool, permitsWork: Bool, library: UInt64,
        inventory: MLAssetInventorySnapshot, now: ContinuousClock.Instant = .now,
        admitted: @escaping @Sendable () -> Bool = { true }, installed: @escaping @Sendable () async -> Void
    ) -> Need {
        guard !Task.isCancelled else { return .nothing }
        let retry = max(retryDelay, .seconds(1))
        guard inventory.isAuthoritativeForFaces else { return .rest(retry) }
        if let retryAt, now < retryAt { return .rest(now.duration(to: retryAt)) }
        retryAt = nil
        if store == nil { open(now: now) }
        guard store != nil else { return retryAt == nil ? .nothing : .rest(retry) }
        var removalRest: Duration?
        if cleanedLibrary?.generation != library || cleanedLibrary?.inventory != inventory {
            if let removal, removal.library == library, removal.inventory == inventory,
                let resumeAt = removal.resumeAt, now < resumeAt
            {
                removalRest = now.duration(to: resumeAt)
            } else {
                if removal == nil, now < nextSweep { return .rest(now.duration(to: nextSweep)) }
                return .removal
            }
        }
        func waiting(_ duration: Duration? = nil, step: Step? = nil) -> Need {
            if let removalRest {
                let delay = min(duration ?? removalRest, removalRest)
                return duration == nil || step != nil ? .deferred(delay, step) : .rest(delay)
            }
            guard let duration else { return .nothing }
            if let step { return .deferred(duration, step) }
            return .rest(duration)
        }
        guard access.isEnabled, let entry, let plan = entry.downloadPlan else { return waiting() }
        let idle = prepared == Work(model: entry, library: library, inventory: inventory) ? stopped : nil
        if let idle {
            guard idle.deferred > 0 else { return waiting() }
            if now < nextSweep { return waiting(now.duration(to: nextSweep), step: idle) }
        }
        guard permitsWork, admitted(), !Task.isCancelled else {
            return waiting(retry, step: idle)
        }
        if verified?.entry != entry {
            if let nextInstallation, now < nextInstallation { return waiting(now.duration(to: nextInstallation)) }
            guard let record = installer.installedRecord(for: entry, revision: plan.revision) else {
                active = nil
                prepared = nil
                if unavailableInstallation?.model != entry {
                    unavailableInstallation = .init(model: entry, availability: .awaitingDownload)
                }
                if allowsInstallation, permitsDownload() {
                    install(entry, revision: plan.revision, admitted: admitted, installed)
                }
                return waiting(retry)
            }
            unavailableInstallation = nil
            verified = (entry, record)
        }
        return .analysis
    }

    /// Keep a failed batch pending. The next turn rechecks the library before taking another batch.
    func removeMissingPhotos(
        from inventory: MLAssetInventorySnapshot, library: UInt64,
        now: @Sendable () -> ContinuousClock.Instant = { .now },
        current: @Sendable () async -> MLAssetInventorySnapshot
    ) async {
        guard let store, inventory.isAuthoritativeForFaces else { return }
        do {
            if removal?.library != library || removal?.inventory != inventory {
                removal = Removal(library: library, inventory: inventory, libraryUIDs: Set(inventory.uidsForFaces))
            }
            if removal?.resumeAt != nil {
                removal?.resumeAt = nil
                removal?.refused = false
                removal?.retrying = true
            }
            guard let page = removal else { return }
            let batch = try store.photoPage(after: page.cursor)
            let currentInventory = await current()
            guard self.store === store, removal?.library == library, removal?.inventory == inventory,
                removal?.cursor == page.cursor, removal?.resumeAt == nil
            else { return }
            guard currentInventory == inventory, !Task.isCancelled else {
                removal = nil
                return
            }
            let missing = batch.ids.subtracting(page.libraryUIDs)
            let result = try store.removePhotos(missing)
            if result.changed { notifyObservers() }
            removal?.cursor = batch.next
            let refused = page.refused || batch.refused || result.refused
            removal?.refused = refused
            if batch.next == nil {
                if refused {
                    let delay = max(restBetweenSweeps, .seconds(1))
                    removal?.resumeAt = now() + (page.retrying ? delay * 2 : delay)
                } else {
                    removal = nil
                    cleanedLibrary = (library, inventory)
                    nextSweep = now() + restBetweenSweeps
                }
            }
        } catch {
            retryAt = now() + max(retryDelay, .seconds(1))
            PhotoDiagnostics.shared.increment("ml.faces.removalFailed")
        }
    }

    private func install(
        _ entry: MLModelCatalogEntry, revision: String, admitted: @escaping @Sendable () -> Bool,
        _ installed: @escaping @Sendable () async -> Void
    ) {
        guard installing == nil else { return }
        nextInstallation = .now + retryDelay
        let task = Task {
            defer { installing = nil }
            guard !Task.isCancelled, access.isEnabled, admitted(), permitsDownload() else {
                nextInstallation = nil
                return
            }
            do {
                let record = try await installer.install(entry) { _ in }
                guard !Task.isCancelled, access.isEnabled, admitted() else { throw CancellationError() }
                unavailableInstallation = nil
                verified = (entry, record)
                nextInstallation = nil
                await installer.removeInstalledRevisions(of: entry.id, keeping: revision)
            } catch {
                if Task.isCancelled || MLModelInstallError.isCancellation(error) {
                    nextInstallation = nil
                } else {
                    if case .insufficientStorage(let required, _) = error as? MLModelInstallError {
                        unavailableInstallation = .init(
                            model: entry, availability: .insufficientStorage(requiredBytes: required))
                    } else if DeviceStorage.isOutOfSpace(error) {
                        unavailableInstallation = .init(
                            model: entry, availability: .insufficientStorage(requiredBytes: nil))
                    } else {
                        unavailableInstallation = .init(model: entry, availability: .awaitingDownload)
                    }
                    PhotoDiagnostics.shared.increment("ml.faces.modelInstallFailed")
                }
            }
            if !Task.isCancelled, access.isEnabled { await installed() }
        }
        installing = (entry.id, task)
    }

    /// Analyses at most `maximumPhotos` photos. Throws only when it is cancelled.
    func runStep(
        model entry: MLModelCatalogEntry, inventory: MLAssetInventorySnapshot, libraryGeneration: UInt64,
        maximumPhotos: Int, isCurrent: @Sendable () async -> Bool, shouldContinue: @Sendable () -> Bool
    ) async throws -> Step {
        let work = Work(model: entry, library: libraryGeneration, inventory: inventory)
        var earlierFailures = 0
        do {
            let pass = try await pass(for: entry)
            let before = await pass.remaining
            // A failed commit leaves its queue in place.
            if prepared != work {
                let library = inventory.uidsForFaces
                try await pass.prepare(library: library)
                fraction = nil
                prepared = work
                photos = library.count
            } else if stopped != nil, before == 0 {
                await pass.retryDeferred()
            }
            stopped = nil
            earlierFailures = await pass.deferredPhotos
            let hasMore = try await pass.runStep(
                maximumPhotos: maximumPhotos, isCurrent: isCurrent, shouldContinue: shouldContinue)
            let remaining = await pass.remaining
            let deferred = await pass.deferredPhotos
            try access.check()
            let done = photos - remaining - deferred
            fraction = photos == 0 ? 1 : Double(done) / Double(photos)
            unavailableAnalysis = nil
            let step = Step(
                photos: photos, remaining: remaining + deferred, deferred: deferred, interrupted: await pass.interrupted
            )
            if !hasMore {
                stopped = step
                if deferred > 0 { nextSweep = .now + max(restBetweenSweeps, .seconds(1)) }
            }
            return step
        } catch {
            try access.check()
            // Check the installed files on the first failure, including a reload of an active model.
            if active?.model != entry || earlierFailures == 0 { verified = nil }
            fraction = nil
            let remaining = await active?.pass.remaining ?? 0
            let deferred = await active?.pass.deferredPhotos ?? 0
            if prepared == work, photos > 0, remaining + deferred > 0 {
                fraction = Double(photos - remaining - deferred) / Double(photos)
            }
            if DeviceStorage.isOutOfSpace(error) {
                unavailableAnalysis = .init(model: entry, availability: .insufficientStorage(requiredBytes: nil))
            } else if prepared != work || deferred <= earlierFailures {
                unavailableAnalysis = .init(model: entry, availability: .unavailable)
            }
            PhotoDiagnostics.shared.increment("ml.faces.stepFailed")
            let step = Step(photos: photos, remaining: remaining + deferred, deferred: deferred)
            // An input error advanced the queue. A storage or load failure did not and must back off.
            if prepared != work || deferred <= earlierFailures || remaining == 0 {
                verified = nil
                if prepared == work, deferred > earlierFailures, remaining == 0 {
                    stopped = step
                    nextSweep = .now + max(retryDelay, restBetweenSweeps, .seconds(1))
                } else {
                    retryAt = .now + max(retryDelay, .seconds(1))
                }
                await releaseMemory()
            }
            return step
        }
    }

    private func pass(for entry: MLModelCatalogEntry) async throws -> FacePass {
        try access.check()
        if let active, active.model == entry { return active.pass }
        guard let store, let (model, record) = verified, model == entry else { throw FaceStoreError.unavailable }
        let analyzer = try await makeAnalyzer(
            MLInstalledModel(
                entry: entry, record: record,
                installDirectory: layout.installDirectory(for: entry.id, revision: record.revision),
                runtimeCacheDirectory: layout.runtimeCacheDirectory(for: entry.id, revision: record.revision)))
        try access.check()
        let pass = FacePass(store: store, analyzer: analyzer, access: access)
        active = (entry, pass)
        prepared = nil
        return pass
    }
}
