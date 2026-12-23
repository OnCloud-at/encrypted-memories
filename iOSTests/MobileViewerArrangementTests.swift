import PhotoViewerCore
import SwiftUI
import UIKit
import XCTest

@testable import EncryptedMemoriesMobile

/// While the display is whole, the lower part lies over the bottom of the media and never shortens it, and the whole
/// display never counts as the folded layout. iOS 27.1 lays both parts out with an overlay arrangement view, earlier
/// systems with a plain overlay; on each system the same expectations hold.
final class MobileViewerArrangementTests: XCTestCase {
    @MainActor func testTheLowerPartLiesOverTheMediaWhileTheDisplayIsWhole() async throws {
        let shown = try await layout()
        let safe = shown.window.inset(by: shown.safeArea)
        XCTAssertEqual(shown.lowerPart.minX, safe.minX, accuracy: 1)
        XCTAssertEqual(shown.lowerPart.width, safe.width, accuracy: 1)
        XCTAssertEqual(shown.lowerPart.maxY, safe.maxY, accuracy: 1, "The lower part sits on the safe-area bottom")
        XCTAssertEqual(shown.media.maxY, safe.maxY, accuracy: 1, "The lower part never shortens the media")
        XCTAssertFalse(shown.isSideBySide, "The whole display is not the folded layout")
    }

    @MainActor private func layout() async throws -> (
        window: CGRect, safeArea: UIEdgeInsets, media: CGRect, lowerPart: CGRect, isSideBySide: Bool
    ) {
        let scene = try XCTUnwrap(UIApplication.shared.foregroundWindowScene)
        let frames = ArrangementFrames()
        let height = ViewerChromeLayoutProfile.regular.stackedLowerPartHeight
        let hosted = HostedTestWindow(scene: scene)
        let window = hosted.window
        window.rootViewController = UIHostingController(
            rootView: MobileViewerArrangement(
                isSideBySide: Binding(get: { frames.isSideBySide }, set: { frames.isSideBySide = $0 })
            ) {
                Color.red.onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: {
                    frames.media = $0
                }
            } lowerPart: {
                Color.blue.frame(height: height)
                    .onGeometryChange(for: CGRect.self) {
                        $0.frame(in: .global)
                    } action: {
                        frames.lowerPart = $0
                    }
            } notice: {
                EmptyView()
            })
        window.isHidden = false
        defer { hosted.close() }
        // Measure once two layout passes report the same frames.
        var previous: (CGRect, CGRect) = (.null, .null)
        let settled = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated {
                    window.layoutIfNeeded()
                    let current = (frames.media, frames.lowerPart)
                    defer { previous = current }
                    return !current.0.isNull && !current.1.isNull && current == previous
                }
            }, object: nil)
        // test-rule-exception: UIKit state without an injectable clock; hostedWaitLimit only ends a hung wait (#1723)
        await fulfillment(of: [settled], timeout: hostedWaitLimitSeconds)
        return (window.bounds, window.safeAreaInsets, frames.media, frames.lowerPart, frames.isSideBySide)
    }
}

@MainActor private final class ArrangementFrames {
    var media = CGRect.null
    var lowerPart = CGRect.null
    var isSideBySide = false
}
