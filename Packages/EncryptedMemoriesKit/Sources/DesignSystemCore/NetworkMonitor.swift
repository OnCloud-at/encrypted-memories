import Foundation
import Observation
import PhotosCore

/// Shared Apple network-path monitor for the app chrome.
///
/// This reports whether the device has a usable network path. It intentionally does not infer Proton server
/// outages from request failures, because those can be auth, quota, server, or transport problems.
@MainActor
@Observable
public final class NetworkMonitor {
    public static let shared = NetworkMonitor()

    /// True when a usable network path exists. Starts optimistic so first paint is not a false offline flash.
    public private(set) var isOnline = true
    public private(set) var canAttemptRequest = true
    /// True briefly after the path recovers from offline to online. The shared grid banner uses this for a
    /// subtle "connection restored" pulse without each platform view owning its own timer.
    public private(set) var didRecentlyRestoreConnection = false

    private var observedRestorations: UInt64
    private var restoredPulseTask: Task<Void, Never>?
    private var observationTask: Task<Void, Never>?

    package init(state: LibraryRuntimeState = .shared) {
        let snapshot = state.snapshot()
        observedRestorations = snapshot.restoredConnections
        apply(snapshot)
        let updates = state.updates()
        observationTask = Task { [weak self] in
            for await snapshot in updates {
                guard !Task.isCancelled else { return }
                self?.apply(snapshot)
            }
        }
    }

    /// Online means a usable path. Cellular data and Personal Hotspot are online, even while the backup waits for
    /// Wi-Fi because mobile data is off for backups.
    public nonisolated static func isOnline(_ network: LibraryNetworkState) -> Bool {
        network.isReachable
    }

    package func apply(_ snapshot: LibraryRuntimeSnapshot) {
        let restored = !isOnline && observedRestorations != snapshot.restoredConnections
        observedRestorations = snapshot.restoredConnections
        isOnline = Self.isOnline(snapshot.network)
        canAttemptRequest = !snapshot.network.isOffline
        guard isOnline else {
            restoredPulseTask?.cancel()
            didRecentlyRestoreConnection = false
            return
        }

        if restored {
            restoredPulseTask?.cancel()
            didRecentlyRestoreConnection = true
            restoredPulseTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.6))
                guard !Task.isCancelled else { return }
                didRecentlyRestoreConnection = false
            }
        }
    }
}
