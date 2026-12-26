import AlbumCore
import AlbumsFeature
import PhotosCore
import SwiftUI
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile

/// Measures the native picker in a resized test window; this does not simulate Split View or a fold.
final class MobileAlbumNarrowWindowTests: XCTestCase {
    /// Only a compact width with a regular height shows a sheet across the whole width.
    func testOnlyAPortraitPhoneSheetGoesWithoutTheBoundedSize() {
        XCTAssertTrue(AlbumPresentationTraits.usesRegularSizing(horizontal: .regular, vertical: .regular))
        XCTAssertTrue(AlbumPresentationTraits.usesRegularSizing(horizontal: .regular, vertical: .compact))
        XCTAssertTrue(AlbumPresentationTraits.usesRegularSizing(horizontal: .compact, vertical: .compact))
        XCTAssertFalse(AlbumPresentationTraits.usesRegularSizing(horizontal: .compact, vertical: .regular))
        XCTAssertFalse(AlbumPresentationTraits.usesRegularSizing(horizontal: nil, vertical: .regular))
    }

    /// iPhone landscape windows: a large iPhone has a regular width and keeps the popover, a smaller one has a compact
    /// width and adapts it to a sheet. Both keep a usable width; without the bound the picker shrank to 68 pt.
    @MainActor func testLandscapeWindowsKeepTheAlbumPickerUsable() async throws {
        let cases: [(CGSize, UIUserInterfaceSizeClass)] = [
            (CGSize(width: 956, height: 440), .regular),
            (CGSize(width: 874, height: 402), .compact),
        ]
        for (size, horizontal) in cases {
            let (window, picker) = try await presentPicker(in: size, horizontal: horizontal, vertical: .compact)
            print("[Album landscape window] window=\(window) horizontal=\(horizontal.rawValue) presented=\(picker)")
            XCTAssertGreaterThanOrEqual(picker.width, 300, "The picker must keep a usable width in \(size)")
            XCTAssertGreaterThanOrEqual(picker.minY, window.minY - 1)
            XCTAssertLessThanOrEqual(picker.maxY, window.maxY + 1, "The picker must fit the height of \(size)")
        }
    }

