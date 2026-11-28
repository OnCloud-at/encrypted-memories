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
            try await Task.sleep(for: .milliseconds(300))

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
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertEqual(grid.scrollView.contentOffset.y, -grid.safeAreaInsets.top, accuracy: 0.5)
            XCTAssertNotNil(proxy.windowFrameForItem?(items[0].uid))
        }
    }

    @MainActor func testAnUnknownPhotoLeavesThePlaceUntouched() async throws {
        try await withRevealProbe { grid, proxy, items in
            proxy.scrollToItem?(items[1_500].uid)
            try await Task.sleep(for: .milliseconds(300))
            let before = grid.scrollView.contentOffset.y

            proxy.scrollToItem?(PhotoUID(volumeID: "reveal-probe", nodeID: "gone"))
            try await Task.sleep(for: .milliseconds(300))

            XCTAssertEqual(grid.scrollView.contentOffset.y, before, accuracy: 0.5)
            XCTAssertNil(proxy.windowFrameForItem?(PhotoUID(volumeID: "reveal-probe", nodeID: "gone")))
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
        try await Task.sleep(for: .seconds(1))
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
