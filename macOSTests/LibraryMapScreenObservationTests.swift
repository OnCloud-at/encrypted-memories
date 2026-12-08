import Foundation
import MapFeature
import MapKit
import MediaLocationCore
import Observation
import PhotosCore
import SwiftUI
import XCTest

final class LibraryMapScreenObservationTests: XCTestCase {
    @MainActor func testScreenBodyObservesIndexRevision() {
        let index = PhotoLocationIndex()
        let screen = LibraryMapScreen(
            LibraryMapView(
                index: index, thumbnail: { _ in nil }, loadThumbnail: { _ in nil }, onSelectPhoto: { _ in }))
        let probe = RevisionObservationProbe()
        withObservationTracking {
            _ = screen.body
        } onChange: {
            probe.recordChange()
        }
        index.merge([
            PhotoCoordinate(
                uid: PhotoUID(volumeID: "test", nodeID: "revision"),
                latitude: 20, longitude: 30, date: Date(timeIntervalSince1970: 1_700_000_000))
        ])
        XCTAssertTrue(probe.changed, "The screen body must observe an index revision")
    }
}

private final class RevisionObservationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var changed: Bool { lock.withLock { value } }
    func recordChange() { lock.withLock { value = true } }
}
