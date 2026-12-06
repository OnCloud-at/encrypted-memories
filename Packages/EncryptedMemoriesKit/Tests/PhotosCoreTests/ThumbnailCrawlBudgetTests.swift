import Foundation
import Testing

@testable import PhotosCore

/// How many batches the thumbnail crawl may run at once in the foreground, from the runtime state of the device.
@Suite("Thumbnail crawl budget")
struct ThumbnailCrawlBudgetTests {
    private let governor = LibraryWorkloadGovernorPolicy()

    private func lanes(
        _ snapshot: LibraryRuntimeSnapshot, usesMobileData: Bool = false, upload: Bool = false, base: Int = 4
    ) -> Int {
        governor.thumbnailCrawlBudget(
            for: snapshot, usesMobileData: usesMobileData, hasRunningUpload: upload, baseConcurrency: base
        ).maxConcurrentItems
    }

    @Test func aDeviceWithoutPressureRunsEveryLane() {
        #expect(lanes(LibraryRuntimeSnapshot()) == 4)
        #expect(lanes(LibraryRuntimeSnapshot(thermalLevel: .fair)) == 4, "fair heat is not pressure")
    }

    @Test func seriousHeatLowPowerModeAndARunningUploadLeaveOneLane() {
        #expect(lanes(LibraryRuntimeSnapshot(thermalLevel: .serious)) == 1)
        #expect(lanes(LibraryRuntimeSnapshot(isLowPowerMode: true)) == 1)
        #expect(lanes(LibraryRuntimeSnapshot(), upload: true) == 1, "the backup uploads")
        #expect(lanes(LibraryRuntimeSnapshot(activeUserTransferCount: 1)) == 1, "the person transfers")
        #expect(lanes(LibraryRuntimeSnapshot(activeUserTransferCount: 2), upload: true) == 1)
    }

    @Test func criticalHeatHoldsTheCrawl() {
        #expect(lanes(LibraryRuntimeSnapshot(thermalLevel: .critical)) == 0)
    }

    @Test func lowDataModeHoldsTheCrawlWhateverTheSetting() {
        let snapshot = LibraryRuntimeSnapshot(network: LibraryNetworkState(isConstrained: true))
        #expect(lanes(snapshot, usesMobileData: false) == 0)
        #expect(lanes(snapshot, usesMobileData: true) == 0, "Low Data Mode asks apps to move less data")
    }

    @Test func cellularDataHoldsTheCrawlOnlyWhileTheSettingIsOff() {
        let snapshot = LibraryRuntimeSnapshot(network: LibraryNetworkState(isExpensive: true))
        #expect(lanes(snapshot, usesMobileData: false) == 0)
        #expect(lanes(snapshot, usesMobileData: true) == 4, "the setting lets the crawl use cellular data")
        #expect(lanes(LibraryRuntimeSnapshot(), usesMobileData: false) == 4, "Wi-Fi never waits")
    }

    @Test func aVPNOverCellularDataCountsAsCellularData() {
        let tunnel = LibraryNetworkPath(
            isSatisfied: true, usedInterfaces: [.other], availableInterfaces: [.other, .cellular])
        let snapshot = LibraryRuntimeSnapshot(network: LibraryNetworkState(path: tunnel))
        #expect(lanes(snapshot, usesMobileData: false) == 0)
    }

    @Test func noNetworkPathAndNoNetworkAtAllDoNotHoldTheCrawl() {
        // An offline crawl fails its batches and backs off; it never waits for a network that the person controls.
        let offline = LibraryRuntimeSnapshot(network: LibraryNetworkState(isReachable: false, isExpensive: true))
        #expect(lanes(offline, usesMobileData: false) == 4)
        // Before the first path nothing is known, and the process state of the package tests starts that way.
        #expect(lanes(LibraryRuntimeSnapshot(network: .undetermined), usesMobileData: false) == 4)
    }

    @Test func heatKeepsTheLaneRuleOnACellularNetworkThatTheSettingAllows() {
        let cellular = LibraryNetworkState(isExpensive: true)
        #expect(lanes(LibraryRuntimeSnapshot(thermalLevel: .serious, network: cellular), usesMobileData: true) == 1)
        #expect(lanes(LibraryRuntimeSnapshot(thermalLevel: .critical, network: cellular), usesMobileData: true) == 0)
    }

    @Test func theLanesNeverExceedTheBase() {
        #expect(lanes(LibraryRuntimeSnapshot(), base: 1) == 1)
        #expect(lanes(LibraryRuntimeSnapshot(), base: 10) == 10)
    }
}
