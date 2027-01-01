import PhotosCore
import Testing

@testable import DesignSystemCore

@Suite struct LibraryConnectivityBannerStateTests {
    /// Cellular data and Personal Hotspot are online, also while the backup waits for Wi-Fi.
    @Test func expensiveReachablePathIsNeverOffline() {
        for isConstrained in [false, true] {
            let network = LibraryNetworkState(isReachable: true, isConstrained: isConstrained, isExpensive: true)
            #expect(NetworkMonitor.isOnline(network))
            for restored in [false, true] {
                #expect(
                    LibraryConnectivityBannerState.resolve(
                        isOnline: NetworkMonitor.isOnline(network),
                        didRecentlyRestoreConnection: restored
                    ) != .offline
                )
            }
        }
        var path = LibraryNetworkState(isReachable: false, isExpensive: true)
        #expect(!NetworkMonitor.isOnline(path))
        let online = !path.isOffline
        #expect(RetryButton.waitsForConnection(retryable: true, needsNetwork: true, online: online))
        #expect(!RetryButton.waitsForConnection(retryable: true, needsNetwork: false, online: online))
        #expect(!RetryButton.waitsForConnection(retryable: false, needsNetwork: true, online: online))
        let disconnected = path
        path.requiresConnection = true
        #expect(!RetryButton.waitsForConnection(retryable: true, needsNetwork: true, online: !path.isOffline))
        let reachable = LibraryNetworkState()
        for start in [disconnected, reachable] {
            let sequence = [start, path, reachable].map(NetworkMonitor.isOnline)
            #expect(sequence == [start.isReachable, false, true])
        }
        #expect(NetworkMonitor.isOnline(.undetermined))
    }

    @Test @MainActor func theBannerNeedsAnOfflineStateTheMonitorSaw() {
        let state = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: LibraryNetworkState()))
        let monitor = NetworkMonitor(state: state)
        state.update { $0.network = .init(isReachable: false) }
        monitor.apply(state.update { $0.network = .init() })
        #expect(!monitor.didRecentlyRestoreConnection)

        monitor.apply(state.update { $0.network = .init(isReachable: false) })
        monitor.apply(state.update { $0.network = .init() })
        #expect(monitor.didRecentlyRestoreConnection)
    }
}
