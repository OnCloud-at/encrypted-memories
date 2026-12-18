import DesignSystemCore
import GridCore
import MLSearchCore
import MediaByteCache
import MediaCacheCore
import MediaCacheUIKitAdapter
import MediaFeedCore
import PhotosCore
import SwiftUI
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile
@testable import TimelineUIKitFeature

/// Hosted regression for issue #944: the search scope picker must leave a native-looking gap above
/// the first grid row, on iPhone and iPad alike. The scope picker appears when two or more scopes
/// are available and text entry activates the system search scope bar (`.onTextEntry`).
final class MobileSearchScopeBarLayoutTests: XCTestCase {
    /// While the picker is presented above the grid, the first row keeps the standard outer margin
    /// below the picker's chrome.
    @MainActor func testFirstGridRowKeepsGapBelowSearchScopeBar() async throws {
        let measurement = try await measureProbe(presentsScopePicker: true)
        let expectedGap = SquareTileGridEngine.standardOuterMargin
        XCTAssertGreaterThanOrEqual(
            measurement.gapBelowReference, expectedGap,
            "The first grid row must start at least \(expectedGap) points below the search scope picker. "
                + "Found \(measurement.gapBelowReference) points.")
        XCTAssertLessThanOrEqual(
            measurement.gapBelowReference, expectedGap + 0.5,
            "The first grid row must start at most \(expectedGap) points below the search scope picker, "
                + "with half a point of tolerance. Found \(measurement.gapBelowReference) points.")
    }

    /// The host is asked for the gap while no scope bar sits above the grid, because the system
    /// places the picker elsewhere (for example the bottom search placement). The first row must
    /// then keep the position it held before issue #944's gap existed: no phantom gap.
    @MainActor func testFirstGridRowStaysPutWhenNoScopeBarIsMeasured() async throws {
        let measurement = try await measureProbe(presentsScopePicker: false)
        XCTAssertEqual(
            measurement.firstRowTop, measurement.prePickerAnchor, accuracy: 0.5,
            "Without a scope bar above the grid the first row must keep its pre-#944 position "
                + "\(measurement.prePickerAnchor); found \(measurement.firstRowTop).")
    }

    /// A grid that does not start at the top of its window measures the picker in its own coordinates: the
    /// first row keeps the same gap below the picker as a grid at the window's top. Measuring the picker in
    /// window coordinates against the grid's own safe-area top would push the first row down by the offset.
    @MainActor func testAGridBelowTheWindowTopKeepsTheSameGapBelowTheScopeBar() async throws {
        let atTop = try await measureProbe(presentsScopePicker: true)
        let offset = try await measureProbe(presentsScopePicker: true, gridTopOffset: 40)
        XCTAssertGreaterThanOrEqual(atTop.gapBelowReference, SquareTileGridEngine.standardOuterMargin)
        XCTAssertGreaterThanOrEqual(offset.gapBelowReference, SquareTileGridEngine.standardOuterMargin)
        XCTAssertEqual(
            offset.gapBelowReference, atTop.gapBelowReference, accuracy: 0.5,
            "A grid 40 points below the window top must keep the gap \(atTop.gapBelowReference) below the "
                + "picker; found \(offset.gapBelowReference).")
    }

    /// A segmented control that sits directly in the navigation bar, outside every search bar, is not the
    /// scope picker. The first row must keep the position it holds while no picker is measured, so an
    /// unrelated control of another feature never moves the photos.
    @MainActor func testFirstGridRowStaysPutBelowAnUnrelatedNavigationBarControl() async throws {
        let measurement = try await measureProbe(
            presentsScopePicker: false, mountsUnrelatedNavigationBarControl: true)
        XCTAssertEqual(
            measurement.firstRowTop, measurement.prePickerAnchor, accuracy: 0.5,
            "An unrelated navigation-bar control must not move the first row from "
                + "\(measurement.prePickerAnchor); found \(measurement.firstRowTop).")
    }

