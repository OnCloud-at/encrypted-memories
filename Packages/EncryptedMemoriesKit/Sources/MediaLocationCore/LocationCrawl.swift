import Foundation
import PhotosCore

/// The current inventory used by a crawl checkpoint. A provider lets the crawl notice items added after
/// the map opened without copying a fixed startup snapshot into a second store.
public struct LocationCrawlInventory: Sendable, Equatable {
    public let uids: [PhotoUID]
    public let captureDates: [PhotoUID: Date]
    static let preparationBatchSize = 256

    public init(uids: [PhotoUID] = [], captureDates: [PhotoUID: Date] = [:]) {
        self.uids = uids
        self.captureDates = captureDates
    }

    /// Builds the one canonical newest-first crawl inventory used by every platform shell.
    public init(items: [PhotoItem]) {
        self = Self(items: items, canContinue: { true }) ?? Self()
    }

    init?(items: [PhotoItem], canContinue: () -> Bool) {
        var uids: [PhotoUID] = []
        var dates: [PhotoUID: Date] = [:]
        for (offset, item) in items.reversed().enumerated() {
            if offset.isMultiple(of: Self.preparationBatchSize), !canContinue() { return nil }
            uids.append(item.uid)
            dates[item.uid] = item.captureTime
        }
        guard canContinue() else { return nil }
        self.init(uids: uids, captureDates: dates)
    }
}

/// What one GPS probe of a photo's metadata yielded.
public enum LocationProbeResult: Equatable, Sendable {
    case found(latitude: Double, longitude: Double)
    case noLocation
    /// `category` must be non-sensitive (e.g. "http-429", "CancellationError") - it is logged.
    case failed(category: String)
}

