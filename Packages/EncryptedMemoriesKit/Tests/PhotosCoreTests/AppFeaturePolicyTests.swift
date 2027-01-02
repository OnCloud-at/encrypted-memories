import XCTest

@testable import PhotosCore

final class AppFeaturePolicyTests: XCTestCase {
    func testSmartSearchRemainsAvailableWithoutNeuralEngine() {
        let device = AppDeviceCapabilities(available: [], physicalMemoryBytes: 8 << 30)
        XCTAssertEqual(
            AppFeaturePolicy.production.availability(of: .smartSearch, device: device),
            .available
        )
    }

    func testUnsupportedCapabilityHidesSpecializedFeature() {
        let device = AppDeviceCapabilities(available: [], physicalMemoryBytes: 8 << 30)
        XCTAssertEqual(
            AppFeaturePolicy.production.availability(of: .peopleRecognition, device: device),
            .unavailable
        )
    }
}
