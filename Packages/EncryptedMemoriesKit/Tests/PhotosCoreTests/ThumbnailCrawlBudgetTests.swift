import Foundation
import Testing

@testable import PhotosCore

/// How many batches the thumbnail crawl may run at once in the foreground, from the runtime state of the device.
@Suite("Thumbnail crawl budget")
struct ThumbnailCrawlBudgetTests {
    private let governor = LibraryWorkloadGovernorPolicy()

    private func lanes(_ snapshot: LibraryRuntimeSnapshot, upload: Bool = false, base: Int = 4) -> Int {
        governor.thumbnailCrawlBudget(for: snapshot, hasRunningUpload: upload, baseConcurrency: base)
            .maxConcurrentItems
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

    @Test func criticalHeatAndAPlayingVideoHoldTheCrawl() {
        #expect(lanes(LibraryRuntimeSnapshot(activeVideoPlaybackCount: 1)) == 0)
        #expect(lanes(LibraryRuntimeSnapshot(thermalLevel: .critical)) == 0)
    }

    @Test func theNetworkDoesNotChangeTheLanes() {
        // The "Use Cellular Data" switch applies to backup uploads only.
        let networks = [
            LibraryNetworkState(isExpensive: true),
            LibraryNetworkState(isConstrained: true),
            LibraryNetworkState(isConstrained: true, isExpensive: true),
            LibraryNetworkState(isReachable: false),
            .undetermined,
        ]
        for network in networks {
            #expect(lanes(LibraryRuntimeSnapshot(network: network)) == 4, "\(network)")
            #expect(lanes(LibraryRuntimeSnapshot(thermalLevel: .serious, network: network)) == 1, "\(network)")
            #expect(lanes(LibraryRuntimeSnapshot(thermalLevel: .critical, network: network)) == 0, "\(network)")
        }
    }

    @Test func theLanesNeverExceedTheBase() {
        #expect(lanes(LibraryRuntimeSnapshot(), base: 1) == 1)
        #expect(lanes(LibraryRuntimeSnapshot(), base: 10) == 10)
    }
}
