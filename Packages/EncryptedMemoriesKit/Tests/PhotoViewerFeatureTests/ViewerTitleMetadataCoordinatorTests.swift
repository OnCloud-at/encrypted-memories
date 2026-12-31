import PhotosCore
import XCTest

@testable import PhotoViewerCore

final class ViewerTitleMetadataCoordinatorTests: XCTestCase {
    @MainActor
    func testCancelledPrivacyResolutionCanResolveAfterReenabling() async {
        let places = TogglePlaceResolver()
        let item = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "n0"), captureTime: .distantPast, mediaType: "image/jpeg")
        let coordinator = ViewerTitleMetadataCoordinator(
            metadataProvider: MetadataProvider(), placeNameResolver: places)

        let disabled = await coordinator.resolve(item)
        XCTAssertNil(disabled.placeName)
        await places.enable()
        let cached = await coordinator.resolve(item)
        XCTAssertNil(cached.placeName, "cached disabled result is the negative control")
        coordinator.cancelAll()
        let refreshed = await coordinator.resolve(item)
        XCTAssertEqual(refreshed.placeName, "48.0,16.2")
    }
}

final class ViewerTitleFormatterTests: XCTestCase {
    func testMobileTitleKeepsItsPlaceAndMinuteWhileVoiceOverGetsThePosition() {
        let date = Date(timeIntervalSince1970: 1_767_225_610)
        let locale = Locale(identifier: "en_US")
        let first = ViewerTitleFormatter.make(
            captureDate: date, index: 0, total: 25, locationName: "Vienna", layout: .dateAndPlace, locale: locale)
        let second = ViewerTitleFormatter.make(
            captureDate: date.addingTimeInterval(20), index: 1, total: 25, locationName: "Vienna",
            layout: .dateAndPlace, locale: locale)
        XCTAssertEqual(first.line1, "Vienna")
        XCTAssertFalse(first.line2.isEmpty)
        XCTAssertEqual(first.line2, second.line2)
        XCTAssertFalse(second.line2.contains("2 of 25"))
        XCTAssertEqual(second.accessibilityPosition, "2 of 25")
    }
}

private actor MetadataProvider: PhotoMetadataProvider {
    private var requested = Set<String>()

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        requested.insert(uid.nodeID)
        let suffix = Double(uid.nodeID.dropFirst()) ?? 0
        return PhotoMetadata(latitude: 48 + suffix / 10, longitude: 16.2)
    }
}

private actor TogglePlaceResolver: PlaceNameResolving {
    private var enabled = false

    func enable() { enabled = true }

    func placeName(latitude: Double, longitude: Double) async -> String? {
        enabled ? String(format: "%.1f,%.1f", latitude, longitude) : nil
    }
}
