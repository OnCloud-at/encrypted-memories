import PhotosCore
import Testing

@testable import DesignSystemCore

@Suite struct LibraryConnectivityBannerStateTests {
    /// Cellular data and Personal Hotspot are online, also while the backup waits for Wi-Fi.
    @MainActor @Test func expensiveReachablePathIsNeverOffline() {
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
        let local = PhotoUID(localPending: .file, identifier: "local.mov")
        let retry = OfflineRetry(style: .prominent, needsNetwork: !local.isLocalPending, reload: nil)
        #expect(retry.canProceed(online: NetworkMonitor.isOnline(path)))
        #expect(!OfflineRetry(style: .prominent, reload: nil).canProceed(online: NetworkMonitor.isOnline(path)))
        path.requiresConnection = true
        #expect(NetworkMonitor.isOnline(path))
        #expect(NetworkMonitor.isOnline(.undetermined))
    }
}
