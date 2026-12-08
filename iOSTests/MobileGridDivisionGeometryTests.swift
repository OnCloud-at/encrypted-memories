import GridCore
import MediaByteCache
import MediaCacheUIKitAdapter
import PhotosCore
import TimelineUIKitAdapter
import UIKit
import XCTest

@testable import TimelineUIKitFeature

final class MobileGridDivisionGeometryTests: XCTestCase {
    @MainActor func testGridUsesFullWidthAndKeepsHitTargetsInBothLayoutDirections() throws {
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        window.frame = CGRect(x: 0, y: 0, width: 867, height: 669)
        window.isHidden = false
        defer { hosted.close() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feed = UIKitThumbnailFeed(cache: ThumbnailCache(rootDirectory: directory), loader: ChromeProbeLoader())
        let items = (0..<120).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "division-probe", nodeID: String($0)), captureTime: Date(),
                mediaType: "image/jpeg")
        }
        let frame = CGRect(x: 0, y: 0, width: 867, height: 669)
        let profile = UIKitTimelineGridProfileAdapter().profile(forBounds: frame)
        // The removed vertical division spanned the half-way columns; the full-width layout must still show a
        // photo there instead of a reserved gap.
        let formerDivisionMidX: CGFloat = 455.116 + 20
        var previousRects: [CGRect]?
        for direction in [UISemanticContentAttribute.forceLeftToRight, .forceRightToLeft] {
            let host = UIKitTimelineGridHostView(frame: frame)
            host.semanticContentAttribute = direction
            window.addSubview(host)
            defer {
                host.setActive(false)
                host.removeFromSuperview()
            }
            host.configure(
                items: items, thumbnailFeed: feed, level: profile.defaultLevel, gridProfile: profile,
                fillOrder: .topLeading, initialViewportPlacement: .oldest)
            host.setNeedsLayout()
            host.layoutIfNeeded()
            let plan = try XCTUnwrap(host.accessibilityFramePlan())
            XCTAssertEqual(plan.columns, 6)
            XCTAssertFalse(plan.visibleSlots.isEmpty)
            let row = plan.visibleSlots.filter { $0.row == 0 }
            XCTAssertEqual(row.map(\.slotRect.minX).min(), 0)
            XCTAssertEqual(try XCTUnwrap(row.map(\.slotRect.maxX).max()), frame.width, accuracy: 1e-9)
            for slot in plan.visibleSlots {
                let point = CGPoint(x: slot.slotRect.midX, y: slot.slotRect.midY)
                XCTAssertEqual(host.item(at: point)?.uid, items[slot.index].uid)
            }
            let witness = try XCTUnwrap(plan.visibleSlots.first)
            XCTAssertNotNil(host.item(at: CGPoint(x: formerDivisionMidX, y: witness.slotRect.midY)))
            let rects = plan.visibleSlots.map(\.slotRect)
            if let previousRects { XCTAssertEqual(rects, previousRects, "Hardware frames must not be mirrored twice") }
            previousRects = rects
            host.scrollView.setContentOffset(CGPoint(x: 0, y: 420), animated: false)
            let anchor = try XCTUnwrap(host.currentScrollAnchor())
            host.setNeedsLayout()
            host.layoutIfNeeded()
            let relaid = try XCTUnwrap(host.accessibilityFramePlan())
            let anchored = try XCTUnwrap(relaid.visibleSlots.first { items[$0.index].uid == anchor.itemID })
            XCTAssertEqual(anchored.slotRect.minY - host.scrollView.contentOffset.y, anchor.topOffset, accuracy: 1)
        }
    }
}