    /// Which segmented control counts as the scope picker, and the clearance that it asks for, decided from
    /// frames alone so that the result does not depend on the runtime that hosts the test. Each case lists
    /// the controls in grid coordinates, the safe-area top, and the expected clearance.
    func testScopePickerClearanceCountsOnlyTheActualPicker() throws {
        typealias Control = UIKitTimelineGridHostView.ScopePickerClearance.Control
        let gap = SquareTileGridEngine.standardOuterMargin
        let cases: [(name: String, controls: [Control], safeAreaTop: CGFloat, expected: CGFloat?)] = [
            (
                "unrelated control above the safe-area top, outside the search bar",
                [Control(frame: CGRect(x: 24, y: 86, width: 180, height: 25), inSearchBar: false)], 116, nil
            ),
            (
                "the same control inside the search bar",
                [Control(frame: CGRect(x: 24, y: 86, width: 180, height: 25), inSearchBar: true)], 116, 7
            ),
            (
                "picker that ends ten points above the safe-area top",
                [Control(frame: CGRect(x: 24, y: 131, width: 180, height: 25), inSearchBar: true)], 166, 2
            ),
            (
                "picker that ends exactly at the safe-area top",
                [Control(frame: CGRect(x: 24, y: 141, width: 180, height: 25), inSearchBar: true)], 166, 12
            ),
            (
                "picker that ends a full gap above the safe-area top",
                [Control(frame: CGRect(x: 24, y: 129, width: 180, height: 25), inSearchBar: true)], 166, nil
            ),
            (
                "control that starts at the safe-area top, outside the search bar",
                [Control(frame: CGRect(x: 24, y: 166, width: 180, height: 25), inSearchBar: false)], 166, 37
            ),
            ("no segmented control", [], 166, nil),
        ]
        for testCase in cases {
            let clearance = UIKitTimelineGridHostView.ScopePickerClearance.clearance(
                for: testCase.controls, safeAreaTop: testCase.safeAreaTop, gap: gap)
            if let expected = testCase.expected {
                XCTAssertEqual(
                    try XCTUnwrap(clearance, testCase.name), expected, accuracy: 0.001, testCase.name)
            } else {
                XCTAssertNil(clearance, testCase.name)
            }
        }
    }

    /// Everything both tests need from one probe window: the reference bottom of the picker chrome,
    /// the first row's window-space top, and the row's position before issue #944's gap existed.
    private struct ProbeMeasurement: Equatable {
        let referenceBottom: CGFloat
        let firstRowTop: CGFloat
        /// Window-space top of the grid's content origin: where the first row sat before the gap
        /// existed, because the layout origin was the safe-area top with no scope-bar clearance.
        let prePickerAnchor: CGFloat

        var gapBelowReference: CGFloat { firstRowTop - referenceBottom }
    }

    /// Mounts the probe window, enters text, waits for the layout to settle, and measures the first
    /// row. `presentsScopePicker` chooses whether the probe attaches the system scope picker; the
    /// grid always receives the gap request, exactly like the search tab does.
    /// `mountsUnrelatedNavigationBarControl` additionally places one unrelated segmented control
    /// directly in the navigation bar, outside every search bar.
    @MainActor private func measureProbe(
        presentsScopePicker: Bool, gridTopOffset: CGFloat = 0,
        mountsUnrelatedNavigationBarControl: Bool = false
    ) async throws -> ProbeMeasurement {
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }

