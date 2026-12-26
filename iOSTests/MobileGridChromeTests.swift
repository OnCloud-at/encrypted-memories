import DesignSystemCore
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

/// Exercise the production grid and chrome policies in a populated native navigation/tab hierarchy.
/// Attachments support OS visual comparison; they are not pixel-equality or physical-device acceptance.
final class MobileGridChromeTests: XCTestCase {
    @MainActor func testGridNewestRowReservesSpaceOnlyForAHorizontalBottomBar() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let feed = UIKitThumbnailFeed(cache: ThumbnailCache(rootDirectory: cacheDirectory), loader: ChromeProbeLoader())
        let items = (0..<120).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "bottom-bar-probe", nodeID: String($0)),
                captureTime: Date(timeIntervalSince1970: TimeInterval($0)), mediaType: "image/jpeg")
        }
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        let controller = UIViewController()
        controller.additionalSafeAreaInsets.bottom = 72
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let grid = UIKitTimelineGridHostView(frame: controller.view.bounds)
        grid.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view.addSubview(grid)
        defer {
            grid.setActive(false)
            hosted.close()
        }
        grid.configure(items: items, contentRevision: 1, thumbnailFeed: feed)
        let appearances: [(UIUserInterfaceStyle, UIAccessibilityContrast)] = [
            (.light, .normal), (.dark, .normal), (.light, .high),
        ]
        for (style, contrast) in appearances {
            window.overrideUserInterfaceStyle = style
            window.traitOverrides.accessibilityContrast = contrast
            window.layoutIfNeeded()
            let traits = grid.traitCollection
            XCTAssertEqual(traits.userInterfaceStyle, style)
            XCTAssertEqual(traits.accessibilityContrast, contrast)
            let expected = UIColor.systemBackground.resolvedColor(with: traits)
            XCTAssertEqual(grid.backgroundColor?.resolvedColor(with: traits), expected)
            XCTAssertEqual(grid.metalView.backgroundColor?.resolvedColor(with: traits), expected)
        }
        let bounds = controller.view.bounds
        let cases: [(String, CGRect?, Bool)] = [
            ("none", nil, false),
            ("vertical", CGRect(x: bounds.maxX - 72, y: bounds.minY, width: 72, height: bounds.height), false),
            ("bottom", CGRect(x: bounds.minX, y: bounds.maxY - 72, width: bounds.width, height: 72), true),
        ]
        for (name, frame, hasBottomBar) in cases {
            let bar: UITabBar?
            if let frame {
                let candidate = UITabBar(frame: frame)
                candidate.items = [UITabBarItem(title: "Library", image: nil, tag: 0)]
                controller.view.addSubview(candidate)
                bar = candidate
            } else {
                bar = nil
            }
            window.layoutIfNeeded()
            grid.setNeedsLayout()
            grid.layoutIfNeeded()
            grid.scrollToLatest(animated: false)
            try await Task.sleep(for: .milliseconds(350))
            let safeBottom = grid.safeAreaInsets.bottom
            let safeTop = grid.safeAreaInsets.top
            XCTAssertGreaterThan(safeBottom, 0, "\(name): test requires a nonzero system safe area")
            XCTAssertEqual(controller.additionalSafeAreaInsets.bottom, 72)
            let plan = try XCTUnwrap(grid.accessibilityFramePlan(), "\(name): grid plan")
            let last = try XCTUnwrap(plan.visibleSlots.first { $0.index == items.count - 1 }, "\(name): newest tile")
            XCTAssertGreaterThan(plan.contentSize.height, grid.bounds.height, "\(name): content must overflow")
            let rowGap = grid.bounds.height - (last.slotRect.maxY - grid.scrollView.contentOffset.y)
            let layoutGap = plan.gap
            let expectedInset = hasBottomBar ? safeBottom : 0
            let expectedRowGap = expectedInset + layoutGap
            let evidence =
                "\(name): safeTop=\(safeTop) safeBottom=\(safeBottom) inset=\(grid.scrollView.contentInset.bottom) expectedInset=\(expectedInset) layoutGap=\(layoutGap) rowGap=\(rowGap) expectedRowGap=\(expectedRowGap) bar=\(String(describing: frame))"
            print("issue921 " + evidence)
            let attachment = XCTAttachment(string: evidence)
            attachment.name = "issue921-" + name
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertEqual(plan.contentSize.height - last.slotRect.maxY, layoutGap, accuracy: 0.5, evidence)
            XCTAssertEqual(grid.scrollView.contentInset.bottom, expectedInset, accuracy: 0.5, evidence)
            XCTAssertEqual(rowGap, expectedRowGap, accuracy: 1, evidence)
            XCTAssertEqual(grid.scrollView.contentInset.top, safeTop, accuracy: 0.5, evidence)
            bar?.removeFromSuperview()
        }
    }

    @MainActor func testSelectionChromePreservesGridAndFloatingNavigation() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }
        let cache = ThumbnailCache(rootDirectory: cacheDirectory)
        let feed = UIKitThumbnailFeed(cache: cache, loader: ChromeProbeLoader())
        let items = (0..<90).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "chrome-probe", nodeID: "\($0)"), captureTime: Date(), mediaType: "image/jpeg")
        }
        for (index, item) in items.enumerated() {
            let bitmap = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 240)).image { context in
                UIColor(hue: CGFloat(index % 8) / 8, saturation: 0.55, brightness: 0.75, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 240, height: 240))
                for stripe in 0..<12 {
                    UIColor.white.withAlphaComponent(stripe.isMultiple(of: 2) ? 0.5 : 0.05).setFill()
                    context.fill(CGRect(x: 0, y: stripe * 20, width: 240, height: 10))
                }
            }
            await cache.store(try XCTUnwrap(bitmap.jpegData(compressionQuality: 1)), for: item.uid)
        }
        _ = await feed.warmDecoded(items.map(\.uid))
        let state = ChromeProbeState()
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIHostingController(
            rootView: ChromeProbeShell(items: items, feed: feed, state: state))
        window.makeKeyAndVisible()
        defer {
            descendants(window).compactMap { $0 as? UIKitTimelineGridHostView }.forEach { $0.setActive(false) }
            hosted.close()
        }
        var originalGrid: UIKitTimelineGridHostView?
        var initialHorizontalSafeBottom: CGFloat?
        for (step, isSelecting) in [false, false, false, true, false].enumerated() {
            state.isSelecting = isSelecting
            state.showsLoadingCover = step == 0
            state.showsActivity = step < 2
            try await Task.sleep(for: .seconds(2))
            let grids = descendants(window).compactMap { $0 as? UIKitTimelineGridHostView }
            XCTAssertEqual(grids.count, 1)
            let grid = try XCTUnwrap(grids.first)
            if let originalGrid {
                XCTAssertTrue(grid === originalGrid, "Selection must not remount the photo grid")
            } else {
                originalGrid = grid
                grid.scrollView.setContentOffset(CGPoint(x: 0, y: 350), animated: false)
            }
            XCTAssertEqual(grid.scrollView.topEdgeEffect.style, .soft)
            try await Task.sleep(for: .seconds(1))
            let tabBars = descendants(window).compactMap { $0 as? UITabBar }
            print(
                "issue921 selection step=\(step) safeBottom=\(grid.safeAreaInsets.bottom) inset=\(grid.scrollView.contentInset.bottom)"
            )
            // iPhone keeps a UITabBar; iPadOS renders its top tab bar with a system container view.
            if UIDevice.current.userInterfaceIdiom == .phone {
                let tabBar = try XCTUnwrap(tabBars.first)
                XCTAssertEqual(tabBar.isHidden, isSelecting, "Selection actions and root tabs must alternate")
            }
            XCTAssertTrue(state.readVerticalBarEdge, "The fixture must record the shared bar decision")
            let expectsVerticalBar = state.verticalBarEdge != nil
            if !isSelecting {
                let horizontalBar = tabBars.first(where: {
                    let frame = $0.convert($0.bounds, to: window)
                    return !$0.isHidden && frame.width > frame.height
                })
                let verticalBar = tabBars.first(where: {
                    let frame = $0.convert($0.bounds, to: window)
                    return !$0.isHidden && frame.height > frame.width
                })
                // The fixture derives the expected bar kind from the same environment value that the
                // app chrome reads (`verticalBarEdge`); skipping the checks below would let them pass
                // without checking anything.
                if UIDevice.current.userInterfaceIdiom == .phone {
                    if expectsVerticalBar {
                        XCTAssertNotNil(verticalBar, "The phone fixture must show a vertical side bar")
                    } else {
                        XCTAssertNotNil(horizontalBar, "The phone fixture must show a horizontal bottom bar")
                    }
                }
                if expectsVerticalBar {
                    XCTAssertEqual(
                        grid.scrollView.contentInset.bottom, 0, accuracy: 0.5,
                        "A vertical side bar must not reserve the host's bottom inset")
                } else if let tabBar = horizontalBar {
                    let safeBottom = grid.safeAreaInsets.bottom
                    if step == 0 { initialHorizontalSafeBottom = safeBottom }
                    let viewport = grid.convert(grid.bounds, to: window)
                    let barFrame = tabBar.convert(tabBar.bounds, to: window)
                    let bottomRegion = CGRect(
                        x: viewport.minX, y: viewport.maxY - safeBottom,
                        width: viewport.width, height: safeBottom)
                    print(
                        "issue921 native-phone step=\(step) safeBottom=\(safeBottom) inset=\(grid.scrollView.contentInset.bottom) viewport=\(viewport) bar=\(barFrame)"
                    )
                    XCTAssertGreaterThan(safeBottom, 0, "Native bottom bar must produce a nonzero safe area")
                    XCTAssertGreaterThan(barFrame.width, barFrame.height, "Native tab bar must be horizontal")
                    XCTAssertTrue(
                        barFrame.intersects(bottomRegion), "Native tab bar must occupy the bottom safe area")
                    XCTAssertEqual(
                        grid.scrollView.contentInset.bottom, safeBottom, accuracy: 0.5,
                        "Native bottom tab bar must retain the host's bottom inset")
                }
            }
            if isSelecting, let initialHorizontalSafeBottom {
                XCTAssertNotEqual(
                    grid.safeAreaInsets.bottom, initialHorizontalSafeBottom, "Selection must change the safe area")
                XCTAssertEqual(
                    grid.scrollView.contentInset.bottom, 0, accuracy: 0.5, "Hidden tab bar must release the inset")
            }
            let navigationBar = try XCTUnwrap(descendants(window).compactMap { $0 as? UINavigationBar }.first)
            XCTAssertFalse(navigationBar.isHidden)
            let name = "chrome-iOS-\(UIDevice.current.systemVersion)-step-\(step)-selecting-\(isSelecting)"
            let shot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: shot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            if let directory = ProcessInfo.processInfo.environment["ENCRYPTED_MEMORIES_UI_SNAPSHOT_DIR"],
                let data = shot.pngData()
            {
                let url = URL(fileURLWithPath: directory, isDirectory: true)
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try? data.write(to: url.appendingPathComponent("\(name).png"))
            }
        }
    }
}

