import Foundation
import Testing

@testable import PhotosCore

@MainActor
@Suite struct LibraryRuntimeActivityHoldTests {
    private let automaticBackup = LibraryWorkRequest(
        workload: .backupMaterialization, intent: .automatic, memoryClass: .small)

    private func automaticBackupRuns(_ state: LibraryRuntimeState) -> Bool {
        LibraryResourcePolicy().budget(for: automaticBackup, snapshot: state.snapshot()).isAdmitted
    }

    @Test func theEndOfTheUseReleasesThePermitAndAutomaticWorkRunsAgain() {
        let state = LibraryRuntimeState()
        let hold = LibraryRuntimeActivityHold(.videoPlayback, runtimeState: state)

        hold.update(isInUse: true, sceneIsActive: true)
        #expect(state.snapshot().activeVideoPlaybackCount == 1)
        #expect(!automaticBackupRuns(state))

        hold.update(isInUse: false, sceneIsActive: true)
        #expect(state.snapshot().activeVideoPlaybackCount == 0)
        #expect(automaticBackupRuns(state))
    }

    @Test func aSceneThatIsNotActiveReleasesThePermitAndAnActiveSceneHoldsItAgain() {
        let state = LibraryRuntimeState()
        let hold = LibraryRuntimeActivityHold(.videoPlayback, runtimeState: state)

        hold.update(isInUse: true, sceneIsActive: true)
        hold.update(isInUse: true, sceneIsActive: false)
        #expect(state.snapshot().activeVideoPlaybackCount == 0)
        #expect(automaticBackupRuns(state))

        hold.update(isInUse: true, sceneIsActive: true)
        #expect(state.snapshot().activeVideoPlaybackCount == 1)
        #expect(!automaticBackupRuns(state))
        hold.end()
        #expect(state.snapshot().activeVideoPlaybackCount == 0)
    }

    @Test func anAccountChangeRenewsAHeldActivity() {
        let state = LibraryRuntimeState()
        let hold = LibraryRuntimeActivityHold(.search, runtimeState: state)
        hold.update(isInUse: true, sceneIsActive: true)
        state.beginNewGeneration()
        #expect(state.snapshot().activeSearchCount == 0)

        hold.update(isInUse: true, sceneIsActive: true)
        #expect(state.snapshot().activeSearchCount == 1)
        hold.update(isInUse: true, sceneIsActive: true)
        #expect(state.snapshot().activeSearchCount == 1)
    }

    @Test func searchTextInASceneThatIsNotActiveDoesNotBlockAutomaticWork() {
        let state = LibraryRuntimeState()
        let hold = LibraryRuntimeActivityHold(.search, runtimeState: state)

        hold.updateSearch(text: "beach", isShown: true, sceneIsActive: true)
        #expect(state.snapshot().activeSearchCount == 1)
        #expect(!automaticBackupRuns(state))

        hold.updateSearch(text: "beach", isShown: true, sceneIsActive: false)
        #expect(state.snapshot().activeSearchCount == 0)
        #expect(automaticBackupRuns(state))
    }

    @Test func clearingTheSearchFieldReleasesTheSearch() {
        let state = LibraryRuntimeState()
        let hold = LibraryRuntimeActivityHold(.search, runtimeState: state)

        hold.updateSearch(text: "beach", isShown: true, sceneIsActive: true)
        hold.updateSearch(text: "  ", isShown: true, sceneIsActive: true)
        #expect(state.snapshot().activeSearchCount == 0)
        #expect(automaticBackupRuns(state))
    }

    @Test func aSearchThatIsNotShownDoesNotBlockAutomaticWork() {
        let state = LibraryRuntimeState()
        let hold = LibraryRuntimeActivityHold(.search, runtimeState: state)

        hold.updateSearch(text: "beach", isShown: false, sceneIsActive: true)
        #expect(state.snapshot().activeSearchCount == 0)
        #expect(automaticBackupRuns(state))
    }
}
