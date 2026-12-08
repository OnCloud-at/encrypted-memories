import Foundation
import PhotoViewerCore
import XCTest

final class ViewerProgressAdmissionTests: XCTestCase {
    func testEachLoadGateHasIndependentAdmissionState() throws {
        let first = ViewerProgressAdmission()
        let second = ViewerProgressAdmission()

        XCTAssertEqual(try XCTUnwrap(first.admit(0)).step, 0)
        XCTAssertEqual(try XCTUnwrap(second.admit(0)).step, 0)

        first.close()
        XCTAssertNil(first.admit(1))
        XCTAssertEqual(try XCTUnwrap(second.admit(1)).step, 100)
    }
}
