import MLSearchCore
import Testing

@testable import MLSearchFeature

@Suite
struct SmartSearchSettingsPresentationPolicyTests {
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
