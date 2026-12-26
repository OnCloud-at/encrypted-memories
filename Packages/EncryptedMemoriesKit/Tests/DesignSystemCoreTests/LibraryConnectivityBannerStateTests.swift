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
        let online = NetworkMonitor.isOnline(path)
        #expect(RetryButton.waitsForConnection(retryable: true, needsNetwork: true, online: online))
        #expect(!RetryButton.waitsForConnection(retryable: true, needsNetwork: false, online: online))
        #expect(!RetryButton.waitsForConnection(retryable: false, needsNetwork: true, online: online))
        path.requiresConnection = true
        #expect(NetworkMonitor.isOnline(path))
        #expect(NetworkMonitor.isOnline(.undetermined))
    }
}
