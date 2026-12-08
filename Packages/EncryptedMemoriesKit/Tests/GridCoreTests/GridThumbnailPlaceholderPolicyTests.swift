import XCTest

@testable import GridCore

final class GridThumbnailPlaceholderPolicyTests: XCTestCase {
    func testLightMovesTowardLowerRight() {
        let first = GridThumbnailPlaceholderPolicy.lightPosition(at: 0.25)
        let later = GridThumbnailPlaceholderPolicy.lightPosition(at: 1.0)
        XCTAssertLessThan(first, later)
    }
}
