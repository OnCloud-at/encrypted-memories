import Foundation
import MapKit
import PhotosCore
import Testing

@testable import MapCore

@Suite("Map prewarm framing")
struct PhotoMapPrewarmerTests {
    @Test func onlyADeviceThatShowedTheMapRemembersASizeToPrewarm() throws {
        let suite = "PhotoMapPrewarmerTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(PhotoMapPrewarmer.rememberedViewport(defaults: defaults) == nil, "no Map shown, no tiles requested")
        PhotoMapPrewarmer.rememberViewport(.zero, defaults: defaults)
        #expect(PhotoMapPrewarmer.rememberedViewport(defaults: defaults) == nil)

        PhotoMapPrewarmer.rememberViewport(CGSize(width: 393, height: 852), defaults: defaults)

        #expect(PhotoMapPrewarmer.rememberedViewport(defaults: defaults) == CGSize(width: 393, height: 852))
    }

    @Test @MainActor func disabledMapDoesNotStartPrewarm() throws {
        let suite = "PhotoMapPrewarmerDisabled-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppSettingsKey.mapAndPlacesEnabled)
        PhotoMapPrewarmer.rememberViewport(CGSize(width: 500, height: 500), defaults: defaults)
        let prewarmer = PhotoMapPrewarmer(defaults: defaults)
        prewarmer.prewarm(coordinates: [
            PhotoCoordinate(uid: PhotoUID(volumeID: "v", nodeID: "p"), latitude: 48, longitude: 16, date: .now)
        ])
        #expect(!prewarmer.isPrewarming)
    }
}
