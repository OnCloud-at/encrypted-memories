import Foundation
import PhotosCore
import XCTest

/// Which network path counts as expensive (cellular data or Personal Hotspot) for the backup's mobile-data setting.
final class LibraryNetworkPathTests: XCTestCase {
    func testTheSystemsExpensiveFlagDecides() {
        let cellular = LibraryNetworkPath(isSatisfied: true, isExpensive: true, availableInterfaces: [.cellular])
        XCTAssertTrue(LibraryNetworkState.isExpensive(cellular))
        let wiFi = LibraryNetworkPath(isSatisfied: true, availableInterfaces: [.wifi])
        XCTAssertFalse(LibraryNetworkState.isExpensive(wiFi))
    }

    func testVPNOverCellularDataIsExpensive() {
        let vpn = LibraryNetworkPath(
            isSatisfied: true, usedInterfaces: [.other], availableInterfaces: [.other, .cellular])
        XCTAssertTrue(LibraryNetworkState.isExpensive(vpn))
    }

    func testVPNOverWiFiOrEthernetIsNotExpensive() {
        for physical in [LibraryNetworkInterfaceKind.wifi, .wiredEthernet] {
            let vpn = LibraryNetworkPath(
                isSatisfied: true, usedInterfaces: [.other], availableInterfaces: [.other, physical])
            XCTAssertFalse(LibraryNetworkState.isExpensive(vpn), "\(physical)")
            let both = LibraryNetworkPath(
                isSatisfied: true, usedInterfaces: [.other], availableInterfaces: [.other, .cellular, physical])
            XCTAssertFalse(LibraryNetworkState.isExpensive(both), "\(physical) next to cellular")
        }
    }

    func testCellularNextToATunnelThatThePathDoesNotUseKeepsTheSystemsAnswer() {
        let wiFi = LibraryNetworkPath(isSatisfied: true, availableInterfaces: [.other, .cellular])
        XCTAssertFalse(LibraryNetworkState.isExpensive(wiFi))
    }

    func testStateFromAPathKeepsReachabilityAndLowDataMode() {
        let state = LibraryNetworkState(
            path: LibraryNetworkPath(
                isSatisfied: false, isConstrained: true, usedInterfaces: [.other],
                availableInterfaces: [.other, .cellular]))
        XCTAssertEqual(
            state,
            LibraryNetworkState(
                isReachable: false, isConstrained: true, isExpensive: true, isDetermined: true,
                usedInterfaces: [.other], availableInterfaces: [.other, .cellular]))
        XCTAssertEqual(LibraryNetworkState.diagnosticList(state.availableInterfaces), "cellular,other")
        XCTAssertEqual(LibraryNetworkState.diagnosticList([]), "")
    }

    /// The network queue and the main actor write at the same time. A subscriber must end on the newest snapshot.
}
