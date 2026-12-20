import UIKit
import XCTest

@testable import TimelineUIKitFeature

final class MobileSearchScopeBarLayoutTests: XCTestCase {
    @MainActor func testOnlyTheGridSearchControllerCanSupplyItsScopePicker() {
        typealias Clearance = UIKitTimelineGridHostView.ScopePickerClearance
        let presented = UIViewController()
        let owner = UISearchController(searchResultsController: nil)
        presented.navigationItem.searchController = owner
        let grid = UIView()
        presented.view.addSubview(grid)

        let navigationBar = UINavigationBar()
        navigationBar.clipsToBounds = false
        let unrelated = UISearchController(searchResultsController: nil)
        let staleItem = UINavigationItem()
        staleItem.searchController = unrelated
        navigationBar.setItems([staleItem], animated: false)
        navigationBar.addSubview(owner.searchBar)
        owner.searchBar.clipsToBounds = false
        let picker = UISegmentedControl()
        picker.clipsToBounds = false
        owner.searchBar.addSubview(picker)
        owner.searchBar.addSubview(unrelated.searchBar)
        unrelated.searchBar.clipsToBounds = false
        let unrelatedPicker = UISegmentedControl()
        unrelatedPicker.clipsToBounds = false
        unrelated.searchBar.addSubview(unrelatedPicker)
        let unrelatedControl = UISegmentedControl()
        unrelatedControl.clipsToBounds = false
        navigationBar.addSubview(unrelatedControl)

        XCTAssertEqual(Clearance.scopePickers(in: navigationBar, grid: grid, presentedController: presented), [picker])
        XCTAssertTrue(Clearance.scopePickers(in: navigationBar, grid: UIView(), presentedController: presented).isEmpty)
        presented.navigationItem.searchController = nil
        XCTAssertTrue(Clearance.scopePickers(in: navigationBar, grid: grid, presentedController: presented).isEmpty)
    }
}
