import Foundation
import MLSearchCore
import MediaFeedCore
import PhotosCore

/// Owns one account's Smart Search stack on Apple platforms: the lifecycle actor, its controller, the
/// background execution, the memory-pressure registration and the ordered shutdown chain.
/// Platform models keep only their intentional differences at the call site.
@MainActor
@Observable
public final class AppleSmartSearchSession {
    public private(set) var controller: MLSmartSearchController?
    /// Shared with the library source analysis runtime, which publishes the analysable asset scope.
    @ObservationIgnored public let assets = MLAssetUniverse()
    @ObservationIgnored private var windows: MLSmartSearchExecutionWindows?
    @ObservationIgnored public private(set) var isForeground = true
    @ObservationIgnored private var memoryRegistration: MemoryPressureRegistration?
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?

    public init() {}

    /// The app entered or left the foreground. Returns the end of the running index quantum, if there is an index.
    /// macOS never calls it: there the index runs whenever the app does.
    @discardableResult
    public func setForeground(_ isForeground: Bool) -> Task<Void, Never>? {
        self.isForeground = isForeground
        return windows?.setForeground(isForeground)
    }

    /// The index in a background window. On iOS it runs only in the window that the charger opens.
    public var backgroundWorkUnit: BackgroundWorkUnit {
        BackgroundWorkUnit(
            .searchIndex,
            requests: { [weak self] in
                guard let self, let windows, controller?.snapshot.isEnabled == true || !windows.isKnownOff
                else { return [:] }
                return [.smartSearch: Date(timeIntervalSinceNow: BackgroundWorkScheduler.nextWindowDelay)]
            },
            state: { [weak self] kind in
                guard kind == .smartSearch, let self, windows != nil else { return .idle }
                let request = LibraryWorkRequest(workload: .mlIndexing, intent: .automatic)
                if LibraryResourcePolicy.permits(.searchIndex, request, LibraryRuntimeState.shared.snapshot()) {
                    return .ready
                }
                let snapshot = controller?.snapshot
                return snapshot?.isEnabled == true && snapshot?.isVisualIndexComplete == false ? .blocked : .idle
            },
            run: { [weak self] _ in await self?.windows?.runWindow() ?? .finished })
    }

    /// Stops any existing lifecycle (ordered shutdown chain) and builds the account-scoped lifecycle.
    /// Leaves `controller` nil when Smart Search is unavailable on this device.
    public func configure(
        accountDirectory: URL,
        accountUID: String,
        keyPassword: String,
        feed: ThumbnailFeedCore,
        databasePolicy: LibraryDatabasePolicy
    ) {
        if controller != nil { _ = stop() }
        guard AppleSmartSearchBootstrap.featureAvailability() == .available else { return }
        #if DEBUG
            let allowsDeveloperModels = true
        #else
            let allowsDeveloperModels = false
        #endif
        #if DEBUG
            let catalogEndpoint = AppleSmartSearchCatalogEndpoint.debugEndpoint(
                environment: ProcessInfo.processInfo.environment
            )
        #else
            let catalogEndpoint = AppleSmartSearchCatalogEndpoint.production
        #endif
        let lifecycle = AppleSmartSearchBootstrap.makeLifecycle(
            accountDirectory: accountDirectory,
            accountUID: accountUID,
            keyPassword: keyPassword,
            feed: feed,
            assetsProvider: { [assets] in assets.snapshot() },
            allowsDeveloperModels: allowsDeveloperModels,
            databasePolicy: databasePolicy,
            catalogEndpoint: catalogEndpoint
        )
        controller = MLSmartSearchController(lifecycle: lifecycle)
        windows = MLSmartSearchExecutionWindows(lifecycle: lifecycle, isForeground: isForeground)
        // Under memory pressure the search stack drops cached vector blocks and unloads the
        // CoreML model; both rebuild on demand.
        memoryRegistration?.end()
        memoryRegistration = MemoryPressureGovernor.shared.register { tier in
            guard tier.requiresImmediatePurge else { return }
            Task { await lifecycle.releaseMemory() }
        }
    }

    #if DEBUG
        /// Shows `controller` as the running session of the offline fixture account. Debug builds only.
        public func installForTesting(_ controller: MLSmartSearchController) {
            self.controller = controller
        }
    #endif

    /// Stops Smart Search and returns the ordered-shutdown task. Consecutive stops chain, so a later awaiter
    /// always sees every previous lifecycle fully torn down.
    @discardableResult
    public func stop() -> Task<Void, Never>? {
        let lifecycle = controller?.lifecycleActor
        windows = nil
        controller = nil
        assets.beginHydration()
        memoryRegistration?.end()
        memoryRegistration = nil
        guard let lifecycle else { return shutdownTask }
        let previous = shutdownTask
        let task = Task {
            await previous?.value
            await lifecycle.shutdown()
        }
        shutdownTask = task
        return task
    }
}
