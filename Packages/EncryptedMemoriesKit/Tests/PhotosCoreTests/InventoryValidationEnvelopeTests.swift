import XCTest

@testable import PhotosCore

final class InventoryValidationEnvelopeTests: XCTestCase {
    /// Saved caches carry this exact text. A change here invalidates every saved validation token.
    func testTheCurrentEnvelopeKeepsItsSavedText() {
        XCTAssertEqual(InventoryValidationEnvelope.stem, "photos-inventory-v")
        XCTAssertEqual(InventoryValidationEnvelope.currentPrefix, "photos-inventory-v3:")
    }

    func testTheMonitorSeedReadsTheCursorOfTheCurrentEnvelopeOnly() {
        XCTAssertEqual(
            LibraryChangeMonitorSeedPolicy.remoteRevision(from: "photos-inventory-v3:event-4"), "event-4")
        XCTAssertNil(LibraryChangeMonitorSeedPolicy.remoteRevision(from: "photos-inventory-v2:event-4"))
        XCTAssertNil(LibraryChangeMonitorSeedPolicy.remoteRevision(from: "event-4"))
    }
}