/// Background crawl that builds the whole-library GPS index.
///
/// The crawl keeps its policy in Core: it skips persisted positive and negative results, refreshes the
/// inventory at encrypted checkpoints, persists deltas, and backs off for live foreground demand.
/// Platform adapters provide only the inventory, metadata probe, and lifecycle demand signal.
public actor LocationCrawl {
    private var task: Task<Void, Never>?
    private var runCompletion: WorkCompletion?
    private var taskToken: UInt64 = 0
    private var lifecycleGeneration: UInt64 = 0
    private var generation: UInt64 = 0
    private var accountUID: String?
    private let throttle: Duration
    let backoff: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let mergeEvery: Int
    private let saveEvery: Int
    private let logEvery: Int
    /// Limit the work that can be ahead of a visible thumbnail or a pause.
    private static let pageSize = 10
    private static let unreadableCategory = "unreadable"
    /// The pause between two photos is this many times longer while the device is at serious heat.
    static let heatThrottleFactor = 5

    public init(
        throttle: Duration = .milliseconds(40),
        backoff: Duration = .milliseconds(500),
        mergeEvery: Int = 50,
        saveEvery: Int = 250,
        logEvery: Int = 500,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.throttle = throttle
        self.backoff = backoff
        self.sleep = sleep
        self.mergeEvery = max(1, mergeEvery)
        self.saveEvery = max(1, saveEvery)
        self.logEvery = max(1, logEvery)
    }

    /// Crawl GPS for every UID not already indexed.
    ///
    /// `inventory` is sampled at startup and at save checkpoints. A UID is queued once per run, so a transient
    /// probe failure remains visible in progress and is retried by a later crawl rather than busy-looped.
    package func start(
        uids: [PhotoUID],
        captureDates: [PhotoUID: Date],
        accountUID: String = "",
        location: @escaping @Sendable (PhotoUID) async -> LocationProbeResult,
        index: PhotoLocationIndex,
        store: PhotoLocationStore,
        shouldYield: @escaping @Sendable () async -> Bool = { false },
        hostPauses: @escaping @Sendable () async -> Bool = { false },
        isThrottled: @escaping @Sendable () async -> Bool = { false },
        stateCanEndTheWait: @escaping @Sendable () async -> Bool = { false },
        waitWhileYielding: (@Sendable (Duration) async throws -> Void)? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in },
        inventory: (@Sendable () async -> LocationCrawlInventory)? = nil,
        page: (@Sendable ([PhotoUID]) async throws -> PhotoMetadataPage)? = nil,
        runtimeState: LibraryRuntimeState = .shared
    ) async {
        lifecycleGeneration &+= 1
        let requestGeneration = lifecycleGeneration
        await retireCurrentTask()
        guard !Task.isCancelled, requestGeneration == lifecycleGeneration else { return }
        generation &+= 1
        let runGeneration = generation
        self.accountUID = accountUID
        let throttle = throttle
        let backoff = backoff
        let sleep = sleep
        let waitWhileYielding = waitWhileYielding ?? sleep
        let mergeEvery = mergeEvery
        let saveEvery = saveEvery
        let logEvery = logEvery
        let storeSessionLease = store.captureSessionLease()
        let isCurrent: @Sendable () async -> Bool = { [weak self] in
            guard let self else { return false }
            return await self.isCurrent(generation: runGeneration, accountUID: accountUID)
        }
        taskToken &+= 1
        let completion = WorkCompletion()
        runCompletion = completion
        task = Task {
            defer { completion.finish() }
            func current() async -> Bool {
                guard !Task.isCancelled else { return false }
                return await isCurrent()
            }

            func waitUntilReady(scanned: Int, total: Int) async -> Bool {
                var yieldWait = LocationCrawlYieldWait(base: backoff)
                var waited = false
                while await shouldYield() {
                    guard await current() else { return false }
                    if !waited {
                        waited = true
                        log("[LocationCrawl] backing off scanned=\(scanned)/\(total)")
                    }
                    do {
                        // The device signal can end its wait early. Other waits check at the base interval.
                        try await waitWhileYielding(await stateCanEndTheWait() ? yieldWait.next() : backoff)
                    } catch {
                        return false
                    }
                }
                guard await current() else { return false }
                if waited { log("[LocationCrawl] resumed scanned=\(scanned)/\(total)") }
                return true
            }

            guard await waitUntilReady(scanned: 0, total: uids.count) else { return }
            let alreadyIndexed = await index.indexedUIDs()
            guard await current() else { return }
            var queued = alreadyIndexed
            var pending: [PhotoUID] = []
            var dates = captureDates
            var walked = LocationCrawlInventory(uids: uids, captureDates: captureDates)
            func addUIDs(_ uids: [PhotoUID], scanned: Int, total: Int) async -> Bool {
                for (offset, uid) in uids.enumerated() {
                    if offset.isMultiple(of: LocationCrawlInventory.preparationBatchSize),
                        !(await waitUntilReady(scanned: scanned, total: total))
                    {
                        return false
                    }
                    if queued.insert(uid).inserted { pending.append(uid) }
                }
                return true
            }

            func readAndAddInventory(scanned: Int, total: Int) async -> Bool {
                guard let inventory else { return await current() }
                guard await waitUntilReady(scanned: scanned, total: total) else { return false }
                let refreshed = await inventory()
                guard await waitUntilReady(scanned: scanned, total: total) else { return false }
                // An unchanged inventory shares its storage with the walked one, so this comparison is immediate.
                guard refreshed != walked else { return true }
                walked = refreshed
                for (offset, pair) in refreshed.captureDates.enumerated() {
                    if offset.isMultiple(of: LocationCrawlInventory.preparationBatchSize),
                        !(await waitUntilReady(scanned: scanned, total: total))
                    {
                        return false
                    }
                    dates[pair.key] = pair.value
                }
                return await addUIDs(refreshed.uids, scanned: scanned, total: total)
            }
            guard await addUIDs(uids, scanned: 0, total: uids.count),
                await readAndAddInventory(scanned: 0, total: uids.count)
            else { return }

            var progress = PhotoLocationScanProgress(
                phase: .scanning,
                scanned: 0,
                total: pending.count,
                found: await index.coordinates.count,
                noLocation: 0,
                failed: 0
            )
            guard await current() else { return }
            await index.updateScanProgress(progress)
            guard await current() else { return }
            log("[LocationCrawl] started candidates=\(pending.count) alreadyIndexed=\(alreadyIndexed.count)")

            var batch: [PhotoCoordinate] = []
            var pendingCoordinatesForPersistence: [PhotoCoordinate] = []
            var pendingNoLocationForPersistence = Set<PhotoUID>()
            var sinceSave = 0
            var sinceLog = 0
            var failureCategories: [String: Int] = [:]
            var nextIndex = 0
            var buffered: PhotoMetadataPage?
            var allowPages = true

            func mergeNow() async -> Bool {
                guard await current() else { return false }
                let toMerge = batch
                batch.removeAll(keepingCapacity: true)
                guard await current() else { return false }
                pendingCoordinatesForPersistence.append(contentsOf: await index.merge(toMerge))
                guard await current() else { return false }
                progress.found = await index.coordinates.count
                await index.updateScanProgress(progress)
                return await current()
            }

            func refreshInventoryIfCurrent() async -> Bool {
                guard inventory != nil else { return await current() }
                guard await readAndAddInventory(scanned: progress.scanned, total: progress.total) else { return false }
                progress.total = pending.count
                await index.updateScanProgress(progress)
                return await current()
            }

            func persistIfCurrent() async -> Bool {
                guard await current() else { return false }
                guard let storeSessionLease else { return true }
                let coordinates = pendingCoordinatesForPersistence
                let noLocationUIDs = pendingNoLocationForPersistence
                pendingCoordinatesForPersistence.removeAll(keepingCapacity: true)
                pendingNoLocationForPersistence.removeAll(keepingCapacity: true)
                guard !coordinates.isEmpty || !noLocationUIDs.isEmpty else { return true }
                let persisted = await index.persistDelta(
                    coordinates: coordinates,
                    noLocationUIDs: noLocationUIDs,
                    to: store,
                    sessionLease: storeSessionLease
                )
                if !persisted, await current() {
                    progress.phase = .failed
                    await index.updateScanProgress(progress)
                    log("[LocationCrawl] FAILED persistence scanned=\(progress.scanned)/\(progress.total)")
                }
                return persisted
            }

            while true {
                while nextIndex < pending.count {
                    // The process may end during a pause of the host, for example after a background window.
                    if sinceSave > 0, await hostPauses() {
                        sinceSave = 0
                        guard batch.isEmpty ? true : await mergeNow(), await persistIfCurrent() else { return }
                    }
                    guard await waitUntilReady(scanned: progress.scanned, total: progress.total) else { return }
                    let uid = pending[nextIndex]
                    if allowPages, buffered == nil, let page, Self.canPage(runtimeState.snapshot()) {
                        let count = min(Self.pageSize, saveEvery - sinceSave)
                        let ids = pending[nextIndex...].prefix(count).prefix { $0.volumeID == uid.volumeID }
                        if ids.count > 1 {
                            // A failed page supplies no evidence. Resume with the ordinary single probe.
                            buffered = try? await page(Array(ids))
                            guard await waitUntilReady(scanned: progress.scanned, total: progress.total) else { return }
                        }
                    }
                    nextIndex += 1
                    guard await current() else { return }
                    let result: LocationProbeResult
                    if let slot = buffered?.values.popFirst(), let metadata = slot,
                        let proven = Self.location(in: metadata), await buffered?.isCurrent() == true
                    {
                        result = proven
                    } else {
                        result = await location(uid)
                        // A buffered pin cannot show that the service is reachable again.
                        if case .failed = result { allowPages = false } else { allowPages = true }
                    }
                    if buffered?.values.isEmpty == true { buffered = nil }
                    guard await current() else { return }
                    switch result {
                    case .found(let latitude, let longitude):
                        batch.append(
                            PhotoCoordinate(
                                uid: uid,
                                latitude: latitude,
                                longitude: longitude,
                                date: dates[uid] ?? .distantPast
                            ))
                    case .noLocation:
                        let accepted = await index.markNoLocation([uid])
                        pendingNoLocationForPersistence.formUnion(accepted)
                        progress.noLocation += 1
                    case .failed(let category):
                        progress.failed += 1
                        if failureCategories[category] != nil || failureCategories.count < 4 {
                            failureCategories[category, default: 0] += 1
                        }
                    }
                    progress.scanned += 1
                    sinceSave += 1
                    sinceLog += 1

                    guard await current() else { return }
                    if batch.count >= mergeEvery, !(await mergeNow()) { return }
                    if sinceSave >= saveEvery {
                        sinceSave = 0
                        if !batch.isEmpty, !(await mergeNow()) { return }
                        guard await persistIfCurrent() else { return }
                        guard await refreshInventoryIfCurrent() else { return }
                    }
                    if sinceLog >= logEvery {
                        sinceLog = 0
                        guard await current() else { return }
                        await index.updateScanProgress(progress)
                        guard await current() else { return }
                        log(
                            "[LocationCrawl] scanned=\(progress.scanned)/\(progress.total) found=\(progress.found + batch.count) noLocation=\(progress.noLocation) failed=\(progress.failed)"
                        )
                    }
                    do {
                        try await sleep(await isThrottled() ? throttle * Self.heatThrottleFactor : throttle)
                    } catch {
                        return
                    }
                }

                guard await current() else { return }
                if !batch.isEmpty, !(await mergeNow()) { return }
                guard await persistIfCurrent() else { return }
                guard await refreshInventoryIfCurrent() else { return }
                if nextIndex < pending.count { continue }
                break
            }

            guard await current() else { return }
            progress.found = await index.coordinates.count
            let scanFailed =
                progress.failed == progress.scanned && progress.found == 0
                && failureCategories.keys.contains { $0 != Self.unreadableCategory }
            progress.phase = scanFailed ? .failed : .completed
            guard await current() else { return }
            await index.updateScanProgress(progress)
            guard await current() else { return }
            let categories = failureCategories.map { "\($0.key)×\($0.value)" }.sorted().joined(separator: " ")
            log(
                "[LocationCrawl] \(scanFailed ? "FAILED" : "completed") scanned=\(progress.scanned)/\(progress.total) found=\(progress.found) noLocation=\(progress.noLocation) failed=\(progress.failed)"
                    + (categories.isEmpty ? "" : " categories: \(categories)"))
        }
    }

    /// Returns when the running crawl ended.
    func waitForRun() async { await runCompletion?.wait() }

    #if DEBUG
        var runWaiterCount: Int { runCompletion?.waiterCount ?? 0 }
    #endif

    public func cancel() async {
        lifecycleGeneration &+= 1
        await retireCurrentTask()
    }

    private func isCurrent(generation: UInt64, accountUID: String) -> Bool {
        self.generation == generation && self.accountUID == accountUID
    }

    private func retireCurrentTask() async {
        generation &+= 1
        accountUID = nil
        let activeTask = task
        let activeTaskToken = taskToken
        activeTask?.cancel()
        await activeTask?.value
        if taskToken == activeTaskToken {
            task = nil
            runCompletion = nil
        }
    }
}

