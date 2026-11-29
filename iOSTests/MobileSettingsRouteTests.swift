import Testing

@testable import EncryptedMemoriesMobile

/// The privacy settings link opens in Settings only while Settings shows as the one presentation of the window.
@Suite struct MobileSettingsRouteTests {
    @Test func settingsTakeTheLinkOnlyWhileTheyShowAsTheOnePresentation() {
        #expect(MobileSceneContext.presentsOnlySettings(settingsVisible: true, presentationDepth: 1))
        #expect(
            !MobileSceneContext.presentsOnlySettings(settingsVisible: false, presentationDepth: 1),
            "Settings that are only requested while another sheet shows do not take the link")
        #expect(
            !MobileSceneContext.presentsOnlySettings(settingsVisible: true, presentationDepth: 2),
            "an alert or a sheet over Settings keeps the link waiting")
        #expect(!MobileSceneContext.presentsOnlySettings(settingsVisible: true, presentationDepth: 0))
    }
}
