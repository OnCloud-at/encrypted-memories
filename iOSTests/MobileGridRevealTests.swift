import GridCore
import MediaByteCache
import MediaCacheUIKitAdapter
import MediaFeedCore
import PhotosCore
import SwiftUI
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile
@testable import TimelineUIKitFeature

/// "Show in Library" reveals a photo by its stable identity. The probe hosts the production grid below the native bars
/// and asks the grid proxy to centre photos, as the On This Day area does.
final class MobileGridRevealTests: XCTestCase {
    @MainActor func testScrollToItemCentresThePhotoBetweenTheBars() async throws {
        try await withRevealProbe { grid, proxy, items in
            let target = items[1_200].uid
            proxy.scrollToItem?(target)
            grid.layoutIfNeeded()

            let window = try XCTUnwrap(grid.window)
            let frame = try XCTUnwrap(proxy.windowFrameForItem?(target), "the revealed photo is visible")
            let gridFrame = grid.convert(grid.bounds, to: window)
            let visibleTop = gridFrame.minY + grid.safeAreaInsets.top
            let visibleBottom = gridFrame.maxY - grid.scrollView.contentInset.bottom
            XCTAssertEqual(frame.midY, (visibleTop + visibleBottom) / 2, accuracy: 1)
        }
    }

    @MainActor func testScrollToItemClampsAtTheOldestEdge() async throws {
        try await withRevealProbe { grid, proxy, items in
            proxy.scrollToItem?(items[0].uid)
            grid.layoutIfNeeded()

            XCTAssertEqual(grid.scrollView.contentOffset.y, -grid.safeAreaInsets.top, accuracy: 0.5)
            XCTAssertNotNil(proxy.windowFrameForItem?(items[0].uid))
        }
    }

    @MainActor func testAnUnknownPhotoLeavesThePlaceUntouched() async throws {
        try await withRevealProbe { grid, proxy, items in
            proxy.scrollToItem?(items[1_500].uid)
            grid.layoutIfNeeded()
            let before = grid.scrollView.contentOffset.y

            proxy.scrollToItem?(PhotoUID(volumeID: "reveal-probe", nodeID: "gone"))
            grid.layoutIfNeeded()
            XCTAssertEqual(proxy.containsItem?(items[1_500].uid), true)
            XCTAssertEqual(proxy.containsItem?(PhotoUID(volumeID: "reveal-probe", nodeID: "gone")), false)

            XCTAssertEqual(grid.scrollView.contentOffset.y, before, accuracy: 0.5)
            XCTAssertNil(proxy.windowFrameForItem?(PhotoUID(volumeID: "reveal-probe", nodeID: "gone")))
        }
    }

    /// The open On This Day area takes real space: the rows move down by its height and keep their order, and closing
    /// the area returns them to the same place.
    @MainActor func testATopAreaMovesTheRowsDownAndClosingRestoresThePlace() async throws {
        try await withRevealProbe { grid, proxy, items in
            let target = items[1_500].uid
            proxy.scrollToItem?(target)
            grid.layoutIfNeeded()
            let offset = grid.scrollView.contentOffset.y
            let before = try XCTUnwrap(proxy.windowFrameForItem?(target))

            grid.setTopAccessoryHeight(120, animationDuration: 0)
            grid.layoutIfNeeded()
            let opened = try XCTUnwrap(proxy.windowFrameForItem?(target))
            XCTAssertEqual(opened.minY - before.minY, 120, accuracy: 0.5)
            XCTAssertEqual(opened.size, before.size)
            XCTAssertEqual(grid.scrollView.contentOffset.y, offset, accuracy: 0.5)

            grid.setTopAccessoryHeight(0, animationDuration: 0)
            grid.layoutIfNeeded()
            let closed = try XCTUnwrap(proxy.windowFrameForItem?(target))
            XCTAssertEqual(closed, before)
            XCTAssertEqual(grid.scrollView.contentOffset.y, offset, accuracy: 0.5)
        }
    }