    /// Presents the album picker from the viewer's Add to Album button in a test window with the given size and
    /// size classes, and returns the window bounds and the presented frame. The window is removed again.
    @MainActor private func presentPicker(
        in size: CGSize, horizontal: UIUserInterfaceSizeClass, vertical: UIUserInterfaceSizeClass
    ) async throws -> (window: CGRect, picker: CGRect) {
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let albums = MobileFixtureAlbums()
        let repository = AlbumsRepository(
            catalogBackend: albums, writeBackend: albums, capabilities: MobileFixtureAlbums.capabilities)
        let coordinator = AlbumActionCoordinator(repository: repository)
        let photo = PhotoUID(volumeID: "fixture", nodeID: "landscape-window")
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        window.frame = CGRect(origin: .zero, size: size)
        window.traitOverrides.horizontalSizeClass = horizontal
        window.traitOverrides.verticalSizeClass = vertical
        let root = UIHostingController(
            rootView: AlbumAddButton(
                coordinator: coordinator, photoUIDs: [photo], request: .constant(AlbumAddRequest([photo]))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        root.traitOverrides.horizontalSizeClass = horizontal
        root.traitOverrides.verticalSizeClass = vertical
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        await fulfillment(
            of: [
                XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "presentedViewController != nil"), object: root)
            ], timeout: hostedWaitLimitSeconds)
        let presented = try XCTUnwrap(root.presentedViewController, "The album picker must open")
        // The fitted size settles after the presentation transition. Measure once it has ended and two layout passes
        // report the same frame.
        var frame = CGRect.null
        let settled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated {
                    guard !presented.isBeingPresented, presented.transitionCoordinator == nil else { return false }
                    presented.view.layoutIfNeeded()
                    let current = presented.view.convert(presented.view.bounds, to: window)
                    defer { frame = current }
                    return current == frame
                }
            }, object: nil)
        // test-rule-exception: UIKit state without an injectable clock; hostedWaitLimit only ends a hung wait (#1723)
        await fulfillment(of: [settled], timeout: hostedWaitLimitSeconds)
        return (window.bounds, frame)
    }

    @MainActor func testCompactWindowKeepsAlbumPickerInsideAvailableWidth() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let albums = MobileFixtureAlbums()
        let repository = AlbumsRepository(
            catalogBackend: albums, writeBackend: albums, capabilities: MobileFixtureAlbums.capabilities)
        let coordinator = AlbumActionCoordinator(repository: repository)
        let photo = PhotoUID(volumeID: "fixture", nodeID: "narrow-window")
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        window.frame = CGRect(x: 0, y: 0, width: 320, height: 700)
        window.traitOverrides.horizontalSizeClass = .compact
        window.traitOverrides.verticalSizeClass = .regular
        var picking: AlbumAddRequest? = AlbumAddRequest([photo])
        let request = Binding(get: { picking }, set: { picking = $0 })
        let root = UIHostingController(
            rootView: AlbumAddButton(coordinator: coordinator, photoUIDs: [photo], request: request))
        root.traitOverrides.horizontalSizeClass = .compact
        root.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.presentedViewController?.dismiss(animated: false)
            hosted.close()
        }
        await fulfillment(
            of: [
                XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "presentedViewController != nil"), object: root)
            ],
            timeout: hostedWaitLimitSeconds)
        let presented = try XCTUnwrap(root.presentedViewController, "The album picker must be presented")
        let frame = presented.view.convert(presented.view.bounds, to: window)
        print("[Album narrow window] window=\(window.bounds) presented=\(frame)")
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertGreaterThanOrEqual(frame.minX, window.bounds.minX - 1)
        XCTAssertLessThanOrEqual(frame.maxX, window.bounds.maxX + 1)

        let replacement = PhotoUID(volumeID: "fixture", nodeID: "replacement")
        root.rootView = AlbumAddButton(coordinator: coordinator, photoUIDs: [replacement], request: request)
        let closed = await yieldUntil { picking == nil }
        XCTAssertTrue(closed, "An open album picker must close when its photo changes")
        root.presentedViewController?.dismiss(animated: false)
        window.isHidden = true
        let regularHosted = HostedTestWindow(scene: scene)
        let regularWindow = regularHosted.window
        regularWindow.frame = CGRect(x: 0, y: 0, width: 400, height: 1000)
        regularWindow.traitOverrides.horizontalSizeClass = .regular
        let regularRoot = UIHostingController(
            rootView: AlbumAddButton(
                coordinator: coordinator, photoUIDs: [photo], request: .constant(AlbumAddRequest([photo]))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        regularRoot.traitOverrides.horizontalSizeClass = .regular
        regularWindow.rootViewController = regularRoot
        regularWindow.makeKeyAndVisible()
        defer {
            regularRoot.presentedViewController?.dismiss(animated: false)
            regularHosted.close()
        }
        await fulfillment(
            of: [
                XCTNSPredicateExpectation(
                    predicate: NSPredicate(format: "presentedViewController != nil"), object: regularRoot)
            ], timeout: hostedWaitLimitSeconds)
        let regularPicker = try XCTUnwrap(regularRoot.presentedViewController, "The regular album picker must open")
        let regularFrame = regularPicker.view.convert(regularPicker.view.bounds, to: regularWindow)
        print("[Album narrow window] regular window=\(regularWindow.bounds) presented=\(regularFrame)")
        XCTAssertGreaterThanOrEqual(regularFrame.width, 300, "The regular picker must have usable width")
        XCTAssertGreaterThan(regularFrame.height, 0)
        // Measure from the picker's navigation bar down: on iOS 26 the popover's view also reaches 13 pt up under
        // its arrow, while the bar and the content below it keep their place. This measure is 10 pt shorter than the
        // whole view on iOS 27 (380 instead of 390), so both bounds keep their margins 10 pt lower.
        let bar = try XCTUnwrap(
            descendants(regularPicker.view).compactMap { $0 as? UINavigationBar }.first,
            "The regular picker must show its navigation bar")
        let pickerHeight = regularFrame.maxY - bar.convert(bar.bounds, to: regularWindow).minY
        XCTAssertGreaterThanOrEqual(pickerHeight, 370, "The regular picker must show its content")
        XCTAssertLessThanOrEqual(pickerHeight, 381, "The regular picker must keep its height bounded")
        // The whole view keeps its own bound, so growth above the navigation bar still fails: 390 pt measured on
        // iOS 27, bound 391 pt, plus the 13 pt that the view of iOS 26.5 reaches up under the popover arrow (403 pt).
        let wholeViewHeightBound: CGFloat = 391
        let popoverArrowOvershoot: CGFloat = 13
        XCTAssertLessThanOrEqual(
            regularFrame.height, wholeViewHeightBound + popoverArrowOvershoot,
            "The regular picker view must keep its height bounded")
        XCTAssertGreaterThanOrEqual(regularFrame.minX, regularWindow.bounds.minX - 1)
        XCTAssertLessThanOrEqual(regularFrame.maxX, regularWindow.bounds.maxX + 1)
    }
}
