import Foundation
import PhotosCore
import Testing

@testable import MLSearchCore
@testable import MLSearchFeature

@Suite
struct SmartSearchSettingsPresentationPolicyTests {
    #if DEBUG
        @MainActor @Test func photoInfoRebindsWhenRecognitionReturnsBeforeTheNextFrame() async throws {
            let controller = try SmartSearchDiscoverySchedulerTests.makeController()
            let model = PeopleModel()
            let uid = PhotoUID(volumeID: "v", nodeID: "portrait")
            var state = MLSmartSearchSnapshot(
                isEnabled: true, hasRestoredState: true, selectedModelID: nil, phase: .selectingModel,
                installedModelBytes: 0, availableModels: [], isSearchAvailable: true)
            state.faceRecognitionEnabled = true
            state.faceAccess = .init()
            controller.apply(state)
            model.bind(controller)
            model.editFailure = .changed
            let info = PeoplePhotoSection.Request(search: controller, uid: uid)
            let queued = PeoplePortrait.reader(for: controller) { _, _ in
                Issue.record("A portrait from the earlier session must not reach the cache")
                return nil
            }
            let suggestions = PeopleSearchSuggestions.Request("Mila", search: controller)
            controller.setFaceRecognition(false)
            controller.setFaceRecognition(true)
            #expect(!model.isCurrent(controller))
            let old = state
            state.faceIntent = 2
            state.faceAccess = .init()
            controller.apply(state)
            controller.apply(old)
            #expect(info != PeoplePhotoSection.Request(search: controller, uid: uid))
            #expect(suggestions != PeopleSearchSuggestions.Request("Mila", search: controller))
            model.bind(controller)
            #expect(model.isCurrent(controller) && model.editFailure == nil)
            _ = await queued(uid)
            let current = PeoplePortrait.reader(for: controller) { _, permitted in
                #expect(permitted())
                state.faceAccess?.presentation.invalidate()
                #expect(!permitted())
                return nil
            }
            _ = await current(uid)
            #expect(PeoplePhotoSection.Request(search: controller, uid: uid).source == nil)
            await model.follow(nil, person: 1)
            #expect(model.shouldCloseDetail)
            await controller.lifecycleActor.shutdown()
        }
    #endif

    @MainActor @Test func aRetainedPeopleOverviewClaimsNoSearchOnceItCannotBeConfirmed() {
        let model = PeopleModel()
        model.present(PeopleDirectory([], progress: 0.4))
        #expect(model.directory?.finding == true)
        model.present(PeopleDirectory([], progress: nil, isAuthoritative: false))
        let retained = model.directory
        #expect(retained?.isAuthoritative == true && retained?.finding == false && retained?.progress == nil)
    }

    @Test func theSwitchTurnsOnOnlyWithAVerifiedCatalogThatDoesNotPauseSmartSearch() {
        #expect(
            SmartSearchSettingsPolicy.content(
                isSupported: true, isEnabled: false, hasSelectedModel: true, isStarting: false, removal: .pending
            ) == .removing)
        #expect(
            SmartSearchSettingsPolicy.content(
                isSupported: true, isEnabled: false, hasSelectedModel: false, isStarting: false, removal: .unknown
            ) == .unknown)
        let paused = MLFeatureAvailability.paused(notice: "Paused")
        #expect(blocksSwitchOn(hasVerifiedCatalog: false, mlFeature: .available))
        #expect(blocksSwitchOn(hasVerifiedCatalog: true, mlFeature: paused))
        #expect(!blocksSwitchOn(hasVerifiedCatalog: true, mlFeature: .available))
        #expect(blocksSwitchOn(isSupported: false, hasVerifiedCatalog: true, mlFeature: .available))
        #expect(blocksSwitchOn(phase: .deleting, hasVerifiedCatalog: true, mlFeature: .available))
        #expect(blocksSwitchOn(removal: .pending, hasVerifiedCatalog: true, mlFeature: .available))
        // Smart Search that is on or starting can always be turned off.
        #expect(!blocksSwitchOn(isEnabled: true, hasVerifiedCatalog: true, mlFeature: paused))
        #expect(!blocksSwitchOn(isStarting: true, hasVerifiedCatalog: false, mlFeature: paused))
        #expect(SmartSearchSettingsPolicy.pauseNotice(paused) == "Paused")
        #expect(SmartSearchSettingsPolicy.pauseNotice(.available) == nil)
    }

    private func blocksSwitchOn(
        isSupported: Bool = true, isEnabled: Bool = false, isStarting: Bool = false,
        phase: MLSmartSearchPhase = .disabled, removal: MLSmartSearchSnapshot.Removal = .none,
        hasVerifiedCatalog: Bool, mlFeature: MLFeatureAvailability
    ) -> Bool {
        MLSmartSearchSnapshot(
            isSupported: isSupported, isEnabled: isEnabled, removal: removal, selectedModelID: nil, phase: phase,
            installedModelBytes: 0,
            hasVerifiedCatalog: hasVerifiedCatalog, mlFeature: mlFeature, availableModels: [], isSearchAvailable: false
        ).settingsSwitchDisabled(isStarting: isStarting)
    }
}
