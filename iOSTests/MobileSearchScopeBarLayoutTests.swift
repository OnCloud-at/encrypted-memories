import UIKit
import XCTest

@testable import TimelineUIKitFeature

final class MobileSearchScopeBarLayoutTests: XCTestCase {
    @MainActor func testOnlyTheGridSearchControllerCanSupplyItsScopePicker() {
        typealias Clearance = UIKitTimelineGridHostView.ScopePickerClearance
        let owner = UISearchController(searchResultsController: nil)
        let unrelated = UISearchController(searchResultsController: nil)

        XCTAssertTrue(Clearance.isScopePicker(in: owner.searchBar, owningSearchBar: owner.searchBar))
        XCTAssertFalse(Clearance.isScopePicker(in: unrelated.searchBar, owningSearchBar: owner.searchBar))
        XCTAssertFalse(Clearance.isScopePicker(in: nil, owningSearchBar: owner.searchBar))
    }
}