        let feed = UIKitThumbnailFeed(cache: ThumbnailCache(rootDirectory: cacheDirectory), loader: ChromeProbeLoader())
        let items = (0..<40).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "scope-gap-probe", nodeID: String($0)),
                captureTime: Date(timeIntervalSince1970: TimeInterval($0)),
                mediaType: "image/jpeg")
        }

        let state = SearchScopeProbeState()
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        window.rootViewController = UIHostingController(
            rootView: SearchScopeProbeShell(
                items: items, feed: feed, state: state, presentsScopePicker: presentsScopePicker,
                gridTopOffset: gridTopOffset))
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            descendants(window).compactMap { $0 as? UIKitTimelineGridHostView }.forEach { $0.setActive(false) }
            hosted.close()
        }

        // Writing to the text binding alone leaves a hidden picker in the hierarchy. Enter text in
        // the focused native field so that the system presents the real scopes.
        try await waitUntil("the search field to mount") {
            descendants(window).contains { $0 is UISearchTextField }
        }
        state.presented = true
        func focusedField() -> UISearchTextField? {
            descendants(window).compactMap { $0 as? UISearchTextField }.first { $0.isFirstResponder }
        }
        try await waitUntil("the native search field to take focus") { focusedField() != nil }
        let field = try XCTUnwrap(focusedField())
        field.insertText("Fix")
        try await waitUntil("the text to reach the search field and the model") {
            field.text == "Fix" && state.text == "Fix"
        }
        window.layoutIfNeeded()
        let grids = descendants(window).compactMap { $0 as? UIKitTimelineGridHostView }
        XCTAssertEqual(grids.count, 1, "Exactly one grid must be mounted")
        let grid = try XCTUnwrap(grids.first)

        var unrelatedControl: UISegmentedControl?
        if mountsUnrelatedNavigationBarControl {
            unrelatedControl = try mountUnrelatedNavigationBarControl(in: window, field: field)
        }

        // The navigation bar can move as the field gets focus. Read both edges in the same pass.
        // Never wait for the expected gap. Two equal measurements can expose a stable wrong gap.
        grid.scrollToTop()
        var last: ProbeMeasurement?
        try await waitUntil("the picker and the first row to settle") {
            window.layoutIfNeeded()
            // The bar can still change its height here. Place the control against the safe-area top of
            // this pass, and measure only a pass in which it ends the set distance above that edge.
            if let control = unrelatedControl { self.placeUnrelatedControl(control, in: window, grid: grid) }
            guard let plan = grid.accessibilityFramePlan(),
                let top = plan.visibleSlots.map(\.slotRect.minY).min(),
                abs(grid.scrollView.contentOffset.y + grid.safeAreaInsets.top) < 0.5,
                unrelatedControl.map({ self.distanceAboveSafeArea(of: $0, in: grid) }).map({
                    abs($0 - Self.unrelatedControlDistanceAboveSafeArea) < 0.5
                }) ?? true
            else {
                last = nil
                return false
            }
            let picker = self.visiblePicker(in: window, field: field)
            guard (picker != nil) == presentsScopePicker else {
                last = nil
                return false
            }
            let reference = picker ?? field
            let current = ProbeMeasurement(
                referenceBottom: reference.convert(reference.bounds, to: window).maxY,
                firstRowTop: grid.convert(CGPoint(x: 0, y: top - grid.scrollView.contentOffset.y), to: window).y,
                prePickerAnchor: grid.convert(CGPoint(x: 0, y: grid.safeAreaInsets.top), to: window).y)
            defer { last = current }
            return last == current
        }
        let measurement = try XCTUnwrap(last)
        if let control = unrelatedControl {
            let frame = control.convert(control.bounds, to: grid)
            XCTAssertEqual(frame.width, 180, accuracy: 0.5, "The control must be 180 points wide")
            XCTAssertEqual(frame.height, 25, accuracy: 0.5, "The control must be 25 points tall")
        }
        let referenceBottom = measurement.referenceBottom
        let firstRowTopInWindow = measurement.firstRowTop
        let prePickerAnchor = measurement.prePickerAnchor
        let expectedGap = SquareTileGridEngine.standardOuterMargin
        let actualGap = firstRowTopInWindow - referenceBottom
        print(
            "issue944 referenceBottom=\(referenceBottom) firstRowTop=\(firstRowTopInWindow) actualGap=\(actualGap) "
                + "prePickerAnchor=\(prePickerAnchor) expectedGap=\(expectedGap)")
        let attachment = XCTAttachment(
            string: "issue944 gap \(actualGap) below \(referenceBottom), anchor \(prePickerAnchor)")
        attachment.lifetime = .keepAlways
        add(attachment)
        return measurement
    }

    /// How far the unrelated control ends above the safe-area top of the grid: close enough that a detector
    /// without search bar provenance adds clearance for it, and above the edge, where it does not count.
    private static let unrelatedControlDistanceAboveSafeArea: CGFloat = 5

    /// Mounts one unrelated segmented control directly in the navigation bar of the probe window: a
    /// 180 by 25 point control with no search bar anywhere in its ancestry. It models the segmented
    /// control of a feature that has nothing to do with Smart Search, while the native text entry keeps
    /// the normal gap request on the grid. `placeUnrelatedControl` positions it.
    @MainActor private func mountUnrelatedNavigationBarControl(
        in window: UIWindow, field: UISearchTextField
    ) throws -> UISegmentedControl {
        let bars = descendants(window).compactMap { $0 as? UINavigationBar }
        XCTAssertEqual(bars.count, 1, "Exactly one navigation bar must be mounted")
        let bar = try XCTUnwrap(bars.first)
        let control = UISegmentedControl(items: ["One", "Two"])
        control.translatesAutoresizingMaskIntoConstraints = true
        control.autoresizingMask = []
        bar.addSubview(control)
        XCTAssertEqual(control.superview, bar, "The control must sit directly in the navigation bar")
        var ancestor: UIView? = control.superview
        var inSearchBar = false
        while let view = ancestor {
            if view is UISearchBar { inSearchBar = true }
            ancestor = view.superview
        }
        XCTAssertFalse(inSearchBar, "The control must have no search bar in its ancestry")
        let unrelatedControls = descendants(window).compactMap { $0 as? UISegmentedControl }
            .filter { candidate in
                var view: UIView? = candidate
                var inside = false
                while let current = view {
                    if current is UISearchBar { inside = true }
                    view = current.superview
                }
                return !inside
            }
        XCTAssertEqual(unrelatedControls.count, 1, "Exactly one unrelated segmented control must exist")
        XCTAssertNil(
            visiblePicker(in: window, field: field), "No real Smart Search scope picker may be visible")
        return control
    }

    /// Puts the control `unrelatedControlDistanceAboveSafeArea` points above the safe-area top that the grid
    /// has right now, then lays the grid out with it. The bar can change its height while the search field
    /// activates, for example when an expanded large title collapses: a control that was placed once against
    /// the expanded bar ends up below the settled safe-area top, where the detector counts it by design.
    /// Placing it again on every pass keeps the fixture independent of the state of the bar.
    @MainActor private func placeUnrelatedControl(
        _ control: UISegmentedControl, in window: UIWindow, grid: UIKitTimelineGridHostView
    ) {
        guard let bar = control.superview else { return }
        let top = grid.safeAreaInsets.top - Self.unrelatedControlDistanceAboveSafeArea - 25
        control.frame = grid.convert(CGRect(x: 24, y: top, width: 180, height: 25), to: bar)
        // The control must reach the detector: lay the grid out again with it in the bar.
        grid.setNeedsLayout()
        window.layoutIfNeeded()
    }

    /// The distance between the bottom of the control and the safe-area top of the grid, in grid points.
    @MainActor private func distanceAboveSafeArea(
        of control: UISegmentedControl, in grid: UIKitTimelineGridHostView
    ) -> CGFloat {
        grid.safeAreaInsets.top - control.convert(control.bounds, to: grid).maxY
    }

    /// The scope control can have its final height while a collapsed parent still clips it completely.
    @MainActor private func visiblePicker(in window: UIWindow, field: UISearchTextField) -> UISegmentedControl? {
        let bars = descendants(window).compactMap { $0 as? UISearchBar }
        guard let bar = bars.first(where: { $0.searchTextField === field }) else { return nil }
        return descendants(bar).compactMap { $0 as? UISegmentedControl }.first { picker in
            guard picker.bounds.height > 8, picker.bounds.width > picker.bounds.height else { return false }
            var ancestor: UIView? = picker
            while let view = ancestor {
                guard !view.isHidden, view.alpha > 0 else { return false }
                if view.clipsToBounds,
                    !view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(picker.convert(picker.bounds, to: view))
                {
                    return false
                }
                ancestor = view.superview
            }
            return true
        }
    }

    /// Polls `condition` until it holds, so a fast machine returns immediately and a slow one still
    /// gets the full ceiling instead of a fixed sleep (issue #1012's wait-helper pattern).
    @MainActor private func waitUntil(
        _ what: String, _ condition: @MainActor () -> Bool
    ) async throws {
        let held = try await pollUntil(every: .milliseconds(50)) { condition() }
        if held { return }
        XCTFail("timed out after \(hostedWaitLimit): \(what)")
        throw MobileFixtureError.unavailable
    }
}

