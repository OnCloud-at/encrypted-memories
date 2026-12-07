import PhotoViewerCore
import PhotosCore
import XCTest

final class ViewerInfoLocationTests: XCTestCase {
    private let metadata = PhotoMetadata(latitude: 48.3, longitude: 14.2)

    func testPlaceNameWithTextIsKeptExactlyAsGiven() {
        let location = ViewerInfoLocation(metadata: metadata, placeName: " Known place ", mapAndPlacesEnabled: true)
        XCTAssertEqual(location.placeName, " Known place ")
        XCTAssertEqual(location.markerTitle, " Known place ")
    }

    func testLocationSectionHasContentOnlyWithANameOrCoordinates() {
        let noCoordinates = PhotoMetadata()
        for name: String? in [nil, "", " ", "\n\u{00A0}"] {
            let location = ViewerInfoLocation(metadata: noCoordinates, placeName: name, mapAndPlacesEnabled: true)
            XCTAssertFalse(location.hasContent, "a blank name without coordinates leaves the section empty")
        }
        let hidden = ViewerInfoLocation(metadata: noCoordinates, placeName: "Known place", mapAndPlacesEnabled: false)
        XCTAssertFalse(hidden.hasContent, "Map and Places off hides the name; nothing else is left")
        let named = ViewerInfoLocation(metadata: noCoordinates, placeName: "Known place", mapAndPlacesEnabled: true)
        XCTAssertTrue(named.hasContent)
        for enabled in [true, false] {
            let located = ViewerInfoLocation(metadata: metadata, placeName: " ", mapAndPlacesEnabled: enabled)
            XCTAssertTrue(located.hasContent, "stored coordinates are always shown")
        }
    }

    func testMapAndPlacesOffKeepsOnlyStoredCoordinates() {
        let location = ViewerInfoLocation(metadata: metadata, placeName: "Known place", mapAndPlacesEnabled: false)
        XCTAssertNil(location.placeName)
        XCTAssertFalse(location.showsMap)
        XCTAssertEqual(location.coordinateText, PhotoCoordinateText.format(latitude: 48.3, longitude: 14.2))
    }
}