@MainActor @Observable final class ChromeProbeState {
    let selection = MobileGridSelectionController()
    var showsLoadingCover = true
    var showsActivity = true
    /// The bar decision that the app chrome reads; the fixture records it for the test assertions.
    var verticalBarEdge: HorizontalEdge?
    var readVerticalBarEdge = false
    var isSelecting: Bool {
        get { selection.isSelecting }
        set {
            selection.isSelecting = newValue
            if !newValue { selection.selected.removeAll() }
        }
    }
}

struct ChromeProbeShell: View {
    @Namespace private var activityTransition
    let items: [PhotoItem]
    let feed: UIKitThumbnailFeed
    let state: ChromeProbeState
    @Environment(\.verticalBarEdge) private var verticalBarEdge

    var body: some View {
        TabView {
            Tab("Mediathek", systemImage: "photo.on.rectangle") {
                NavigationStack {
                    UIKitTimelineGrid(
                        items: items, thumbnailFeed: feed, level: 0, fillOrder: .topLeading,
                        selectionMode: state.isSelecting
                    )
                    .ignoresSafeArea()
                    .overlay(alignment: .top) { TopFrostBar(height: 106) }
                    .mobileNavigationTitle("Mediathek")
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                            } label: {
                                Image(systemName: "person.crop.circle")
                            }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                            } label: {
                                Image(systemName: "line.3.horizontal.decrease")
                            }
                        }
                        ToolbarSpacer(.fixed, placement: .topBarTrailing)
                        ToolbarItem(placement: .topBarTrailing) { Button("Auswählen") {} }
                        MobileSelectionToolbarItems(
                            selection: state.selection,
                            canAddToAlbum: true,
                            showAlbumPicker: .constant(false),
                            onShare: {},
                            onTrash: {},
                            albumPicker: { _ in EmptyView() }
                        )
                    }
                    .mobileSelectionBars(isSelecting: state.isSelecting)
                }
                .overlay {
                    LibraryActivityBannerOverlay(
                        isPresented: state.showsActivity,
                        message: "Mediathek wird geladen …",
                        bottomPadding: state.isSelecting ? 84 : 20
                    )
                }
            }
            Tab("Sammlungen", systemImage: "rectangle.stack") { Text("Sammlungen") }
            Tab("Karte", systemImage: "map") { Text("Karte") }
            Tab(role: .search) { NavigationStack { Text("Suche").searchable(text: .constant("")) } }
        }
        .tabViewSearchActivation(.searchTabSelection)
        .tabViewStyle(.sidebarAdaptable)
        .mobileTabBarBackgroundPolicy()
        .tint(.purple)
        .overlay {
            MobileLibraryLoadingView(
                isPresented: state.showsLoadingCover,
                activityMessage: "Mediathek wird geladen …",
                activityState: .working
            )
        }
        .libraryActivityTransition(namespace: activityTransition, loadingCoverPresented: state.showsLoadingCover)
        .onAppear {
            state.verticalBarEdge = verticalBarEdge
            state.readVerticalBarEdge = true
        }
    }
}

struct ChromeProbeLoader: ThumbnailBatchLoader {
    func loadThumbnails(
        for uids: [PhotoUID], onLoaded: @Sendable @escaping (PhotoUID, Data) -> Void
    ) async -> ThumbnailBatchLoadResult { .delivered }
}
