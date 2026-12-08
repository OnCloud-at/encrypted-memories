import Foundation
import PhotosCore
import XCTest

final class PrivacyPreviewPolicyTests: XCTestCase {
    func testPreviewCoverRequiresEnabledPreferenceAndInactiveScene() {
        XCTAssertFalse(PrivacyPreviewPolicy.shouldCover(enabled: false, isSceneActive: false, isWindowVisible: true))
        XCTAssertFalse(PrivacyPreviewPolicy.shouldCover(enabled: true, isSceneActive: true, isWindowVisible: true))
        XCTAssertTrue(PrivacyPreviewPolicy.shouldCover(enabled: true, isSceneActive: false, isWindowVisible: true))
        XCTAssertTrue(PrivacyPreviewPolicy.shouldCover(enabled: true, isSceneActive: true, isWindowVisible: false))
    }
}