public extension LocationCrawl {
    struct Probe: Sendable {
        package let single: @Sendable (PhotoUID) async -> LocationProbeResult
        var page: (@Sendable ([PhotoUID]) async throws -> PhotoMetadataPage)?

        public init(single: @escaping @Sendable (PhotoUID) async -> LocationProbeResult) {
            self.single = single
        }
    }

    private static func canPage(_ snapshot: LibraryRuntimeSnapshot) -> Bool {
        snapshot.executionOpportunity == .foregroundActive && snapshot.thermalLevel < .serious
            && snapshot.memoryPressure == .normal && snapshot.memoryHeadroom < .constrained
    }

    private static func location(in m: PhotoMetadata) -> LocationProbeResult? {
        if let latitude = m.latitude, let longitude = m.longitude {
            return .found(latitude: latitude, longitude: longitude)
        }
        return m.hasUnreadableLocation ? nil : .noLocation
    }

    /// The canonical GPS probe over a metadata provider. Single reads keep sharing with the viewer.
    static func metadataProbe(_ metadata: any PhotoMetadataProvider) -> Probe {
        var probe = Probe { uid in
            do {
                let m = try await LibraryBackgroundWindowPermit.step(
                    .places, LibraryBackgroundWorkTuning.metadataRequest
                ) {
                    try await metadata.metadata(for: uid)
                }
                return location(in: m) ?? .failed(category: Self.unreadableCategory)
            } catch is CancellationError {
                return .failed(category: "cancelled")
            } catch {
                let ns = error as NSError
                return .failed(category: "\(ns.domain)#\(ns.code)")
            }
        }
        if let provider = metadata as? any PhotoMetadataPageProvider {
            probe.page = { try await provider.metadataPage(for: $0) }
        }
        return probe
    }
}

