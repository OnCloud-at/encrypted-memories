import GridCore
import UIKit
import XCTest

@testable import TimelineUIKitFeature

final class MobileSearchScopeBarLayoutTests: XCTestCase {
    func testOnlyTheSearchPickerCanMoveTheGrid() {
        typealias Clearance = UIKitTimelineGridHostView.ScopePickerClearance
        let safeAreaTop: CGFloat = 116
        let gap = SquareTileGridEngine.standardOuterMargin
        let searchPicker = Clearance.Control(
            frame: CGRect(x: 24, y: 86, width: 180, height: 25), inSearchBar: true)
        let unrelated = Clearance.Control(
            frame: CGRect(x: 24, y: 116, width: 180, height: 25), inSearchBar: false)

        let searchClearance = Clearance.clearance(for: [searchPicker], safeAreaTop: safeAreaTop, gap: gap)
        XCTAssertNotNil(searchClearance)
        XCTAssertNil(Clearance.clearance(for: [unrelated], safeAreaTop: safeAreaTop, gap: gap))
        XCTAssertEqual(
            Clearance.clearance(for: [searchPicker, unrelated], safeAreaTop: safeAreaTop, gap: gap), searchClearance)
    }
}
