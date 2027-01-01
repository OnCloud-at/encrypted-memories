import DesignSystemCore
import GridCore
import MediaByteCache
import MediaCacheCore
import MediaCacheUIKitAdapter
import MediaFeedCore
import PhotosCore
import SwiftUI
import TimelineUIKitAdapter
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
        window.traitOverrides.userInterfaceLevel = .elevated
        for style in [UIUserInterfaceStyle.light, .dark, .light] {
            window.overrideUserInterfaceStyle = style
            window.layoutIfNeeded()
            let traits = grid.traitCollection
            XCTAssertEqual(traits.userInterfaceStyle, style)
            XCTAssertEqual(traits.userInterfaceLevel, .elevated)
            let expected = style == .dark ? UIColor.black : UIColor.systemBackground.resolvedColor(with: traits)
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

        grid.configure(
            items: Array(items.prefix(1)), contentRevision: 2, thumbnailFeed: feed, level: 0, fillOrder: .library)
        let fit = try XCTUnwrap(grid.accessibilityFramePlan())
        XCTAssertEqual(fit.visibleSlots.first { $0.index == 0 }?.column, 0)
        XCTAssertEqual(grid.scrollView.verticalOffsetRange.lowerBound, grid.scrollView.verticalOffsetRange.upperBound)
        let anchor = try XCTUnwrap(grid.currentScrollAnchor())

        grid.frame.size.height = fit.contentSize.height - fit.slotSide / 4
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertGreaterThan(
            grid.scrollView.verticalOffsetRange.upperBound, grid.scrollView.verticalOffsetRange.lowerBound)
        let resizedAnchor = try XCTUnwrap(grid.currentScrollAnchor())
        XCTAssertEqual(resizedAnchor.itemID, anchor.itemID)
        XCTAssertEqual(resizedAnchor.topOffset, anchor.topOffset, accuracy: 1)

        // Keep the viewport's bottom aligned with the window so a bar can occupy it without changing the safe area.
        let bottom = try XCTUnwrap(fit.visibleSlots.first { $0.index == 0 }?.slotRect.maxY)
        let height = ceil(bottom + 24)
        grid.frame = CGRect(x: bounds.minX, y: bounds.maxY - height, width: bounds.width, height: height)
        let bar = UITabBar(frame: CGRect(x: 0, y: bounds.maxY - 72, width: bounds.width, height: 72))
        bar.items = [UITabBarItem(title: "Library", image: nil, tag: 0)]
        bar.isHidden = true
        controller.view.addSubview(bar)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let unchangedBounds = grid.bounds
        let unchangedSafeArea = grid.safeAreaInsets
        XCTAssertGreaterThan(unchangedSafeArea.bottom, 24)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.first { $0.index == 0 }?.column, 0)

        let originalSlot = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.first?.viewportRect)
        grid.selectionMode = true
        bar.isHidden = false
        window.layoutIfNeeded()
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertEqual(grid.bounds, unchangedBounds)
        XCTAssertEqual(grid.safeAreaInsets, unchangedSafeArea)
        XCTAssertEqual(grid.scrollView.contentInset.bottom, unchangedSafeArea.bottom, accuracy: 1)
        XCTAssertGreaterThan(fit.columns, 1)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.first?.viewportRect, originalSlot)
        XCTAssertGreaterThan(
            grid.scrollView.verticalOffsetRange.upperBound, grid.scrollView.verticalOffsetRange.lowerBound)

        grid.selectionMode = false
        bar.isHidden = true
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertEqual(grid.bounds, unchangedBounds)
        XCTAssertEqual(grid.safeAreaInsets, unchangedSafeArea)
        XCTAssertEqual(grid.scrollView.contentInset.bottom, 0, accuracy: 1)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.first { $0.index == 0 }?.column, 0)

        // Start with the bar present, then select. Removing its inset must also keep the photo still.
        bar.isHidden = false
        grid.frame.origin.y -= 1
        grid.frame.size.height += 1
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        let withBar = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.first)
        XCTAssertEqual(withBar.column, fit.columns - 1)
        grid.selectionMode = true
        bar.isHidden = true
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.first?.viewportRect, withBar.viewportRect)
        grid.selectionMode = false

        // A fitting grid at offset zero shares both ends. Shortening it must keep the first photo in place.
        bar.isHidden = false
        grid.frame = CGRect(x: bounds.minX, y: bounds.maxY - 600, width: 896, height: 600)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        func loadRows(_ count: Int, startingAt start: Int = 0, selecting: Bool = false, provisional: Bool = false) {
            grid.configure(
                items: Array(items[start..<(start + count)]), contentRevision: UInt64(count), thumbnailFeed: feed,
                level: 0, gridProfile: UIKitTimelineGridProfileAdapter().profile(forBounds: grid.bounds),
                fillOrder: .library, selectionMode: selecting, isProvisionalPresentation: provisional)
        }
        loadRows(8)
        let twoRows = try XCTUnwrap(grid.accessibilityFramePlan())
        XCTAssertEqual(twoRows.columns, 4)
        XCTAssertGreaterThan(grid.scrollView.contentInset.bottom, 0)
        XCTAssertEqual(grid.scrollView.verticalOffsetRange, 0...0)
        let fittedFrame = grid.frame

        grid.frame.origin.y += 250
        grid.frame.size.height = 350
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertGreaterThan(grid.scrollView.verticalOffsetRange.upperBound, 0)
        XCTAssertEqual(grid.scrollView.contentOffset.y, 0, accuracy: 1)
        XCTAssertEqual(grid.currentScrollAnchor()?.itemID, items[0].uid)

        let shortenedFrame = grid.frame
        grid.frame = fittedFrame
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertEqual(grid.scrollView.verticalOffsetRange, 0...0)
        grid.scrollToLatest()
        grid.frame = shortenedFrame
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertEqual(grid.scrollView.contentOffset.y, grid.scrollView.verticalOffsetRange.upperBound, accuracy: 1)
        let newestAfterRetap = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.first { $0.index == 7 })
        XCTAssertLessThanOrEqual(
            newestAfterRetap.viewportRect.maxY, grid.bounds.height - grid.scrollView.contentInset.bottom + 1)

        // Without a bottom bar the safe area adds no inset. A grid at the newest row stays there when it resizes.
        bar.isHidden = true
        grid.frame = CGRect(x: bounds.minX, y: bounds.maxY - 600, width: 896, height: 600)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        loadRows(40)
        grid.scrollToLatest(animated: false)
        XCTAssertEqual(grid.scrollView.contentInset.bottom, 0)
        XCTAssertGreaterThan(grid.safeAreaInsets.bottom, 2)
        let newestOffset = grid.scrollView.contentOffset.y
        XCTAssertEqual(newestOffset, 1_650, accuracy: 1)
        grid.frame.origin.y += 250
        grid.frame.size.height = 350
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertGreaterThan(grid.scrollView.verticalOffsetRange.upperBound, newestOffset)
        XCTAssertEqual(grid.scrollView.contentOffset.y, grid.scrollView.verticalOffsetRange.upperBound, accuracy: 1)
        let newestAfterResize = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.first { $0.index == 39 })
        XCTAssertLessThanOrEqual(newestAfterResize.viewportRect.maxY, grid.bounds.height + 1)

        // The first photo of a row may change on upload. The scroll view stays where it is.
        loadRows(41)
        grid.restoreScrollAnchor(.init(itemID: items[9].uid, topOffset: 0))
        XCTAssertEqual(grid.scrollView.contentOffset.y, 675, accuracy: 1)
        loadRows(42)
        XCTAssertEqual(grid.scrollView.contentOffset.y, 675, accuracy: 1)

        // A fresh library barely overflowing below the navigation bar still opens at the top.
        controller.additionalSafeAreaInsets = UIEdgeInsets(
            top: 80 - window.safeAreaInsets.top, left: 0, bottom: 0, right: 0)
        grid.frame = CGRect(x: 0, y: 0, width: 896, height: 720)
        window.layoutIfNeeded()
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        loadRows(0)
        loadRows(9)
        XCTAssertEqual(grid.scrollView.contentOffset.y, -80, accuracy: 1)
        XCTAssertEqual(grid.currentScrollAnchor()?.itemID, items[0].uid)
        grid.scrollToLatest(animated: false)
        XCTAssertEqual(grid.scrollView.contentOffset.y, 1, accuracy: 0.1)
        XCTAssertTrue(grid.scrollView.verticalOffsetRange.contains(grid.scrollView.contentOffset.y))

        // A late tab bar follows the newest row until a selection swap needs to keep the current photo.
        controller.additionalSafeAreaInsets = .zero
        grid.frame = CGRect(x: 0, y: bounds.maxY - 770, width: 896, height: 720)
        bar.frame.origin.y = grid.frame.maxY - bar.frame.height
        func showBar(_ visible: Bool, safeBottom: CGFloat? = nil) {
            controller.additionalSafeAreaInsets.bottom = safeBottom ?? (visible ? 122 : 0)
            bar.isHidden = !visible
            window.layoutIfNeeded()
            grid.setNeedsLayout()
            grid.layoutIfNeeded()
        }
        showBar(false)
        loadRows(0)
        loadRows(40)
        XCTAssertEqual(grid.scrollView.contentOffset.y, 1_530, accuracy: 1)
        showBar(true)
        XCTAssertEqual(grid.scrollView.contentOffset.y, grid.scrollView.verticalOffsetRange.upperBound, accuracy: 1)

        loadRows(40, selecting: true)
        showBar(false)
        grid.scrollToLatest(animated: false)
        XCTAssertEqual(grid.safeAreaInsets.bottom, 0, accuracy: 1)
        let formerBottom = grid.scrollView.contentOffset.y
        let last = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.last)
        loadRows(40)
        showBar(true)
        XCTAssertGreaterThan(grid.safeAreaInsets.bottom, 72)
        XCTAssertGreaterThan(grid.scrollView.verticalOffsetRange.upperBound, formerBottom)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.last?.viewportRect, last.viewportRect)

        // A new list uses the normal bar even when it arrived after layout.
        loadRows(9)
        grid.scrollToTop()
        let first = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.first)
        XCTAssertEqual(first.column, 3)
        loadRows(9, selecting: true)
        showBar(false)
        XCTAssertEqual(grid.safeAreaInsets.bottom, 0, accuracy: 1)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.first?.viewportRect, first.viewportRect)

        // The photos can arrive before the normal tab bar, at the same window size.
        loadRows(0)
        loadRows(9)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.last?.column, 0)
        showBar(true)
        XCTAssertGreaterThan(grid.scrollView.verticalOffsetRange.upperBound, 0)
        grid.scrollToLatest(animated: false)
        let newest = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.last)
        XCTAssertEqual(newest.index, 8)
        XCTAssertEqual(newest.column, 3)

        // Zoom back into overflow. The last photo follows the centre column instead of starting a fitted row.
        let suite = UUID().uuidString
        grid.levelDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { grid.levelDefaults.removePersistentDomain(forName: suite) }
        grid.zoomOutOneStep()
        grid.endZoom()
        grid.zoomInOneStep()
        grid.endZoom()
        let zoomed = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.last)
        XCTAssertEqual(zoomed.index, newest.index)
        XCTAssertEqual(zoomed.column, 1)

        // Done can lay out the grid before the tab bar has returned.
        loadRows(9, selecting: true)
        showBar(false)
        loadRows(9)
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.last?.column, zoomed.column)
        controller.additionalSafeAreaInsets.bottom = 122
        window.layoutIfNeeded()
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.last?.column, zoomed.column)
        showBar(true)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.last?.column, zoomed.column)

        // On iPad the selection toolbar changes the safe area, but there is no bottom bar to change the inset.
        // More rows keep the grid scrollable without that bar.
        showBar(false, safeBottom: 122)
        loadRows(13)
        grid.scrollToLatest(animated: false)
        grid.zoomOutOneStep()
        grid.endZoom()
        grid.zoomInOneStep()
        grid.endZoom()
        let column = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.last).column
        loadRows(13, selecting: true)
        showBar(false, safeBottom: 176)
        loadRows(13)
        showBar(false, safeBottom: 122)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.last?.column, column)

        func resizeLibrary(to height: CGFloat) {
            grid.frame = CGRect(x: 0, y: 0, width: 896, height: height)
            grid.setNeedsLayout()
            grid.layoutIfNeeded()
        }
        showBar(false, safeBottom: 0)
        loadRows(0)
        resizeLibrary(to: 440)
        loadRows(12)
        grid.scrollToLatest(animated: false)
        XCTAssertGreaterThan(grid.scrollView.contentOffset.y, 0)
        resizeLibrary(to: 840)
        let fittedRange = grid.scrollView.verticalOffsetRange
        XCTAssertEqual(fittedRange.lowerBound, fittedRange.upperBound, accuracy: 1)
        resizeLibrary(to: 440)
        XCTAssertEqual(grid.scrollView.contentOffset.y, grid.scrollView.verticalOffsetRange.upperBound, accuracy: 1)
        XCTAssertTrue(grid.accessibilityFramePlan()?.visibleSlots.contains { $0.index == 11 } == true)

        loadRows(0)
        resizeLibrary(to: 540)
        loadRows(8, startingAt: 1, provisional: true)
        XCTAssertEqual(grid.accessibilityFramePlan()?.visibleSlots.count, 8)
        loadRows(9, provisional: true)
        XCTAssertEqual(grid.scrollView.contentOffset.y, grid.scrollView.verticalOffsetRange.upperBound, accuracy: 1)
        let newestAfterPrepend = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.first { $0.index == 8 })
        XCTAssertLessThanOrEqual(newestAfterPrepend.viewportRect.maxY, grid.bounds.height + 1)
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
            rootView: ChromeProbeShell(items: items, feed: feed, state: state, fillOrder: .library))
        window.makeKeyAndVisible()
        defer {
            descendants(window).compactMap { $0 as? UIKitTimelineGridHostView }.forEach { $0.setActive(false) }
            hosted.close()
        }
        var originalGrid: UIKitTimelineGridHostView?
        var originalPhoto: GridSlot?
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
            let photo = try XCTUnwrap(grid.accessibilityFramePlan()?.visibleSlots.first)
            if step == 2 {
                originalPhoto = photo
            } else if let originalPhoto {
                XCTAssertEqual(photo.index, originalPhoto.index)
                XCTAssertEqual(photo.viewportRect, originalPhoto.viewportRect)
            }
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
    var fillOrder: GridFillOrder = .topLeading
    @Environment(\.verticalBarEdge) private var verticalBarEdge

    var body: some View {
        TabView {
            Tab("Mediathek", systemImage: "photo.on.rectangle") {
                NavigationStack {
                    UIKitTimelineGrid(
                        items: items, thumbnailFeed: feed, level: 0, fillOrder: fillOrder,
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