/// The wait between two checks while the crawl yields for a reason that ends with a device state change, for example
/// sustained heat. Such a wait cannot be late, so it checks less often: each wait doubles up to `growthLimit` times
/// the base wait. A new photo starts at the base again.
struct LocationCrawlYieldWait {
    static let growthLimit = 8
    private let base: Duration
    private var following: Duration

    init(base: Duration) {
        self.base = base
        following = base
    }

    mutating func next() -> Duration {
        let wait = following
        following = min(following * 2, base * Self.growthLimit)
        return wait
    }
}

/// What the GPS crawl does now: it follows the shared rule for background location work
/// (`LibraryResourcePolicy.lanes`, work `.locationCrawl`) with the live runtime state and the grid's
/// demand, and it yields to a host that pauses it. The rule alone decides which signal counts.
struct LocationCrawlYield: Sendable {
    let runtimeState: LibraryRuntimeState
    let yieldsAlways: @Sendable () async -> Bool
    let visibleDemand: @Sendable () async -> Bool
    private let sleep: @Sendable (Duration) async throws -> Void
    private let updates: @Sendable () -> AsyncStream<LibraryRuntimeSnapshot>

    init(
        runtimeState: LibraryRuntimeState,
        yieldsAlways: @escaping @Sendable () async -> Bool,
        visibleDemand: @escaping @Sendable () async -> Bool,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        updates: (@Sendable () -> AsyncStream<LibraryRuntimeSnapshot>)? = nil
    ) {
        self.runtimeState = runtimeState
        self.yieldsAlways = yieldsAlways
        self.visibleDemand = visibleDemand
        self.sleep = sleep
        self.updates = updates ?? { runtimeState.updates() }
    }

