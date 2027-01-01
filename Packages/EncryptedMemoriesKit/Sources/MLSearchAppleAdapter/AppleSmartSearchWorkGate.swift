import Foundation
import MLSearchCore
import MediaFeedCore
import PhotosCore

/// Synchronous indexing gate over the shared resource policy.
///
/// Combines current system pressure with active and recent viewport demand. The grace period keeps indexing
/// suspended until newly visible thumbnails have had time to arrive.
public final class AppleSmartSearchWorkGate: MLIndexingGovernor, @unchecked Sendable {
    typealias DemandRefreshScheduler = @Sendable (@escaping @Sendable () -> Void) -> Void

    private static let demandRefreshDelay: Duration = .seconds(2)

    private let visibleMediaDemandActive: @Sendable () -> Bool
    private let hostPermitsIndexing: @Sendable () -> Bool
    private let runtimeState: LibraryRuntimeState
    private let scheduleDemandRefresh: DemandRefreshScheduler
    private let refreshLock = NSLock()
    private var demandRefreshScheduled = false
    private let indexingWakeLock = NSLock()
    private var indexingWake: (@Sendable () -> Void)?
    private var wakePolicy: SmartSearchGateWakePolicy?
    private var runtimeObservation: Task<Void, Never>?
    private var cacheArrivalWakeRegistration: ThumbnailFeedWakeRegistration?
    private var previewSubscriptions: [ThumbnailFeedWakeRegistration] = []

    public init(
        feed: ThumbnailFeedCore,
        runtimeState: LibraryRuntimeState = .shared,
        hostPermitsIndexing: @escaping @Sendable () -> Bool = { true }
    ) {
        self.visibleMediaDemandActive = {
            feed.hasActiveUserInteraction() || feed.hasRecentVisibleDemand()
        }
        self.runtimeState = runtimeState
        self.hostPermitsIndexing = hostPermitsIndexing
        self.scheduleDemandRefresh = Self.defaultDemandRefreshScheduler
        self.cacheArrivalWakeRegistration = feed.setOnCacheArrivalWake { [weak self] in
            guard let self else { return }
            let wake = self.indexingWakeLock.withLock { self.indexingWake }
            wake?()
        }
    }

    /// A preview can only wake the existing indexing loop. It needs no catalog or transfer refresh.
    func observePreviews(
        of feed: ThumbnailFeedCore, access: FaceRecognitionAccess, wake: @escaping @Sendable () -> Void
    ) {
        let tokens = [
            feed.onStoredThumbnail { if access.isEnabled, access.previews.arrived($0) { wake() } },
            feed.onThumbnailReadmission { if access.isEnabled, access.previews.reopened($0) { wake() } },
        ]
        indexingWakeLock.withLock { previewSubscriptions = tokens }
    }

    init(
        visibleMediaDemandActive: @escaping @Sendable () -> Bool,
        runtimeState: LibraryRuntimeState = .shared,
        hostPermitsIndexing: @escaping @Sendable () -> Bool = { true },
        scheduleDemandRefresh: @escaping DemandRefreshScheduler = AppleSmartSearchWorkGate.defaultDemandRefreshScheduler
    ) {
        self.visibleMediaDemandActive = visibleMediaDemandActive
        self.runtimeState = runtimeState
        self.hostPermitsIndexing = hostPermitsIndexing
        self.scheduleDemandRefresh = scheduleDemandRefresh
    }

    /// Resume work when indexing becomes possible or a pending download gains an eligible path.
    /// Local indexing never needs a connection.
    public func setIndexingWake(_ callback: @escaping @Sendable () -> Void) {
        _ = setIndexingWake(updates: runtimeState.updates, callback)
    }

    func setIndexingWake(
        updates: () -> AsyncStream<LibraryRuntimeSnapshot>, _ callback: @escaping @Sendable () -> Void
    ) -> Task<Void, Never> {
        indexingWakeLock.withLock {
            indexingWake = callback
            if let runtimeObservation { return runtimeObservation }
            // The baseline is the state at registration, so a change before the task runs still wakes.
            let initial = runtimeState.snapshot()
            wakePolicy = SmartSearchGateWakePolicy(permits: permits(initial))
            let stream = updates()
            let observation = Task { [weak self] in
                var couldTransfer = initial.network.permitsAutomaticModelTransfer
                for await snapshot in stream {
                    guard let self else { return }
                    let canTransfer = snapshot.network.permitsAutomaticModelTransfer
                    let wake = self.wakeForRuntimeChange(snapshot, transferOpened: !couldTransfer && canTransfer)
                    couldTransfer = canTransfer
                    wake?()
                }
            }
            runtimeObservation = observation
            return observation
        }
    }

