import Foundation
import Testing

@testable import PhotosCore

/// How many batches the thumbnail crawl may run at once in the foreground, from the runtime state of the device.
@Suite("Thumbnail crawl budget")
struct ThumbnailCrawlBudgetTests {
    private func lanes(_ snapshot: LibraryRuntimeSnapshot, upload: Bool = false, base: Int = 4) -> Int {
        LibraryResourcePolicy.lanes(for: .thumbnailCrawl, snapshot, hasRunningUpload: upload, base: base)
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

    @Test func theSearchIndexKeepsItsLaneAtSeriousHeatAndYieldsToThePersonAndToPressure() {
        func index(_ snapshot: LibraryRuntimeSnapshot) -> Int {
            LibraryResourcePolicy.lanes(for: .searchIndex, snapshot)
        }
        #expect(index(LibraryRuntimeSnapshot(thermalLevel: .serious)) == 1)
        #expect(index(LibraryRuntimeSnapshot(thermalLevel: .critical)) == 0)
        #expect(index(LibraryRuntimeSnapshot(isLowPowerMode: true)) == 0)
        #expect(index(LibraryRuntimeSnapshot(hasVisibleMediaDemand: true)) == 0)
        #expect(index(LibraryRuntimeSnapshot(activeUserTransferCount: 1)) == 0)
        #expect(index(LibraryRuntimeSnapshot(isOnExternalPower: false)) == 1)
        // In the background the analysis, its model and the suggestions stop when the person unplugs the device.
        for work in [LibraryLaneWork.searchIndex, .modelDownload, .searchSuggestions] {
            for isCharging in [true, false] {
                let snapshot = LibraryRuntimeSnapshot(
                    isOnExternalPower: isCharging, network: LibraryNetworkState(usedInterfaces: [.wifi]),
                    executionOpportunity: .backgroundPermitted, backgroundTurns: [.searchIndex, .suggestions])
                #expect(
                    LibraryResourcePolicy.lanes(for: work, snapshot) == (isCharging ? 1 : 0),
                    "\(work)")
            }
        }
    }
}
