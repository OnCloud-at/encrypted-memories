import MLSearchCore
import PhotosCore
import Testing

@testable import MLSearchFeature

@Suite
struct SmartSearchSettingsPresentationPolicyTests {
    @Test func theSwitchTurnsOnOnlyWithAVerifiedCatalogAndWithoutARestriction() {
        #expect(blocksSwitchOn(hasVerifiedCatalog: false, isRestricted: false))
        #expect(blocksSwitchOn(hasVerifiedCatalog: true, isRestricted: true))
        #expect(!blocksSwitchOn(hasVerifiedCatalog: true, isRestricted: false))
        // Smart Search that is on or starting can always be turned off.
        #expect(!blocksSwitchOn(isEnabled: true, hasVerifiedCatalog: true, isRestricted: true))
        #expect(!blocksSwitchOn(isStarting: true, hasVerifiedCatalog: false, isRestricted: true))

        for restriction in [AppFeatureRestriction.paused, nil] {
            let failed = MLSmartSearchSnapshot(
                isEnabled: false, selectedModelID: nil,
                phase: .failed(.init(kind: .storage, isRetryable: true, debugDescription: "")),
                installedModelBytes: 0, restriction: restriction, needsLocalRecovery: true,
                availableModels: [], isSearchAvailable: false)
            #expect(SmartSearchSettingsPolicy.content(failed, isStarting: false) == .statusOnly)
        }
    }

    private func blocksSwitchOn(
        isEnabled: Bool = false, isStarting: Bool = false, hasVerifiedCatalog: Bool, isRestricted: Bool
    ) -> Bool {
        SmartSearchSettingsPolicy.blocksSwitchOn(
            isEnabled: isEnabled, isStarting: isStarting, hasVerifiedCatalog: hasVerifiedCatalog,
            isRestricted: isRestricted)
    }
}
