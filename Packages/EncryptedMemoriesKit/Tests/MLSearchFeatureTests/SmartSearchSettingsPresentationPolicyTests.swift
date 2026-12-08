import MLSearchCore
import Testing

@testable import MLSearchFeature

@Suite
struct SmartSearchSettingsPresentationPolicyTests {
    @Test func switchLooksOnWhileSmartSearchStartsBeforeAnythingIsStored() {
        #expect(SmartSearchSettingsPolicy.isToggleOn(isEnabled: false, isStarting: true))
        #expect(SmartSearchSettingsPolicy.isToggleOn(isEnabled: true, isStarting: false))
        #expect(!SmartSearchSettingsPolicy.isToggleOn(isEnabled: false, isStarting: false))
    }

    @Test func turningOnStartsWithoutAModelChoice() {
        #expect(content(isEnabled: false, isStarting: false) == .off)
        #expect(content(isEnabled: false, isStarting: true) == .starting)
    }

    @Test func runningSmartSearchShowsItsStatus() {
        #expect(content(isEnabled: true, hasSelectedModel: true) == .status)
    }

    @Test func enabledSmartSearchWithoutAModelAsksForOne() {
        // For example after the catalog dropped the selected model.
        #expect(content(isEnabled: true, hasSelectedModel: false) == .modelChoice)
    }

    @Test func unsupportedDeviceCannotStartSmartSearch() {
        #expect(content(isSupported: false, isEnabled: false, isStarting: true) == .unsupported)
    }

    @Test func enabledSmartSearchStaysManageableWhenSupportEnds() {
        #expect(content(isSupported: false, isEnabled: true, hasSelectedModel: true) == .status)
    }

    @Test func onlyReplacingAnActivatedModelAsksFirst() {
        #expect(SmartSearchSettingsPolicy.asksBeforeSwitching(hasActivatedModel: true))
        #expect(!SmartSearchSettingsPolicy.asksBeforeSwitching(hasActivatedModel: false))
    }

    @Test func theSwitchTurnsOnOnlyWithAVerifiedCatalogThatDoesNotPauseSmartSearch() {
        let paused = MLFeatureAvailability.paused(notice: "Paused")
        #expect(blocksSwitchOn(hasVerifiedCatalog: false, mlFeature: .available))
        #expect(blocksSwitchOn(hasVerifiedCatalog: true, mlFeature: paused))
        #expect(!blocksSwitchOn(hasVerifiedCatalog: true, mlFeature: .available))
        // Smart Search that is on or starting can always be turned off.
        #expect(!blocksSwitchOn(isEnabled: true, hasVerifiedCatalog: true, mlFeature: paused))
        #expect(!blocksSwitchOn(isStarting: true, hasVerifiedCatalog: false, mlFeature: paused))
        #expect(SmartSearchSettingsPolicy.pauseNotice(paused) == "Paused")
        #expect(SmartSearchSettingsPolicy.pauseNotice(.available) == nil)
    }

    private func blocksSwitchOn(
        isEnabled: Bool = false, isStarting: Bool = false, hasVerifiedCatalog: Bool, mlFeature: MLFeatureAvailability
    ) -> Bool {
        SmartSearchSettingsPolicy.blocksSwitchOn(
            isEnabled: isEnabled, isStarting: isStarting, hasVerifiedCatalog: hasVerifiedCatalog, mlFeature: mlFeature)
    }

    private func content(
        isSupported: Bool = true,
        isEnabled: Bool,
        hasSelectedModel: Bool = false,
        isStarting: Bool = false
    ) -> SmartSearchSettingsContent {
        SmartSearchSettingsPolicy.content(
            isSupported: isSupported,
            isEnabled: isEnabled,
            hasSelectedModel: hasSelectedModel,
            isStarting: isStarting
        )
    }
}