    func yields() async -> Bool {
        if await yieldsAlways() { return true }
        let demand = await visibleDemand()
        var snapshot = runtimeState.snapshot()
        snapshot.hasVisibleMediaDemand = demand
        return LibraryResourcePolicy.lanes(for: .locationCrawl, snapshot) == 0
    }

    /// Whether the crawl runs slowly: serious heat stretches the pause between two photos. Only the heat counts here,
    /// so this check does not ask for the grid's demand.
    func isThrottled() async -> Bool {
        runtimeState.snapshot().thermalLevel == .serious
    }

    /// Whether the device state alone keeps the crawl waiting, so that `waitForChange` ends the wait when the state
    /// changes. A pausing host and the grid's demand are not part of the runtime state: their waits stay short.
    func stateCanEndTheWait() async -> Bool {
        if await yieldsAlways() { return false }
        return !(await visibleDemand())
    }

    /// Waits at most `duration`, and returns early when the runtime state may have changed the answer, for example
    /// when the device cools down. A host that pauses the crawl and the grid's demand report no change, so these
    /// cases wait the full time.
    func waitForChange(upTo duration: Duration) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await sleep(duration) }
            group.addTask {
                // The stream starts with the current state, which may differ from the state that the last check saw.
                var isCurrentState = true
                for await _ in updates() {
                    guard isCurrentState else { return }
                    isCurrentState = false
                    if !(await yields()) { return }
                }
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }
}