    @MainActor func testAnAnimatedTopAreaReachesItsHeightOnTheRenderLoop() async throws {
        try await withRevealProbe { grid, proxy, items in
            let target = items[1_500].uid
            proxy.scrollToItem?(target)
            grid.layoutIfNeeded()
            let before = try XCTUnwrap(proxy.windowFrameForItem?(target))

            grid.setTopAccessoryHeight(90, animationDuration: 0.2)

            // The render loop moves the rows; the wait ends as soon as they arrive, at most after five seconds.
            let arrived = try await pollUntil(timeout: .seconds(5)) {
                guard let frame = proxy.windowFrameForItem?(target) else { return false }
                return abs(frame.minY - before.minY - 90) < 0.5
            }
            XCTAssertTrue(arrived, "the rows did not reach the area's height")
        }
    }

    /// "Show in Library" jumps while the area closes. The jump settles the closing move first, so the photo ends in
    /// the centre and does not drift with the remaining motion.
    @MainActor func testAJumpDuringTheClosingMoveLandsInTheCentre() async throws {
        try await withRevealProbe { grid, proxy, items in
            grid.setTopAccessoryHeight(140, animationDuration: 0)
            grid.layoutIfNeeded()
            grid.setTopAccessoryHeight(0, animationDuration: 0.38)
            let target = items[900].uid
            proxy.scrollToItem?(target)
            // The jump settled the closing move at once. Watch the render loop for half a second: a photo that drifts
            // with the remaining motion ends the watch early and fails.
            grid.layoutIfNeeded()
            let settled = proxy.windowFrameForItem?(target)
            _ = try await pollUntil(timeout: .milliseconds(500)) { proxy.windowFrameForItem?(target) != settled }
            XCTAssertEqual(proxy.windowFrameForItem?(target), settled, "the photo drifted after the jump")

            let window = try XCTUnwrap(grid.window)
            let frame = try XCTUnwrap(proxy.windowFrameForItem?(target))
            let gridFrame = grid.convert(grid.bounds, to: window)
            let visibleTop = gridFrame.minY + grid.safeAreaInsets.top
            let visibleBottom = gridFrame.maxY - grid.scrollView.contentInset.bottom
            XCTAssertEqual(frame.midY, (visibleTop + visibleBottom) / 2, accuracy: 1)
        }
    }

    /// Hosts the production grid with 3,000 photos in the library's tab and navigation chrome.
    @MainActor private func withRevealProbe(
        _ body: (UIKitTimelineGridHostView, GridProxy<PhotoUID>, [PhotoItem]) async throws -> Void
    ) async throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let feed = UIKitThumbnailFeed(
            cache: ThumbnailCache(rootDirectory: cacheDirectory), loader: ChromeProbeLoader())
        let items = (0..<3_000).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "reveal-probe", nodeID: "\($0)"),
                captureTime: Date(timeIntervalSince1970: TimeInterval($0)), mediaType: "image/jpeg")
        }
        let proxy = GridProxy<PhotoUID>()
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        window.rootViewController = UIHostingController(
            rootView: RevealProbeShell(items: items, feed: feed, proxy: proxy))
        window.makeKeyAndVisible()
        defer {
            descendants(window).compactMap { $0 as? UIKitTimelineGridHostView }.forEach { $0.setActive(false) }
            hosted.close()
        }
        // The grid is ready once it holds the photos and has laid out below the bars.
        let ready = try await pollUntil(timeout: .seconds(10)) {
            guard let grid = descendants(window).compactMap({ $0 as? UIKitTimelineGridHostView }).first else {
                return false
            }
            return grid.itemUIDs.count == items.count && grid.bounds.height > 0 && grid.safeAreaInsets.top > 0
        }
        XCTAssertTrue(ready, "the probe grid did not lay out")
        let grid = try XCTUnwrap(descendants(window).compactMap { $0 as? UIKitTimelineGridHostView }.first)
        try await body(grid, proxy, items)
    }
}

private struct RevealProbeShell: View {
    let items: [PhotoItem]
    let feed: UIKitThumbnailFeed
    let proxy: GridProxy<PhotoUID>

    var body: some View {
        TabView {
            Tab("Mediathek", systemImage: "photo.on.rectangle") {
                NavigationStack {
                    UIKitTimelineGrid(items: items, thumbnailFeed: feed, proxy: proxy)
                        .ignoresSafeArea(.container, edges: [.top, .horizontal, .bottom])
                        .mobileNavigationTitle("Mediathek")
                }
            }
            Tab("Sammlungen", systemImage: "rectangle.stack") { Text("Sammlungen") }
        }
    }
}