    #if DEBUG
        var wakePolicyForTesting: SmartSearchGateWakePolicy? { indexingWakeLock.withLock { wakePolicy } }
    #endif

    private func wakeForRuntimeChange(
        _ snapshot: LibraryRuntimeSnapshot, transferOpened: Bool
    ) -> (@Sendable () -> Void)? {
        let permitted = permits(snapshot)
        return indexingWakeLock.withLock {
            // The gate can have closed again since this update; a wake against a closed gate finds nothing to do.
            let current = runtimeState.snapshot()
            let openNow = permits(current)
            let indexingOpened = wakePolicy?.runtimeChanged(permits: permitted, gateIsOpenNow: openNow) == true
            let downloadReady = transferOpened && openNow && current.network.permitsAutomaticModelTransfer
            return indexingOpened || downloadReady ? indexingWake : nil
        }
    }

    /// The indexing loop found the gate closed. The loop may have seen a close that the newest-only update stream
    /// merged with the reopen that followed, so the reopen alone would look like no change.
    private func noteClosedGate() -> (@Sendable () -> Void)? {
        indexingWakeLock.withLock {
            // The gate may have reopened after the loop read its inputs; the observer would not wake for that.
            let reopened = permits(runtimeState.snapshot())
            guard wakePolicy?.loopFoundGateClosed(currentPermits: reopened) == true else { return nil }
            return indexingWake
        }
    }

    deinit {
        runtimeObservation?.cancel()
    }

    func permitsAutomaticDownload() -> Bool {
        let current = runtimeState.snapshot()
        return current.network.permitsAutomaticModelTransfer
            && LibraryResourcePolicy.lanes(for: .modelDownload, current) > 0
    }

    public var preparationRuntime: LibraryRuntimeState? { runtimeState }

    public func permitsIndexing() -> Bool {
        guard hostPermitsIndexing() else { return false }

        let visibleDemand = publishCurrentVisibleDemand()
        var snapshot = runtimeState.snapshot()
        snapshot.hasVisibleMediaDemand = visibleDemand
        guard permits(snapshot) else {
            noteClosedGate()?()
            return false
        }
        return true
    }

    private func permits(_ snapshot: LibraryRuntimeSnapshot) -> Bool {
        LibraryResourcePolicy.lanes(for: .searchIndex, snapshot) > 0 && snapshot.permitsAutomaticModelPreparation
    }

    private func publishCurrentVisibleDemand() -> Bool {
        let visibleDemand = visibleMediaDemandActive()
        runtimeState.update { $0.hasVisibleMediaDemand = visibleDemand }
        if visibleDemand { scheduleRefreshIfNeeded() }
        return visibleDemand
    }

    private func scheduleRefreshIfNeeded() {
        let shouldSchedule = refreshLock.withLock {
            guard !demandRefreshScheduled else { return false }
            demandRefreshScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        scheduleDemandRefresh { [weak self] in
            guard let self else { return }
            self.refreshLock.withLock { self.demandRefreshScheduled = false }
            _ = self.publishCurrentVisibleDemand()
        }
    }

    private static let defaultDemandRefreshScheduler: DemandRefreshScheduler = { refresh in
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: demandRefreshDelay)
            guard !Task.isCancelled else { return }
            refresh()
        }
    }
}

/// Decides when a runtime change can open an indexing gate that is closed. A change that closes the gate or leaves it
/// as it was cannot start indexing, so it wakes nothing.
struct SmartSearchGateWakePolicy {
    private var observedPermits: Bool
    private(set) var loopSawClosedGate = false

    init(permits: Bool) {
        observedPermits = permits
    }

    /// A runtime update arrived. Returns whether it can open a closed gate. The gate counts as closed when the last
    /// update closed it or when the loop found it closed since the last wake. `gateIsOpenNow` is the gate state at
    /// this moment: an update that opened the gate wakes nothing when the gate has closed again. The next opening
    /// wakes then, because the gate still counts as closed.
    mutating func runtimeChanged(permits: Bool, gateIsOpenNow: Bool) -> Bool {
        let wasClosed = !observedPermits || loopSawClosedGate
        observedPermits = permits
        guard wasClosed, permits, gateIsOpenNow else { return false }
        loopSawClosedGate = false
        return true
    }

    /// The loop found the gate closed. `currentPermits` is the gate state now: when it is open again, the update that
    /// reopened it can have been merged with an earlier update, and this call wakes in its place.
    mutating func loopFoundGateClosed(currentPermits: Bool) -> Bool {
        guard currentPermits else {
            loopSawClosedGate = true
            return false
        }
        loopSawClosedGate = false
        // This wake covers the reopen, so the update of that reopen must not wake a second time.
        observedPermits = true
        return true
    }
}