@MainActor @Observable final class SearchScopeProbeState {
    var text = ""
    var presented = false
    var scope = MLSearchScope.all
}

struct SearchScopeProbeShell: View {
    let items: [PhotoItem]
    let feed: UIKitThumbnailFeed
    let state: SearchScopeProbeState
    /// False models a search placement whose scope picker never renders above the grid, for example
    /// the system's bottom search placement. The grid still receives the gap request.
    var presentsScopePicker = true
    /// Moves the grid this far below the window's top, as a container above the grid would.
    var gridTopOffset: CGFloat = 0

    var body: some View {
        NavigationStack {
            if presentsScopePicker {
                searchableGrid
                    .searchScopes(Bindable(state).scope, activation: .onTextEntry) {
                        Text("Alle").tag(MLSearchScope.all)
                        Text("Text").tag(MLSearchScope.text)
                    }
            } else {
                searchableGrid
            }
        }
    }

    private var searchableGrid: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: gridTopOffset)
            UIKitTimelineGrid(
                items: items,
                thumbnailFeed: feed,
                level: 0,
                fillOrder: .topLeading,
                selectionMode: false,
                isActive: !state.text.isEmpty,
                scopeBarGap: state.text.isEmpty ? 0 : SquareTileGridEngine.standardOuterMargin
            )
        }
        .ignoresSafeArea()
        .navigationTitle("Suche")
        .searchable(
            text: Bindable(state).text,
            isPresented: Bindable(state).presented,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: Text("Suche")
        )
    }
}
