import AppRouteIntents
import Foundation
import PhotosCore
import Testing

@testable import EncryptedMemoriesMobile

/// Links and Shortcuts actions on iPhone and iPad: the account states they wait for and the texts that the app
/// bundle ships for the Shortcuts app and Siri.
@Suite struct MobileAppRouteTests {
    @Test func routesWaitWhileTheSavedSessionIsRestored() {
        #expect(MobileRootPresentation.restoringSession.routeSession(isSigningOut: false) == .restoring)
    }

    @Test func routesOpenOnlyForASignedInAccount() {
        #expect(MobileRootPresentation.signedIn.routeSession(isSigningOut: false) == .usable)
        #expect(MobileRootPresentation.signedOut.routeSession(isSigningOut: false) == .signedOut)
        #expect(MobileRootPresentation.unsupportedDevice.routeSession(isSigningOut: false) == .signedOut)
    }

    @Test func routesAreDroppedWhileASignOutRunsOrItsCleanupFailed() {
        for presentation in [
            MobileRootPresentation.restoringSession, .signedIn, .signedOut, .unsupportedDevice,
        ] {
            #expect(presentation.routeSession(isSigningOut: true) == .signedOut)
        }
    }

    /// Xcode extracts the intents from the statically linked package into the app's App Intents metadata; the
    /// system reads only that file, so every action and every App Shortcut must be in the shipped bundle.
    @Test func theAppBundleListsEveryActionAndItsShortcut() throws {
        let url = try #require(
            Bundle.main.url(forResource: "extract", withExtension: "actionsdata", subdirectory: "Metadata.appintents"))
        let metadata = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let actions = try #require(metadata["actions"] as? [String: Any])
        #expect(Set(actions.keys) == ["OpenLibraryIntent", "ShowOnThisDayIntent", "OpenCollectionIntent"])
        let shortcuts = try #require(metadata["autoShortcuts"] as? [[String: Any]])
        let shortcutActions = shortcuts.compactMap { $0["actionIdentifier"] as? String }
        #expect(shortcutActions == ["OpenLibraryIntent", "ShowOnThisDayIntent", "OpenCollectionIntent"])
    }
}
