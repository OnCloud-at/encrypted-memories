import Foundation
import Testing

@testable import TimelineCore

@Suite struct LibraryRefreshBannerStateTests {
    @Test func refreshRoutesWaitForRunningRefresh() {
        var state = LibraryRefreshBannerState()
        let result7 = state.beginRemoteRefresh()
        #expect(result7)
        let result8 = state.beginManualRefresh()
        #expect(!result8)
        let result9 = state.beginRemoteRefresh()
        #expect(!result9)
        #expect(state.message == nil)

        state.finishRemoteRefresh(succeeded: true)
        let result10 = state.beginManualRefresh()
        #expect(result10)
        let result11 = state.beginRemoteRefresh()
        #expect(!result11)
        #expect(state.message == .refreshing)

        for unsettled in [TimelineRefreshFailureReason.pendingInventoryVisibility, .superseded] {
            #expect(state.finishManualRefresh(failureReason: unsettled) == nil)
            #expect(state.message == nil, "nothing failed")
            _ = state.beginManualRefresh()
        }
        #expect(state.finishManualRefresh(failureReason: .other) != nil)
        #expect(state.message == .refreshFailed)
    }

    @Test func backupDecisionsSetMessageAndGate() {
        var state = LibraryRefreshBannerState()
        state.beginBackupUploadRefresh()
        #expect(state.isBusy)
        #expect(state.message == .refreshing)

        #expect(state.applyBackupUploadRefresh(.retry(after: .zero)) == nil)
        #expect(state.isBusy)
        #expect(state.message == .waitingForRefresh)

        #expect(state.applyBackupUploadRefresh(.succeeded) != nil)
        #expect(!state.isBusy)
        #expect(state.message == .refreshed)

        state.beginBackupUploadRefresh()
        #expect(state.applyBackupUploadRefresh(.cancelled) == nil)
        #expect(!state.isBusy)
        #expect(state.message == nil)
    }

    /// A backup upload starts this refresh in the background. Its failure stays silent and the next refresh tries
    /// again; the menu refresh keeps its failure banner because the person asked for it.
    @Test func failedBackupRefreshStaysSilentAndReleasesTheGate() {
        var state = LibraryRefreshBannerState()
        state.beginBackupUploadRefresh()
        #expect(state.message == .refreshing)

        #expect(state.applyBackupUploadRefresh(.failed) == nil)

        #expect(!state.isBusy)
        #expect(state.message == nil)
    }

    @Test func failedBackupRefreshRemovesTheWaitingMessageOfEarlierRetries() {
        var state = LibraryRefreshBannerState()
        state.beginBackupUploadRefresh()
        _ = state.applyBackupUploadRefresh(.retry(after: .zero))
        #expect(state.message == .waitingForRefresh)

        #expect(state.applyBackupUploadRefresh(.failed) == nil)

        #expect(state.message == nil)
    }

    @Test func scopeLossClearsBannerAndGate() {
        var state = LibraryRefreshBannerState()
        _ = state.beginManualRefresh()
        state.loseScopeAccess()

        #expect(!state.isBusy)
        #expect(state.message == nil)
    }
}
