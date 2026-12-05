import GridCore
import PhotosCore
import TimelineAppleAdapter
import TimelineCore
import UIKit
import XCTest

@testable import TimelineUIKitFeature

/// The iOS grid host's part of the scroll date label (#777): what it reports as user scrolling, when it hides the label,
/// and that the label ends with the host.
@MainActor
final class MobileScrollDateLabelHostTests: XCTestCase {
    private var hosted: HostedTestWindow?

    override func tearDown() async throws {
        hosted?.close()
        hosted = nil
    }

    private func hostInWindow() throws -> UIKitTimelineGridHostView {
        // A test that builds a second host closes the first window, so it does not stay in the scene.
        hosted?.close()
        let hosted = HostedTestWindow(scene: try XCTUnwrap(UIApplication.shared.foregroundWindowScene))
        self.hosted = hosted
        let window = hosted.window
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        // The library grid ends at the horizontal safe area, beside the vertical tab bar. On the iPhone Duo outer
        // display the right inset holds that bar and a reserved region; a grid under it draws its native indicator
        // there, apart from the label column.
        let insets = controller.view.safeAreaInsets
        let grid = UIKitTimelineGridHostView(
            frame: controller.view.bounds.inset(
                by: UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)))
        controller.view.addSubview(grid)
        window.layoutIfNeeded()
        return grid
    }

    private func photos() -> [PhotoItem] {
        let calendar = Calendar(identifier: .gregorian)
        return (0..<30).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "n\($0)"),
                captureTime: calendar.date(from: DateComponents(year: 2026, month: 1 + $0 / 10, day: 3))!,
                mediaType: "image/jpeg")
        }
    }

    /// Makes the label visible through the shared controller, as a brisk scroll on a scrollable library would.
    private func showLabel(on grid: UIKitTimelineGridHostView) throws {
        if grid.scrollView.contentSize.height <= grid.bounds.height {
            grid.scrollView.contentSize = CGSize(width: grid.bounds.width, height: grid.bounds.height * 20)
            grid.scrollView.flashScrollIndicators()
            grid.scrollView.layoutIfNeeded()
        }
        let indicator = try nativeIndicator(on: grid)
        indicator.layer.removeAllAnimations()
        indicator.alpha = 1
        let controller = grid.scrollDateLabel.controller
        controller.updateHost(
            TimelineScrollDateLabelHostState(
                hasWindow: true, isActive: true, isBackgrounded: false, isTransforming: false, hasItems: true,
                isScrollable: true))
        controller.setIndex(TimelineScrollDateIndex.build(items: photos(), revision: 1))
        controller.setAnchor(flatIndex: 0)
        var offset = 0.0
        for _ in 0..<6 {
            offset += 400  // At least 1/240 s apart: far above the show speed.
            controller.userMoved(offsetY: offset)
        }
        XCTAssertTrue(controller.presentation.isVisible, "SETUP: the label must be visible")
    }

    private func normalLabelRight(on grid: UIKitTimelineGridHostView) -> CGFloat {
        grid.bounds.maxX - grid.safeAreaInsets.right - TimelineScrollDateLabelMotion.indicatorGap
    }

    private func nativeThumb(on grid: UIKitTimelineGridHostView) throws -> CGRect {
        let rect = try XCTUnwrap(grid.scrollView.verticalIndicatorRect)
        return grid.convert(rect, from: grid.scrollView)
    }

    /// The thumb geometry the presenter placed the label from: the rectangle that native scroll layout forwarded last.
    private func presenterThumb(on grid: UIKitTimelineGridHostView) throws -> CGRect {
        try XCTUnwrap(grid.scrollDateLabel.indicatorDragObserver.thumbRect)
    }

    private func nativeIndicator(on grid: UIKitTimelineGridHostView) throws -> UIView {
        let rect = try XCTUnwrap(grid.scrollView.verticalIndicatorRect)
        return try XCTUnwrap(
            grid.scrollView.subviews.first {
                $0.convert($0.bounds, to: grid.scrollView) == rect
            })
    }

    /// Injects reserved regions through the real path: the next layout reads them in `currentReservedRegionLayout`,
    /// exactly where the app reads the system's own regions on iOS 27.1+. The host layout resets the content size of
    /// this item-less grid, so a test that needs a thumb position calls `scrollThumb` after the injection.
    private func injectReservedRegions(_ frames: [CGRect], on grid: UIKitTimelineGridHostView) {
        grid.injectedReservedRegionsForTesting = frames.map { ReservedRegionArea(frame: $0, isActive: true) }
        grid.setNeedsLayout()
        grid.layoutIfNeeded()
    }

    /// Puts the native thumb at `fraction` of the scroll range and makes the label visible, as a brisk scroll does.
    private func scrollThumb(toFraction fraction: CGFloat, on grid: UIKitTimelineGridHostView) throws {
        grid.scrollView.contentSize = CGSize(width: grid.bounds.width, height: 10_000)
        let low = -grid.scrollView.contentInset.top
        let high = 10_000 + grid.scrollView.contentInset.bottom - grid.bounds.height
        grid.scrollView.setContentOffset(CGPoint(x: 0, y: low + fraction * (high - low)), animated: false)
        grid.scrollView.flashScrollIndicators()
        grid.scrollView.layoutIfNeeded()
        try showLabel(on: grid)
        grid.scrollDateLabel.layout()
    }

    /// A landscape host without a trailing side inset: an iPad in landscape reports no trailing safe-area inset.
    private func landscapeHostWithoutTrailingInset() throws -> UIKitTimelineGridHostView {
        hosted?.close()
        let hosted = HostedTestWindow(scene: try XCTUnwrap(UIApplication.shared.foregroundWindowScene))
        self.hosted = hosted
        let window = hosted.window
        window.frame = CGRect(x: 0, y: 0, width: 852, height: 393)  // Landscape-shaped, like an iPad in landscape.
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let grid = UIKitTimelineGridHostView(frame: controller.view.bounds)
        controller.view.addSubview(grid)
        window.layoutIfNeeded()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        XCTAssertGreaterThan(grid.bounds.width, grid.bounds.height, "SETUP: the host is landscape")
        XCTAssertEqual(grid.safeAreaInsets.right, 0, "SETUP: no trailing safe-area inset, as on an iPad")
        return grid
    }

    func testATapOnTheRightPhotoAtRestDoesNotShowOrSlideTheLabel() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.hide()
        let indicator = try nativeIndicator(on: grid)
        indicator.layer.removeAllAnimations()
        indicator.alpha = 0
        indicator.isHidden = false
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        XCTAssertFalse(presenter.controller.presentation.isVisible, "a retained invisible thumb frame is not a contact")
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertEqual(presenter.view.transform.tx, 0)
        XCTAssertFalse(presenter.indicatorDragObserver.cancelsTouchesInView)
    }

    func testIndicatorContactUsesEffectiveAlphaAtTouchDownOnly() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let indicator = try nativeIndicator(on: grid)
        indicator.layer.removeAllAnimations()
        let thumb = try nativeThumb(on: grid)
        let point = CGPoint(x: thumb.midX, y: thumb.midY)
        for (alpha, expected) in [(CGFloat(0), false), (CGFloat(Float(0.01)), false), (0.011, true), (1, true)] {
            presenter.controller.hide()
            indicator.alpha = alpha
            presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
            XCTAssertEqual(presenter.controller.policy.isIndicatorDragging, expected, "effective alpha \(alpha)")
            if expected {
                indicator.alpha = 0
                presenter.viewportMoved(.init(isTracking: true, isDragging: true), offsetY: 5_000)
                XCTAssertTrue(
                    presenter.controller.policy.isIndicatorDragging, "a held contact survives indicator fading")
            }
            presenter.indicatorDragObserver.finishContact()
        }
        indicator.alpha = 1
        presenter.controller.hide()
        indicator.isHidden = true
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        indicator.isHidden = false
        indicator.alpha = 0.05
        grid.alpha = 0.1
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging, "ancestor alpha multiplies the thumb alpha")
        indicator.alpha = 1
        for hidden in [true, false] {
            presenter.controller.hide()
            grid.isHidden = hidden
            grid.alpha = hidden ? 1 : 0.005
            presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
            XCTAssertFalse(
                presenter.controller.policy.isIndicatorDragging, "hidden or transparent ancestor excludes contact")
            presenter.indicatorDragObserver.finishContact()
        }
        grid.isHidden = false
        grid.alpha = 1
    }

    func testIndicatorContactUsesPresentedOpacityDuringAFlashAndAFade() async throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let indicator = try nativeIndicator(on: grid)
        for (modelAlpha, presentedAlpha, expected) in [(Float(0), Float(0.5), true), (1, 0, false)] {
            presenter.controller.hide()
            indicator.layer.removeAllAnimations()
            indicator.alpha = CGFloat(modelAlpha)
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = presentedAlpha
            animation.toValue = presentedAlpha
            animation.duration = 100
            animation.isRemovedOnCompletion = false
            indicator.layer.add(animation, forKey: "opacity")
            CATransaction.flush()
            // Wait only for the render transaction, not for a time-sensitive animation phase.
            for _ in 0..<100 where indicator.layer.presentation()?.opacity != presentedAlpha {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(try XCTUnwrap(indicator.layer.presentation()).opacity, presentedAlpha)
            XCTAssertEqual(indicator.layer.opacity, modelAlpha)
            var accepted = false
            presenter.indicatorDragObserver.onContact = { _, _, _ in
                accepted = true
                return true
            }
            let thumb = try nativeThumb(on: grid)
            presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
            XCTAssertEqual(accepted, expected)
            presenter.indicatorDragObserver.finishContact()
        }
    }

    func testNativeThumbGeometryPlacesTheLabelBesideTheThumbAtFiveFractions() throws {
        let grid = try hostInWindow()
        try showLabel(on: grid)
        grid.window?.layoutIfNeeded()
        let labelTrailingEdge = normalLabelRight(on: grid)
        // The span the label can occupy: its resting frame and the slide of a held thumb to the left of it.
        let reach = try slideReach(on: grid)
        let bands = TimelineScrollDateLabelGeometry.bands(
            avoiding: grid.reservedRegionLayout.exclusions,
            trailingColumnFrom: labelTrailingEdge - grid.scrollDateLabel.view.bounds.width - reach,
            trailingEdge: labelTrailingEdge)
        // A reserved region inside a safe-area inset (the camera of an iPhone with iOS 27.1 or later) does not move
        // the label, which stays inside the safe area anyway. Only a band across the safe area would.
        let safeTop = grid.safeAreaInsets.top
        let safeBottom = grid.bounds.height - grid.safeAreaInsets.bottom
        XCTAssertFalse(
            bands.contains { $0.upperBound > safeTop && $0.lowerBound < safeBottom },
            "SETUP: no reserved region reaches the label's span (resting frame and slide) inside the safe area; "
                + "bands \(bands), "
                + "safe area \(safeTop)...\(safeBottom)")
        for fraction in [CGFloat(0), 0.25, 0.5, 0.75, 1] {
            grid.scrollView.contentSize = CGSize(width: grid.bounds.width, height: 10_000)
            let low = -grid.scrollView.contentInset.top
            let high = 10_000 + grid.scrollView.contentInset.bottom - grid.bounds.height
            grid.scrollView.setContentOffset(CGPoint(x: 0, y: low + fraction * (high - low)), animated: false)
            grid.scrollView.flashScrollIndicators()
            grid.scrollView.layoutIfNeeded()
            try showLabel(on: grid)
            grid.scrollDateLabel.layout()
            let thumb = try nativeThumb(on: grid)
            let label = grid.scrollDateLabel.view.frame
            if abs(label.midY - thumb.midY) <= 0.01 { continue }
            // Only at a track end may the label leave the thumb centre: where the thumb reaches into a safe-area
            // inset (the home indicator of iPhone Duo), the label rests at that safe-area edge.
            let top = grid.safeAreaInsets.top
            let bottom = grid.bounds.height - grid.safeAreaInsets.bottom
            if fraction == 0, thumb.midY < label.midY {
                XCTAssertEqual(label.minY, top, accuracy: 0.01, "fraction 0 rests at the top safe-area edge")
            } else if fraction == 1, thumb.midY > label.midY {
                XCTAssertEqual(label.maxY, bottom, accuracy: 0.01, "fraction 1 rests at the bottom safe-area edge")
            } else {
                XCTFail("fraction \(fraction): label \(label.midY) is not beside the thumb \(thumb.midY)")
            }
        }
    }

    func testIndicatorContactAndNativeMovementShowTheHiddenLabelBesideTheContact() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.hide()
        let point = CGPoint(x: grid.bounds.maxX - grid.safeAreaInsets.right - 1, y: try nativeThumb(on: grid).midY)
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        presenter.viewportMoved(.init(isTracking: true, isDragging: true), offsetY: 100)
        XCTAssertTrue(presenter.controller.presentation.isVisible)
        XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
        XCTAssertTrue(presenter.controller.policy.isDragOffset)
        let normalRight = normalLabelRight(on: grid)
        let offset = TimelineScrollDateLabelGeometry.indicatorDragOffset(
            normalRightX: normalRight, thumbLeftX: try nativeThumb(on: grid).minX,
            contactX: point.x, contactRadius: 18)
        XCTAssertEqual(presenter.view.frame.maxX, normalRight - offset, accuracy: 1)
        XCTAssertLessThan(presenter.view.transform.tx, 0)
        presenter.indicatorDragObserver.finishContact()
        XCTAssertNotNil(presenter.controller.policy.hideDeadline)
        XCTAssertFalse(presenter.controller.policy.isDragOffset, "release returns during linger")
    }

    func testASuppressedLabelDoesNotRecognizeAnIndicatorContact() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.suppress()
        presenter.indicatorDragObserver.contactBegan(
            at: CGPoint(x: grid.bounds.maxX - grid.safeAreaInsets.right - 1, y: try nativeThumb(on: grid).midY),
            radius: 18)
        presenter.viewportMoved(.init(), offsetY: 100)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertFalse(presenter.controller.presentation.isVisible)
        XCTAssertEqual(presenter.indicatorDragObserver.state, .possible)
    }

    func testContentContactAndHostJumpsDoNotCountAsIndicatorDrags() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.hide()
        presenter.indicatorDragObserver.contactBegan(
            at: CGPoint(x: grid.bounds.midX, y: grid.bounds.midY), radius: 18)
        presenter.viewportMoved(.init(), offsetY: 100)
        XCTAssertFalse(presenter.controller.presentation.isVisible)
        presenter.indicatorDragObserver.contactBegan(
            at: CGPoint(x: grid.bounds.maxX - grid.safeAreaInsets.right - 1, y: try nativeThumb(on: grid).midY),
            radius: 18)
        presenter.viewportMoved(.init(isHostDriven: true, isJump: true), offsetY: 500)
        XCTAssertFalse(presenter.controller.presentation.isVisible)
        presenter.indicatorDragObserver.finishContact()
        XCTAssertFalse(presenter.controller.policy.isDragOffset)
    }

    func testEdgeContentContactOutsideTheThumbDoesNotForceTheLabel() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.hide()
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(
            at: CGPoint(x: thumb.midX, y: min(grid.bounds.maxY - 20, thumb.maxY + 50)), radius: 0)
        presenter.viewportMoved(.init(), offsetY: 100)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertFalse(presenter.controller.policy.isDragOffset)
    }

    func testIndicatorContactSlidesAnAlreadyVisibleLabelAndReleaseRestoresNormalScrolling() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let normalRight = presenter.view.frame.maxX
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        presenter.viewportMoved(.init(isTracking: true, isDragging: true), offsetY: 100)
        XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
        XCTAssertLessThan(presenter.view.frame.maxX, normalRight)
        presenter.indicatorDragObserver.finishContact()
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertFalse(presenter.controller.policy.isDragOffset)
        try showLabel(on: grid)
        XCTAssertFalse(presenter.controller.policy.isDragOffset)
        XCTAssertEqual(presenter.view.frame.maxX, normalRight, accuracy: 0.01)
    }

    func testContactEnvelopeIncludesTheThumbWithoutClaimingTheWholeEdge() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.hide()
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(
            at: CGPoint(x: thumb.minX - 10, y: thumb.midY), radius: 18)
        presenter.viewportMoved(.init(isTracking: true, isDragging: true), offsetY: 100)
        XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
        presenter.indicatorDragObserver.finishContact()
        presenter.controller.hide()
        presenter.indicatorDragObserver.contactBegan(
            at: CGPoint(x: thumb.midX, y: thumb.maxY + 30), radius: 18)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertFalse(presenter.controller.presentation.isVisible)
    }

    func testContactResetAndSuppressionDoNotLeaveIndicatorTrackingBehind() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        let point = CGPoint(x: thumb.midX, y: thumb.midY)
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        presenter.viewportMoved(.init(isTracking: true, isDragging: true), offsetY: 100)
        XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
        presenter.indicatorDragObserver.reset()
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertFalse(presenter.controller.policy.isDragOffset)
        XCTAssertEqual(presenter.view.transform.tx, 0)
        presenter.controller.suppress()
        presenter.controller.resume()
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        presenter.viewportMoved(.init(isTracking: true, isDragging: true), offsetY: 200)
        XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
        presenter.controller.suppress()
        XCTAssertFalse(presenter.controller.policy.isDragOffset)
        presenter.controller.resume()
        presenter.indicatorDragObserver.finishContact()
        try showLabel(on: grid)
        XCTAssertFalse(presenter.controller.policy.isDragOffset)
        XCTAssertEqual(presenter.view.transform.tx, 0)
    }

    func testNativeMomentumSamplesDoNotCancelAValidatedThumbContact() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        for y in [CGFloat(0), 5_000, 15_000, 25_000] {
            presenter.viewportMoved(.init(isTracking: true, isDragging: true, isDecelerating: true), offsetY: y)
            XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
            XCTAssertTrue(presenter.controller.presentation.isVisible)
            XCTAssertNil(presenter.controller.policy.hideDeadline)
            XCTAssertLessThan(presenter.view.transform.tx, 0)
        }
        presenter.indicatorDragObserver.finishContact()
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
    }

    func testThumbTouchDownStartsTheSlideAndReleaseStartsTheReturn() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: false)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        XCTAssertTrue(presenter.controller.policy.isDragOffset, "touch-down must not wait for viewport movement")
        XCTAssertLessThan(presenter.view.transform.tx, 0)
        XCTAssertNotNil(presenter.view.layer.animation(forKey: "transform"), "a visible label slides with animation")
        presenter.indicatorDragObserver.finishContact()
        XCTAssertFalse(presenter.controller.policy.isDragOffset, "release starts the return at once")
        XCTAssertEqual(presenter.view.transform.tx, 0)
    }

    func testLiveFingerPositionPreservesTheCurrentSlide() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: false)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        let point = CGPoint(x: thumb.midX, y: thumb.midY)
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18.15)
        let animation = try XCTUnwrap(presenter.view.layer.animation(forKey: "transform"))
        presenter.indicatorDragObserver.contactMoved(at: point, radius: 18.15)
        XCTAssertEqual(presenter.view.layer.animation(forKey: "transform")?.beginTime, animation.beginTime)
        var previousRadius: CGFloat = 18.15
        for (delta, radius) in [(CGFloat(-8), CGFloat(30.25)), (-8.5, 30.25), (-8.5, 42.35), (2, 18.15)] {
            let moved = CGPoint(x: point.x + delta, y: point.y)
            let precedingSlide = try XCTUnwrap(presenter.view.layer.animation(forKey: "transform"))
            presenter.indicatorDragObserver.contactMoved(at: moved, radius: radius)
            XCTAssertEqual(presenter.view.frame.maxX, moved.x - radius - 16.964134412507207, accuracy: 0.001)
            let slide = try XCTUnwrap(presenter.view.layer.animation(forKey: "transform") as? CABasicAnimation)
            XCTAssertTrue(slide.isAdditive)
            if radius == previousRadius {
                XCTAssertEqual(
                    slide.beginTime, precedingSlide.beginTime, "position-only movement keeps the current ease")
                XCTAssertNil(presenter.controller.presentation.slideDuration)
            } else {
                XCTAssertEqual(presenter.controller.presentation.slideDuration, 0.22)
            }
            previousRadius = radius
            XCTAssertEqual(slide.duration, 0.22)
            XCTAssertTrue(presenter.controller.presentation.isVisible)
            XCTAssertNil(presenter.controller.policy.hideDeadline)
        }
        presenter.view.layer.removeAnimation(forKey: "transform")
        presenter.indicatorDragObserver.contactMoved(at: point, radius: previousRadius)
        XCTAssertNil(
            presenter.view.layer.animation(forKey: "transform"), "settled position tracking creates no animation")
        presenter.indicatorDragObserver.finishContact()
        XCTAssertEqual(presenter.view.transform.tx, 0)
        XCTAssertEqual(presenter.view.layer.animation(forKey: "transform")?.duration, 0.22)
        presenter.indicatorDragObserver.contactMoved(at: point, radius: 54.46)
        XCTAssertEqual(presenter.view.transform.tx, 0, "movement after release cannot revive the contact")
    }

    func testRadiusChangesEaseWhileFingerPositionChangesRemainDirect() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: false)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        let point = CGPoint(x: thumb.midX, y: thumb.midY)
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18.15)
        presenter.view.layer.removeAnimation(forKey: "transform")
        presenter.indicatorDragObserver.contactMoved(at: point, radius: 30.25)
        XCTAssertEqual(presenter.controller.presentation.slideDuration, 0.22)
        let slide = try XCTUnwrap(presenter.view.layer.animation(forKey: "transform") as? CABasicAnimation)
        XCTAssertTrue(slide.isAdditive)
        XCTAssertEqual(slide.duration, 0.22)
        presenter.indicatorDragObserver.contactMoved(
            at: CGPoint(x: point.x - 1, y: point.y), radius: 30.25)
        XCTAssertNil(presenter.controller.presentation.slideDuration)
        XCTAssertEqual(presenter.view.layer.animation(forKey: "transform")?.beginTime, slide.beginTime)
        presenter.indicatorDragObserver.finishContact()
    }

    func testReduceMotionMovementDoesNotReapplyAnUnchangedGlassShow() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        let point = CGPoint(x: thumb.midX, y: thumb.midY)
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        let witness = CABasicAnimation(keyPath: "opacity")
        witness.duration = 100
        presenter.view.layer.add(witness, forKey: "unchanged-show")
        presenter.indicatorDragObserver.contactMoved(at: CGPoint(x: point.x - 1, y: point.y), radius: 18)
        XCTAssertNotNil(presenter.view.layer.animation(forKey: "unchanged-show"))
        presenter.indicatorDragObserver.finishContact()
    }

    func testASecondSeparatedTouchSampleEndsContactWithoutANativeLayout() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        let observer = presenter.indicatorDragObserver
        var forwarded = 0
        let forward = observer.onContact
        observer.onContact = { point, radius, began in
            forwarded += 1
            return forward?(point, radius, began) ?? false
        }
        let point = CGPoint(x: thumb.midX, y: thumb.midY)
        observer.contactBegan(at: point, radius: 18)
        observer.contactMoved(at: CGPoint(x: point.x, y: point.y + 100), radius: 18)
        observer.contactMoved(at: CGPoint(x: point.x, y: point.y + 110), radius: 18)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertEqual(presenter.view.transform.tx, 0)
        let count = forwarded
        observer.contactMoved(at: point, radius: 18)
        XCTAssertEqual(forwarded, count, "no more input is forwarded after the contact ended")
        // Without delivered UITouch events, UIKit normalizes requested cancellation to failed.
        XCTAssertEqual(observer.state, .failed)
    }

    func testMissingThumbEndsContactAndInactiveLayoutsLeaveTheRecognizerAlone() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let observer = presenter.indicatorDragObserver
        let thumb = try nativeThumb(on: grid)
        let state = observer.state
        grid.scrollView.onVerticalIndicatorLayout?(nil)
        XCTAssertEqual(observer.state, state)
        grid.scrollView.onVerticalIndicatorLayout?(grid.scrollView.verticalIndicatorRect)
        observer.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
        grid.scrollView.onVerticalIndicatorLayout?(nil)
        // Without delivered UITouch events, UIKit normalizes requested cancellation to failed.
        XCTAssertEqual(observer.state, .failed)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertEqual(presenter.view.transform.tx, 0)
    }

    func testAnUnchangedReducedMotionTargetClearsAnExistingSlideOnANewPresentation() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        presenter.view.setDragOffset(presenter.controller.presentation.indicatorOffset, duration: 0.22, tracking: false)
        XCTAssertNotNil(presenter.view.layer.animation(forKey: "transform"))
        presenter.controller.setAnchor(flatIndex: 15)
        XCTAssertNil(presenter.view.layer.animation(forKey: "transform"))
        presenter.indicatorDragObserver.finishContact()
    }

    func testPassiveObserverConfigurationAndRetirement() throws {
        let grid = try hostInWindow()
        let observer = grid.scrollDateLabel.indicatorDragObserver
        XCTAssertFalse(observer.cancelsTouchesInView)
        XCTAssertFalse(observer.delaysTouchesBegan)
        XCTAssertFalse(observer.delaysTouchesEnded)
        let other = UIGestureRecognizer(target: nil, action: nil)
        XCTAssertFalse(observer.canPrevent(other))
        XCTAssertFalse(observer.canBePrevented(by: other))
        grid.scrollDateLabel.retire()
        XCTAssertFalse(observer.isEnabled)
    }

    func testTurningReduceMotionOnDuringTheOnsetClearsTheSlide() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: false)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        XCTAssertNotNil(presenter.view.layer.animation(forKey: "transform"))
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.duration = 100
        presenter.view.layer.add(fade, forKey: "visibility-fade")
        presenter.setReduceMotion(true)
        XCTAssertNil(presenter.view.layer.animation(forKey: "transform"))
        XCTAssertNil(
            presenter.view.layer.animation(forKey: "visibility-fade"), "the changed fade duration stops the fade")
        // Exercise the shared helper directly too, independent of a simultaneous glass-fade cancellation.
        presenter.view.setDragOffset(30, duration: 0.22, tracking: false)
        presenter.view.setDragOffset(30, duration: nil, tracking: false)
        XCTAssertNil(presenter.view.layer.animation(forKey: "transform"))
        presenter.indicatorDragObserver.finishContact()
    }

    func testDirectLayerTrackingDoesNotCopyThePresentationTree() {
        let layer = PresentationCountingLayer()
        LayerPresentation.setTranslationX(-30, on: layer, duration: nil, tracking: true)
        XCTAssertEqual(layer.presentationReads, 0)
        LayerPresentation.setTranslationX(-40, on: layer, duration: 0.22, tracking: false)
        XCTAssertEqual(layer.presentationReads, 1)
    }

    func testAContentDragThatLeavesTheThumbEndsContactAndCannotRebind() throws {
        for reduceMotion in [false, true] {
            let grid = try hostInWindow()
            grid.setScrollDateLabelEnabled(true, reduceMotion: reduceMotion)
            try showLabel(on: grid)
            // This geometry fixture has no grid items; keep native layout without the empty-grid suppression delegate.
            grid.scrollView.delegate = nil
            grid.scrollView.contentOffset.y = grid.bounds.height * 8
            grid.scrollView.layoutIfNeeded()
            let presenter = grid.scrollDateLabel
            let thumb = try nativeThumb(on: grid)
            let point = CGPoint(x: thumb.midX, y: thumb.midY)
            presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
            XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
            // A normal upward content drag moves the thumb slightly downward, away from the finger.
            presenter.indicatorDragObserver.contactMoved(
                at: CGPoint(x: point.x - 5, y: point.y - 100), radius: 18)
            grid.scrollView.contentOffset.y += 100
            grid.scrollView.layoutIfNeeded()
            let currentThumb = try nativeThumb(on: grid)
            XCTAssertGreaterThan(currentThumb.midY, thumb.midY, "SETUP: the native thumb really drifted")
            XCTAssertFalse(presenter.controller.policy.isIndicatorDragging, "leaving the thumb ends the binding")
            XCTAssertEqual(presenter.view.transform.tx, 0, "the label returns to its normal edge")
            XCTAssertNotNil(presenter.controller.policy.hideDeadline, "release starts the normal linger")
            XCTAssertEqual(presenter.view.layer.animation(forKey: "transform")?.duration, reduceMotion ? nil : 0.22)
            presenter.indicatorDragObserver.contactMoved(
                at: CGPoint(x: currentThumb.midX, y: currentThumb.midY), radius: 30)
            XCTAssertFalse(presenter.controller.policy.isIndicatorDragging, "re-entry in the same touch cannot bind")
            XCTAssertEqual(presenter.view.transform.tx, 0)
            presenter.indicatorDragObserver.finishContact()
        }
    }

    func testAnEngagedScrubKeepsContactInEachNativeCallbackOrder() throws {
        enum CallbackOrder: CaseIterable {
            case touchBeforePan, layoutBeforeTouch, panBeforeTouchBeforeLayout
        }
        for order in CallbackOrder.allCases {
            let grid = try hostInWindow()
            grid.setScrollDateLabelEnabled(true, reduceMotion: true)
            try showLabel(on: grid)
            grid.scrollView.delegate = nil
            // Measure real thumb positions before contact; no inferred track or amplification factor is needed.
            var samples: [(CGFloat, CGPoint)] = []
            for offset in [CGFloat(0), 1_000, 2_000, 3_000] {
                grid.scrollView.contentOffset.y = offset
                grid.scrollView.layoutIfNeeded()
                let thumb = try nativeThumb(on: grid)
                samples.append((offset, CGPoint(x: thumb.midX, y: thumb.midY)))
            }
            grid.scrollView.contentOffset.y = 0
            grid.scrollView.layoutIfNeeded()
            let presenter = grid.scrollDateLabel
            presenter.indicatorDragObserver.contactBegan(at: samples[0].1, radius: 18)
            for (offset, point) in samples.dropFirst() {
                // The touch arrives before the native scroll view updates its geometry.
                if order == .touchBeforePan { presenter.indicatorDragObserver.contactMoved(at: point, radius: 18) }
                grid.scrollView.contentOffset.y = offset
                if order == .panBeforeTouchBeforeLayout {
                    // The native pan changed bounds, but no layout has refreshed the scroll-space thumb yet.
                    presenter.indicatorDragObserver.contactMoved(at: point, radius: 18)
                    XCTAssertTrue(presenter.controller.policy.isIndicatorDragging, "pending layout keeps the contact")
                }
                grid.scrollView.layoutIfNeeded()
                if order == .layoutBeforeTouch { presenter.indicatorDragObserver.contactMoved(at: point, radius: 18) }
                XCTAssertEqual(presenter.indicatorDragObserver.state, .changed)
                let currentThumb = try nativeThumb(on: grid)
                XCTAssertEqual(currentThumb.midY, point.y, accuracy: 0.001)
                XCTAssertTrue(presenter.controller.policy.isIndicatorDragging, "the thumb follows the held finger")
                XCTAssertTrue(presenter.controller.presentation.isVisible)
                XCTAssertNil(presenter.controller.policy.hideDeadline)
            }
            presenter.indicatorDragObserver.finishContact()
            XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
            XCTAssertEqual(presenter.view.transform.tx, 0)
        }
    }

    func testVerticalOffsetRangeIncludesInsetsAndPreservesTheGridFloor() throws {
        let grid = try hostInWindow()
        let scroll = grid.scrollView
        scroll.delegate = nil
        scroll.frame.size.height = 800.125
        scroll.contentInset = UIEdgeInsets(top: 20.25, left: 0, bottom: 30.5, right: 0)
        scroll.contentSize.height = 5_000.25
        XCTAssertEqual(scroll.verticalOffsetRange.lowerBound, -20.25)
        XCTAssertEqual(scroll.verticalOffsetRange.upperBound, 4_230.625)
        XCTAssertEqual(grid.maxContentOffsetY, 4_230.625)
        scroll.contentSize.height = 100
        XCTAssertEqual(scroll.verticalOffsetRange, -20.25 ... -20.25)
        XCTAssertEqual(grid.maxContentOffsetY, 0)
    }

    func testVerticalEndToleranceIsHalfADevicePixel() throws {
        let grid = try hostInWindow()
        let scroll = grid.scrollView
        scroll.delegate = nil
        scroll.contentSize.height = scroll.bounds.height + 100
        for pixels in [CGFloat(0.25), 0.5, 0.75] {
            let inset = pixels / scroll.traitCollection.displayScale
            scroll.contentInset = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
            for atTop in [true, false] {
                scroll.contentOffset.y = atTop ? 0 : 100
                XCTAssertEqual(scroll.contentOffset.y, atTop ? 0 : 100, "SETUP: native rounding keeps this offset")
                let ends = scroll.clampedVerticalEnds
                XCTAssertEqual(atTop ? ends.top : ends.bottom, pixels <= 0.5)
                XCTAssertFalse(atTop ? ends.bottom : ends.top)
            }
        }
    }

    func testAScrubBeyondEitherTrackEndKeepsContactAndCanReturn() throws {
        for atTop in [true, false] {
            for insetPixels in [CGFloat(0), 0.25] {
                let grid = try hostInWindow()
                grid.setScrollDateLabelEnabled(true, reduceMotion: true)
                try showLabel(on: grid)
                grid.scrollView.delegate = nil
                let scroll = grid.scrollView
                let inset = insetPixels / scroll.traitCollection.displayScale
                // Fractional insets/content make the native end fall between device pixels.
                scroll.contentInset.top += inset
                scroll.contentSize.height += inset
                let range = scroll.verticalOffsetRange
                let boundary = atTop ? range.lowerBound : range.upperBound
                let requestedOffset = boundary + (atTop ? inset : -inset)
                scroll.contentOffset.y = requestedOffset
                scroll.layoutIfNeeded()
                XCTAssertEqual(
                    abs(scroll.contentOffset.y - boundary) * scroll.traitCollection.displayScale,
                    insetPixels, accuracy: 0.001, "SETUP: the actual offset is inside the fractional boundary")
                let thumb = try nativeThumb(on: grid)
                let observer = grid.scrollDateLabel.indicatorDragObserver
                observer.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
                XCTAssertTrue(grid.scrollDateLabel.controller.policy.isIndicatorDragging)
                for distance in [CGFloat(100), 150, 200] {
                    observer.contactMoved(
                        at: CGPoint(x: thumb.midX, y: thumb.midY + (atTop ? -distance : distance)), radius: 18)
                    XCTAssertTrue(
                        grid.scrollDateLabel.controller.policy.isIndicatorDragging,
                        "the clamped side stays open, inset pixels: \(insetPixels)")
                    XCTAssertTrue(grid.scrollDateLabel.controller.presentation.isVisible)
                    XCTAssertEqual(observer.state, .changed)
                    XCTAssertNil(grid.scrollDateLabel.controller.policy.hideDeadline)
                }
                // Overscroll forces a native layout while the finger remains beyond the open end.
                scroll.contentOffset.y = boundary + (atTop ? -2 : 2)
                scroll.layoutIfNeeded()
                XCTAssertTrue(
                    grid.scrollDateLabel.controller.policy.isIndicatorDragging,
                    "layout also keeps the clamped side open")
                let current = try nativeThumb(on: grid)
                observer.contactMoved(at: CGPoint(x: current.midX, y: current.midY), radius: 18)
                XCTAssertTrue(grid.scrollDateLabel.controller.policy.isIndicatorDragging, "the finger can return")
                for distance in [CGFloat(100), 110] {
                    observer.contactMoved(
                        at: CGPoint(x: current.midX, y: current.midY + (atTop ? distance : -distance)), radius: 18)
                }
                XCTAssertFalse(
                    grid.scrollDateLabel.controller.policy.isIndicatorDragging,
                    "the opposite side stays closed even at a clamped end")
            }
        }
    }

    /// UIKit maps the held native thumb onto the whole content and stretches the mapped offset past an end. In a long
    /// library a finger a few points past the end of the short track lifted the last row toward the top (#1592). A
    /// grid without the date label, such as an album, stops the same way.
    func testAHeldThumbStopsTheViewportAtEitherEndWhileAPanStillStretches() throws {
        for showsLabel in [true, false] {
            for atTop in [true, false] {
                let grid = try hostInWindow()
                grid.setScrollDateLabelEnabled(showsLabel, reduceMotion: true)
                let scroll = grid.scrollView
                if showsLabel {
                    try showLabel(on: grid)
                } else {
                    scroll.contentSize = CGSize(width: grid.bounds.width, height: grid.bounds.height * 20)
                    scroll.layoutIfNeeded()
                }
                let range = scroll.verticalOffsetRange
                let boundary = atTop ? range.lowerBound : range.upperBound
                let stretched = boundary + (atTop ? -400 : 400)
                scroll.contentOffset.y = stretched
                XCTAssertEqual(scroll.contentOffset.y, stretched, "an ordinary pan keeps the native elastic stretch")

                scroll.contentOffset.y = boundary
                scroll.layoutIfNeeded()
                let indicator = try nativeIndicator(on: grid)
                indicator.layer.removeAllAnimations()
                indicator.alpha = 1
                let thumb = try nativeThumb(on: grid)
                let observer = grid.scrollDateLabel.indicatorDragObserver
                observer.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
                XCTAssertTrue(observer.isHoldingThumb, "SETUP: the finger holds the thumb, label: \(showsLabel)")
                scroll.contentOffset.y = stretched
                XCTAssertEqual(
                    scroll.contentOffset.y, boundary, accuracy: 0.001,
                    "a held thumb stops at the end, label: \(showsLabel), top: \(atTop)")
                let middle = (range.lowerBound + range.upperBound) / 2
                scroll.contentOffset.y = middle
                XCTAssertEqual(
                    scroll.contentOffset.y, middle, accuracy: 0.001,
                    "inside the range the thumb moves the viewport as before")
                observer.finishContact()
                XCTAssertFalse(observer.isHoldingThumb)
                scroll.contentOffset.y = stretched
                XCTAssertEqual(scroll.contentOffset.y, stretched, "after the release a pan stretches again")
            }
        }
    }

    /// A held thumb that the label did not accept changes no recognizer state: it begins, moves and ends while the
    /// recognizer stays possible, so it keeps receiving the touches and never reports a gesture of its own.
    func testAHoldWithoutTheLabelLeavesTheRecognizerPossible() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(false, reduceMotion: true)
        let scroll = grid.scrollView
        scroll.contentSize = CGSize(width: grid.bounds.width, height: grid.bounds.height * 20)
        scroll.contentOffset.y = scroll.verticalOffsetRange.upperBound / 2
        scroll.layoutIfNeeded()
        let observer = grid.scrollDateLabel.indicatorDragObserver
        func holdTheThumb() throws -> CGRect {
            let indicator = try nativeIndicator(on: grid)
            indicator.layer.removeAllAnimations()
            indicator.alpha = 1
            let thumb = try nativeThumb(on: grid)
            observer.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
            XCTAssertTrue(observer.isHoldingThumb, "SETUP: the finger holds the thumb")
            XCTAssertEqual(observer.state, .possible, "a hold without the label does not begin")
            return thumb
        }

        let thumb = try holdTheThumb()
        observer.contactMoved(at: CGPoint(x: thumb.midX, y: thumb.midY + 2), radius: 18)
        XCTAssertTrue(observer.isHoldingThumb)
        XCTAssertEqual(observer.state, .possible, "a move of the hold does not change")
        // A separated movement ends the hold.
        for distance in [CGFloat(100), 110] {
            observer.contactMoved(at: CGPoint(x: thumb.midX, y: thumb.midY - distance), radius: 18)
        }
        XCTAssertFalse(observer.isHoldingThumb, "SETUP: the separated movement ended the hold")
        XCTAssertEqual(observer.state, .possible, "the end of the hold is not a cancelled gesture")

        // A thumb that moves away from the finger twice also ends the hold.
        let held = try holdTheThumb()
        observer.thumbDidLayout(held.offsetBy(dx: 0, dy: 400))
        observer.thumbDidLayout(held.offsetBy(dx: 0, dy: 500))
        XCTAssertFalse(observer.isHoldingThumb, "SETUP: the moved thumb ended the hold")
        XCTAssertEqual(observer.state, .possible, "the end of the hold is not a cancelled gesture")
    }

    func testAFingerRestingOnTheThumbStaysBoundWhenTheIndicatorFades() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        let point = CGPoint(x: thumb.midX, y: thumb.midY)
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        try nativeIndicator(on: grid).alpha = 0
        for _ in 0..<3 {
            presenter.indicatorDragObserver.contactMoved(at: point, radius: 18)
            grid.scrollView.layoutIfNeeded()
            XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
            XCTAssertNil(presenter.controller.policy.hideDeadline)
        }
        presenter.indicatorDragObserver.finishContact()
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
    }

    func testEqualRadiusContactsFollowTheFingerAtDifferentEligibleXPositions() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        for x in [CGFloat(420), 434, 438] {
            presenter.controller.hide()
            presenter.indicatorDragObserver.contactBegan(
                at: CGPoint(x: thumb.minX + x - 434, y: thumb.midY), radius: 18)
            XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
            XCTAssertEqual(thumb.minX - presenter.view.frame.maxX, 434 - x + 18 + 16.964134412507207, accuracy: 0.001)
            presenter.indicatorDragObserver.finishContact()
        }
    }

    func testHiddenLabelStartsAtTheOffsetWithoutASlideAnimationWhenMotionIsEnabled() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: false)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.hide()
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        XCTAssertTrue(presenter.controller.presentation.isVisible)
        XCTAssertEqual(
            thumb.minX - presenter.view.frame.maxX, 18 + 16.964134412507207 - thumb.width / 2, accuracy: 0.001)
        XCTAssertNil(presenter.view.layer.animation(forKey: "transform"), "the hidden label fades in at the target")
    }

    func testDisabledPresenterAndDisabledNativeIndicatorRejectThumbContacts() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        let point = CGPoint(x: thumb.midX, y: thumb.midY)
        presenter.setEnabled(false)
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
        XCTAssertFalse(presenter.controller.presentation.isVisible)
        presenter.setEnabled(true)
        grid.scrollView.showsVerticalScrollIndicator = false
        presenter.indicatorDragObserver.contactBegan(at: point, radius: 18)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
    }

    func testTheMeasuredContactEnvelopeAndPhysicalEdgeInsetAreIncluded() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        let thumb = try nativeThumb(on: grid)
        XCTAssertGreaterThan(grid.bounds.maxX - thumb.maxX, 1, "SETUP: there is a native trailing inset")
        for (point, radius) in [
            (CGPoint(x: grid.bounds.maxX - 1, y: thumb.midY), CGFloat(0)),
            (CGPoint(x: thumb.minX - 29, y: thumb.midY), 30),
        ] {
            presenter.controller.hide()
            presenter.indicatorDragObserver.contactBegan(at: point, radius: radius)
            XCTAssertTrue(presenter.controller.policy.isIndicatorDragging)
            presenter.indicatorDragObserver.finishContact()
        }
    }

    func testAThumbGrabDuringVisibleFadeOutStillAnimatesTheSlide() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: false)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.nonUserMoved(isJump: true)
        XCTAssertFalse(presenter.controller.presentation.isVisible)
        XCTAssertFalse(presenter.view.isHidden, "SETUP: the label is still visibly fading out")
        let thumb = try nativeThumb(on: grid)
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        XCTAssertNotNil(presenter.view.layer.animation(forKey: "transform"), "a fading visible label must not jump")
    }

    func testViewportPositionUpdatesPreserveTheHorizontalAnimation() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: false)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        // A long test animation avoids a wall-clock race while exercising the real native layer and layout callback.
        presenter.view.setDragOffset(60, duration: 10, tracking: false)
        let original = try XCTUnwrap(presenter.view.layer.animation(forKey: "transform"))
        let thumb = try XCTUnwrap(grid.scrollView.verticalIndicatorRect)
        let originalY = presenter.view.center.y
        for delta in [CGFloat(10), 20, 30] {
            grid.scrollView.onVerticalIndicatorLayout?(thumb.offsetBy(dx: 0, dy: delta))
            let current = try XCTUnwrap(presenter.view.layer.animation(forKey: "transform"))
            XCTAssertEqual(current.duration, original.duration)
            XCTAssertEqual(current.beginTime, original.beginTime)
            XCTAssertEqual(presenter.view.transform.tx, -60)
        }
        XCTAssertGreaterThan(presenter.view.center.y, originalY, "the vertical viewport position actually changed")
    }

    func testThumbContactDuringAnOffsetAnimationDoesNotShowTheLabel() throws {
        let grid = try hostInWindow()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        let presenter = grid.scrollDateLabel
        presenter.controller.hide()
        let thumb = try nativeThumb(on: grid)
        grid.scrollView.setContentOffset(CGPoint(x: 0, y: grid.bounds.height * 5), animated: true)
        XCTAssertTrue(grid.scrollView.isScrollAnimating, "SETUP: the offset animation is active")
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        XCTAssertFalse(presenter.controller.presentation.isVisible)
        XCTAssertFalse(presenter.controller.policy.isIndicatorDragging)
    }

    func testTheHostReportsItsOwnScrollsAndLayoutAsNonUserMovement() throws {
        let grid = try hostInWindow()
        XCTAssertFalse(grid.scrollDateLabelMovement.isHostDriven)
        grid.isApplyingProgrammaticScroll = true
        XCTAssertTrue(grid.scrollDateLabelMovement.isHostDriven, "a programmatic adjustment")
        XCTAssertFalse(grid.scrollDateLabelMovement.isJump, "a generic host adjustment only resets speed")
        grid.isApplyingScrollJump = true
        XCTAssertTrue(grid.scrollDateLabelMovement.isJump, "an explicit navigation command marks a jump")
        grid.scrollDateLabelLayoutDepth = 1
        XCTAssertFalse(grid.scrollDateLabelMovement.isJump, "layout is not navigation")
        grid.scrollDateLabelLayoutDepth = 0
        grid.isApplyingScrollJump = false
        grid.isApplyingProgrammaticScroll = false
        // The host's animated scroll (Library tab retap) is a jump while its animation runs.
        grid.scrollView.contentSize = CGSize(width: grid.bounds.width, height: grid.bounds.height * 20)
        grid.hostAnimatedScrollActive = true
        grid.scrollView.setContentOffset(CGPoint(x: 0, y: grid.bounds.height * 5), animated: true)
        XCTAssertTrue(grid.scrollView.isScrollAnimating, "SETUP: the offset animation runs")
        XCTAssertTrue(grid.scrollDateLabelMovement.isHostDriven, "the host's animated scroll to the newest photos")
        XCTAssertTrue(grid.scrollDateLabelMovement.isJump)
        // A touch can end the animation without the end callback and leave the flag set; once nothing animates, the
        // stale flag no longer makes movement a jump.
        grid.scrollView.setContentOffset(grid.scrollView.contentOffset, animated: false)
        grid.hostAnimatedScrollActive = true
        XCTAssertFalse(grid.scrollView.isScrollAnimating)
        XCTAssertFalse(grid.scrollDateLabelMovement.isHostDriven, "a stale flag must not swallow the next flick")
        XCTAssertFalse(grid.scrollDateLabelMovement.isJump)
        grid.hostAnimatedScrollActive = false
        grid.scrollDateLabelLayoutDepth = 1
        XCTAssertTrue(grid.scrollDateLabelMovement.isLayout, "a layout pass")
        grid.scrollDateLabelLayoutDepth = 0
        let idle = grid.scrollDateLabelMovement
        XCTAssertFalse(idle.isHostDriven || idle.isLayout || idle.isTracking || idle.isDragging || idle.isDecelerating)
    }

    func testBackgroundInactiveTabAndWindowRemovalHideTheLabelAtOnce() throws {
        let grid = try hostInWindow()
        XCTAssertTrue(grid.scrollDateLabelHostState.hasWindow)
        XCTAssertTrue(grid.scrollDateLabelHostState.isActive)

        try showLabel(on: grid)
        grid.hostSceneDidEnterBackground()
        XCTAssertTrue(grid.scrollDateLabelHostState.isBackgrounded)
        XCTAssertFalse(
            grid.scrollDateLabel.controller.presentation.isVisible, "hidden before the app-switcher snapshot")
        grid.hostSceneWillEnterForeground()
        XCTAssertFalse(grid.scrollDateLabelHostState.isBackgrounded)

        try showLabel(on: grid)
        grid.setActive(false)
        XCTAssertFalse(grid.scrollDateLabelHostState.isActive)
        XCTAssertFalse(grid.scrollDateLabel.controller.presentation.isVisible, "an inactive tab shows no label")
        grid.setActive(true)

        try showLabel(on: grid)
        grid.removeFromSuperview()
        XCTAssertFalse(grid.scrollDateLabelHostState.hasWindow)
        XCTAssertFalse(grid.scrollDateLabel.controller.presentation.isVisible, "a host without a window shows no label")
    }

    /// A flick that interrupts the host's own animated scroll (Library tab retap) gets no end-animation callback.
    func testAFlickThatInterruptsAHostAnimationStillShowsTheLabel() throws {
        let grid = try hostInWindow()
        grid.hostAnimatedScrollActive = true  // As after scrollToLatest(animated: true).
        grid.systemScrollToTopActive = true  // As after a status-bar tap.
        grid.scrollViewWillBeginDragging(grid.scrollView)
        XCTAssertFalse(grid.hostAnimatedScrollActive)
        XCTAssertFalse(grid.systemScrollToTopActive)
        final class Time: @unchecked Sendable { var now: TimeInterval = 0 }
        let time = Time()
        let controller = TimelineScrollDateLabelController(
            clock: .init(now: { time.now }, sleep: { _ in throw CancellationError() }))
        defer { controller.retire() }
        controller.updateHost(
            TimelineScrollDateLabelHostState(
                hasWindow: true, isActive: true, isBackgrounded: false, isTransforming: false, hasItems: true,
                isScrollable: true))
        controller.setIndex(TimelineScrollDateIndex.build(items: photos(), revision: 1))
        controller.setAnchor(flatIndex: 0)
        // Feed the host's observed movement through the shared controller at exact clock intervals.
        var offset = 0.0
        for _ in 0..<6 {
            offset += 400
            controller.viewportMoved(grid.scrollDateLabelMovement, offsetY: offset)
            time.now += 1.0 / 120
        }
        XCTAssertTrue(controller.presentation.isVisible, "the person's flick after the interruption shows the label")
    }

    /// A double tap on the Library tab: the second animated jump replaces the first, and UIKit ends the first inside
    /// the call. The second jump must still count as the host's own movement.
    func testASecondHostJumpThatReplacesTheFirstStaysAJump() throws {
        let grid = try hostInWindow()
        grid.scrollView.contentSize = CGSize(width: grid.bounds.width, height: grid.bounds.height * 20)
        grid.setHostContentOffsetY(grid.bounds.height * 5, animated: true)
        XCTAssertTrue(grid.scrollView.isScrollAnimating, "SETUP: the first jump animates")
        grid.setHostContentOffsetY(grid.bounds.height * 10, animated: true)
        XCTAssertTrue(grid.scrollView.isScrollAnimating, "SETUP: the second jump animates")
        XCTAssertTrue(grid.hostAnimatedScrollActive)
        XCTAssertTrue(grid.scrollDateLabelMovement.isHostDriven, "the label stays hidden during the second jump")
        XCTAssertTrue(grid.scrollDateLabelMovement.isJump)
    }

    func testASynchronousNavigationOffsetIsMarkedOnlyDuringTheSet() throws {
        let grid = try hostInWindow()
        grid.scrollView.contentSize = CGSize(width: grid.bounds.width, height: grid.bounds.height * 20)
        var movements: [TimelineScrollDateLabelMovement] = []
        let observation = grid.scrollView.observe(\.contentOffset, options: [.new]) { [weak grid] _, _ in
            MainActor.assumeIsolated {
                if let grid { movements.append(grid.scrollDateLabelMovement) }
            }
        }
        defer { observation.invalidate() }
        grid.setHostContentOffsetY(grid.bounds.height * 5, animated: false)
        XCTAssertFalse(movements.isEmpty, "SETUP: the native offset setter reports a movement")
        XCTAssertTrue(movements.allSatisfy { $0.isHostDriven && $0.isJump })
        XCTAssertFalse(grid.isApplyingScrollJump)
        XCTAssertFalse(grid.scrollDateLabelMovement.isJump, "the transient marker ends with the setter")
    }

    func testAMarkedJumpUsesTheFastFadeAndReduceMotionHidesAtOnce() throws {
        let grid = try hostInWindow()
        grid.scrollDateLabel.setReduceMotion(false)
        try showLabel(on: grid)
        let controller = grid.scrollDateLabel.controller
        controller.viewportMoved(.init(isHostDriven: true, isJump: true), offsetY: 50_000)
        XCTAssertFalse(controller.presentation.isVisible, "the linger ends in the same pass")
        XCTAssertEqual(
            controller.presentation.fadeDuration, TimelineScrollDateLabelMotion.fadeOut.fast,
            "a marked jump uses the fast fade")
        XCTAssertFalse(grid.scrollDateLabel.view.isHidden, "the view remains while the fast fade starts")

        grid.scrollDateLabel.setReduceMotion(true)
        try showLabel(on: grid)
        controller.viewportMoved(.init(isHostDriven: true, isJump: true), offsetY: 50_000)
        XCTAssertFalse(controller.presentation.isVisible)
        XCTAssertTrue(grid.scrollDateLabel.view.isHidden, "Reduce Motion applies the hide without a fade")
    }

    /// A tap that stops a jump, or a status-bar tap at the top, ends without a callback; the next offset change
    /// without an animation clears the flags, so a later keyboard page key is the person's input again.
    func testStaleJumpFlagsClearOnTheNextMovementWithoutAnAnimation() throws {
        let grid = try hostInWindow()
        grid.hostAnimatedScrollActive = true
        grid.systemScrollToTopActive = true
        XCTAssertFalse(grid.scrollView.isScrollAnimating)
        grid.scrollViewDidScroll(grid.scrollView)
        XCTAssertFalse(grid.hostAnimatedScrollActive)
        XCTAssertFalse(grid.systemScrollToTopActive)
    }

    /// Suppression stops an already-started fade in the same actor turn, with no animation-deadline race.
    func testAnImmediateHideStopsAnAlreadyStartedFadeOut() throws {
        let grid = try hostInWindow()
        grid.scrollDateLabel.setReduceMotion(false)
        try showLabel(on: grid)
        let controller = grid.scrollDateLabel.controller
        controller.nonUserMoved(isJump: true)
        XCTAssertFalse(controller.presentation.isVisible, "SETUP: the fast jump fade has started")
        XCTAssertFalse(grid.scrollDateLabel.view.isHidden, "the same actor turn precedes animation completion")
        controller.suppress()
        XCTAssertTrue(grid.scrollDateLabel.view.isHidden, "suppression stops the already-running fade at once")
    }

    func testAStatusBarTapIsAJumpUntilItEnds() throws {
        let grid = try hostInWindow()
        XCTAssertTrue(grid.scrollViewShouldScrollToTop(grid.scrollView))
        XCTAssertTrue(grid.systemScrollToTopActive)
        grid.scrollViewDidScrollToTop(grid.scrollView)
        XCTAssertFalse(grid.systemScrollToTopActive)
    }

    func testSuppressionAndRouteHideRemoveTheLabelWithoutAFade() throws {
        let grid = try hostInWindow()
        try showLabel(on: grid)
        XCTAssertFalse(grid.scrollDateLabel.view.isHidden, "SETUP: the label view shows")
        grid.setActive(false)
        XCTAssertTrue(grid.scrollDateLabel.view.isHidden, "an inactive tab removes the label in the same pass")
        grid.setActive(true)
        try showLabel(on: grid)
        XCTAssertFalse(grid.scrollDateLabel.view.isHidden)
        grid.openPhoto(photos()[0])
        XCTAssertTrue(grid.scrollDateLabel.view.isHidden, "opening a photo removes the label in the same pass")
    }

    func testOpeningAPhotoHidesTheLabelBeforeTheViewerOpens() throws {
        let grid = try hostInWindow()
        try showLabel(on: grid)
        var visibleWhenOpened: Bool?
        grid.onOpenPhoto = { _ in visibleWhenOpened = grid.scrollDateLabel.controller.presentation.isVisible }
        grid.openPhoto(photos()[0])
        XCTAssertEqual(visibleWhenOpened, false)
    }

    func testTheLabelEndsWithItsHost() async throws {
        var controller: TimelineScrollDateLabelController?
        weak var released: UIKitTimelineGridHostView?
        autoreleasepool {
            let host = UIKitTimelineGridHostView()
            controller = host.scrollDateLabel.controller
            released = host
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while controller?.isRetired == false, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(released)
        XCTAssertEqual(controller?.isRetired, true, "deinit retires the label, so no build or fade outlives the host")
    }

    /// A landscape host with a camera plateau (or a vertical bar) on the trailing side edge: that side strip is a
    /// full-height reserved region inside the trailing safe-area inset. The label's trailing edge stops left of the
    /// inset, so the strip must not leave the label no room and hide it (#1605, #1606).
    func testALandscapeSideRegionInsideTheTrailingInsetStillPlacesTheLabel() throws {
        hosted?.close()
        let hosted = HostedTestWindow(scene: try XCTUnwrap(UIApplication.shared.foregroundWindowScene))
        self.hosted = hosted
        let window = hosted.window
        window.frame = CGRect(x: 0, y: 0, width: 852, height: 393)  // iPhone in landscape
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        // Landscape side insets: camera side and home-indicator side. The trailing inset is 62 like on a phone.
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62)
        let grid = UIKitTimelineGridHostView(frame: controller.view.bounds)
        controller.view.addSubview(grid)
        window.layoutIfNeeded()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        XCTAssertGreaterThan(grid.bounds.width, grid.bounds.height, "SETUP: the host is landscape")
        let trailingInset = grid.safeAreaInsets.right
        XCTAssertGreaterThan(trailingInset, 0, "SETUP: the landscape trailing inset is nonzero")
        // The occlusion spans the trailing side edge, entirely inside the trailing safe-area inset (iOS 27.1+).
        let sideOcclusion = CGRect(
            x: grid.bounds.width - trailingInset, y: 0, width: trailingInset, height: grid.bounds.height)
        injectReservedRegions([sideOcclusion], on: grid)
        let label = grid.scrollDateLabel.view
        XCTAssertEqual(label.alpha, 1, accuracy: 0.01, "the label stays opaque in landscape beside the thumb")
        XCTAssertTrue(
            grid.bounds.contains(label.frame),
            "the label stays inside the host in landscape, got \(label.frame) in \(grid.bounds)")
        XCTAssertEqual(label.frame.maxX, normalLabelRight(on: grid), accuracy: 1, "clear of the side strip")
        XCTAssertGreaterThan(label.frame.midX, grid.bounds.midX, "the label sits on the indicator side")
    }

    /// The other landscape orientation puts the camera plateau on the leading side edge. That full-height region
    /// never reaches the label on the trailing side, so it neither moves nor hides the label.
    func testALandscapeSideRegionOnTheLeadingEdgeDoesNotTouchTheLabel() throws {
        hosted?.close()
        let hosted = HostedTestWindow(scene: try XCTUnwrap(UIApplication.shared.foregroundWindowScene))
        self.hosted = hosted
        let window = hosted.window
        window.frame = CGRect(x: 0, y: 0, width: 852, height: 393)  // iPhone in landscape, camera side leading
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 21)
        let grid = UIKitTimelineGridHostView(frame: controller.view.bounds)
        controller.view.addSubview(grid)
        window.layoutIfNeeded()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        try showLabel(on: grid)
        XCTAssertGreaterThan(grid.bounds.width, grid.bounds.height, "SETUP: the host is landscape")
        let leadingOcclusion = CGRect(x: 0, y: 0, width: 62, height: grid.bounds.height)
        injectReservedRegions([leadingOcclusion], on: grid)
        let label = grid.scrollDateLabel.view
        XCTAssertEqual(label.alpha, 1, accuracy: 0.01, "the leading region does not hide the label")
        XCTAssertEqual(label.frame.maxX, normalLabelRight(on: grid), accuracy: 1, "the label keeps its normal edge")
        XCTAssertFalse(leadingOcclusion.intersects(label.frame), "the label stays clear of the leading region")
    }

    /// An iPad in landscape has no trailing safe-area inset, so a full-height camera region at its trailing edge is
    /// not hidden behind an inset. The check runs on where the label actually is: the region would cover the label's
    /// normal frame, so the label moves one indicator gap left of it and stays visible (#1626).
    func testAFullHeightTrailingRegionWithoutAnInsetMovesTheLabelClearOfIt() throws {
        let grid = try landscapeHostWithoutTrailingInset()
        let camera = CGRect(x: grid.bounds.width - 59, y: 0, width: 59, height: grid.bounds.height)
        injectReservedRegions([camera], on: grid)
        let label = grid.scrollDateLabel.view
        XCTAssertEqual(
            label.alpha, 1, accuracy: 0.01,
            "a full-height trailing region without an inset must not hide the label")
        XCTAssertTrue(
            grid.bounds.contains(label.frame),
            "the label stays inside the host, got \(label.frame) in \(grid.bounds)")
        XCTAssertEqual(
            label.frame.maxX, camera.minX - TimelineScrollDateLabelMotion.indicatorGap, accuracy: 1,
            "the label moved left of the camera region, one gap clear")
        XCTAssertFalse(camera.intersects(label.frame), "the label is not covered by the region")
    }

    /// A trailing region narrower than the indicator gap lies entirely beyond the label's trailing edge, so it can
    /// never cover the label: the check uses the label's own frame, not the safe-area edge (#1626).
    func testATrailingRegionInsideTheIndicatorGapDoesNotHideTheLabel() throws {
        let grid = try landscapeHostWithoutTrailingInset()
        let strip = CGRect(x: grid.bounds.width - 10, y: 0, width: 10, height: grid.bounds.height)
        injectReservedRegions([strip], on: grid)
        let label = grid.scrollDateLabel.view
        XCTAssertEqual(label.alpha, 1, accuracy: 0.01, "the narrow strip cannot cover the label")
        XCTAssertEqual(label.frame.maxX, normalLabelRight(on: grid), accuracy: 1, "the label keeps its normal edge")
        XCTAssertFalse(strip.intersects(label.frame), "the strip stays beyond the label's trailing edge")
    }

    /// A region over the whole host leaves no room beside the indicator. The label would have to move outside the host,
    /// so it hides instead of sitting out of sight (#1626).
    func testARegionOverTheWholeHostHidesTheLabelInsteadOfMovingItOutside() throws {
        let grid = try landscapeHostWithoutTrailingInset()
        injectReservedRegions([grid.bounds], on: grid)
        XCTAssertEqual(grid.scrollDateLabel.view.alpha, 0, accuracy: 0.01, "no room inside the host hides the label")
    }

    /// A region that overlaps only part of the label's height stays a vertical band: the label dodges it and stays
    /// visible. The old and the new outcome are the same in this case.
    func testARegionOverlappingPartOfTheLabelHeightMovesItOutVertically() throws {
        let grid = try landscapeHostWithoutTrailingInset()
        try scrollThumb(toFraction: 0.5, on: grid)
        let thumb = try presenterThumb(on: grid)
        let region = CGRect(x: grid.bounds.width - 40, y: thumb.midY - 20, width: 40, height: 40)
        injectReservedRegions([region], on: grid)
        try scrollThumb(toFraction: 0.5, on: grid)
        XCTAssertEqual(try presenterThumb(on: grid).midY, thumb.midY, accuracy: 0.01, "SETUP: the thumb is unchanged")
        let label = grid.scrollDateLabel.view
        XCTAssertEqual(label.alpha, 1, accuracy: 0.01, "the label stays visible beside the thumb")
        XCTAssertNotEqual(label.frame.midY, thumb.midY, accuracy: 1, "the label left the thumb's height")
        XCTAssertFalse(region.intersects(label.frame), "the label dodged the region vertically")
    }

    /// The farthest left that a held thumb slides the label from its resting frame.
    private func slideReach(on grid: UIKitTimelineGridHostView) throws -> CGFloat {
        TimelineScrollDateLabelGeometry.maximumIndicatorSlide(
            normalRightX: normalLabelRight(on: grid), thumbLeftX: try presenterThumb(on: grid).minX)
    }

    /// A region left of everything the label can reach, resting or fully slid, never touches it: the label stays
    /// beside the thumb instead of dodging a band it cannot cover (#1626).
    func testARegionBeyondTheSlideReachDoesNotMoveTheLabel() throws {
        let grid = try landscapeHostWithoutTrailingInset()
        try scrollThumb(toFraction: 0.5, on: grid)
        let thumb = try presenterThumb(on: grid)
        let restingMinX = normalLabelRight(on: grid) - grid.scrollDateLabel.view.bounds.width
        let region = CGRect(
            x: restingMinX - (try slideReach(on: grid)) - 60, y: thumb.midY - 20, width: 20, height: 40)
        injectReservedRegions([region], on: grid)
        try scrollThumb(toFraction: 0.5, on: grid)
        XCTAssertEqual(try presenterThumb(on: grid).midY, thumb.midY, accuracy: 0.01, "SETUP: the thumb is unchanged")
        let label = grid.scrollDateLabel.view
        XCTAssertEqual(label.alpha, 1, accuracy: 0.01)
        XCTAssertEqual(label.frame.midY, thumb.midY, accuracy: 0.01, "the label stays beside the thumb")
        XCTAssertFalse(region.intersects(label.frame), "the region does not touch the label")
    }

    /// While a finger holds the thumb, the label slides left of its resting frame. A region inside that reach lies
    /// under the slid label unless the label dodges it, so the slid frame must stay clear of the region (#1626).
    func testAHeldThumbSlidesTheLabelClearOfARegionInItsReach() throws {
        let grid = try landscapeHostWithoutTrailingInset()
        try scrollThumb(toFraction: 0.5, on: grid)
        let thumb = try presenterThumb(on: grid)
        let reach = try slideReach(on: grid)
        XCTAssertGreaterThan(reach, 40, "SETUP: the slide is long enough to reach the region")
        let restingMinX = normalLabelRight(on: grid) - grid.scrollDateLabel.view.bounds.width
        // Left of the resting frame, inside the slide: only a slid label can lie under it.
        let region = CGRect(x: restingMinX - 40, y: thumb.midY - 20, width: 20, height: 40)
        injectReservedRegions([region], on: grid)
        try scrollThumb(toFraction: 0.5, on: grid)
        XCTAssertEqual(try presenterThumb(on: grid).midY, thumb.midY, accuracy: 0.01, "SETUP: the thumb is unchanged")
        let presenter = grid.scrollDateLabel
        presenter.indicatorDragObserver.contactBegan(at: CGPoint(x: thumb.midX, y: thumb.midY), radius: 18)
        presenter.indicatorDragObserver.contactMoved(at: CGPoint(x: thumb.midX - 300, y: thumb.midY), radius: 18)
        XCTAssertTrue(presenter.controller.policy.isIndicatorDragging, "SETUP: a finger holds the thumb")
        let label = presenter.view
        XCTAssertEqual(-label.transform.tx, reach, accuracy: 1, "SETUP: the label slid its full reach")
        XCTAssertEqual(label.alpha, 1, accuracy: 0.01, "the label stays visible")
        XCTAssertFalse(region.intersects(label.frame), "the slid label is not under the region, frame \(label.frame)")
        presenter.indicatorDragObserver.finishContact()
    }

    /// The bands follow the label's span: a longer month text widens the span, and a region at its far edge becomes a
    /// band that the shorter text did not reach. The bands are cached per span, so a stale cache would miss it.
    func testALongerMonthTextRebuildsTheBandsForItsWiderSpan() throws {
        let grid = try landscapeHostWithoutTrailingInset()
        let presenter = grid.scrollDateLabel
        try scrollThumb(toFraction: 0.5, on: grid)
        let thumb = try presenterThumb(on: grid)
        let reach = try slideReach(on: grid)
        presenter.setText("May 2026")
        let narrow = presenter.view.fittingSize.width
        presenter.setText("September 2026")
        let wide = presenter.view.fittingSize.width
        XCTAssertGreaterThan(wide - narrow, 8, "SETUP: the texts differ in width")
        // Just left of the shorter text's span, inside the longer text's span.
        let edge = normalLabelRight(on: grid) - narrow - reach - 2
        let region = CGRect(x: edge - 10, y: thumb.midY - 20, width: 10, height: 40)
        injectReservedRegions([region], on: grid)
        try scrollThumb(toFraction: 0.5, on: grid)
        presenter.setText("May 2026")
        presenter.layout()
        XCTAssertEqual(presenter.view.frame.midY, thumb.midY, accuracy: 0.01, "the shorter span misses the region")
        presenter.setText("September 2026")
        presenter.layout()
        XCTAssertNotEqual(
            presenter.view.frame.midY, thumb.midY, accuracy: 1,
            "the wider span reaches the region and the label dodges")
    }

    /// Portrait stays unchanged: the camera island sits above the top safe area and left of the label's frame, so it
    /// neither moves nor hides the label.
    func testAPortraitCameraIslandLeavesTheLabelBesideTheThumb() throws {
        hosted?.close()
        let hosted = HostedTestWindow(scene: try XCTUnwrap(UIApplication.shared.foregroundWindowScene))
        self.hosted = hosted
        let window = hosted.window
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let grid = UIKitTimelineGridHostView(frame: controller.view.bounds)
        controller.view.addSubview(grid)
        window.layoutIfNeeded()
        grid.setScrollDateLabelEnabled(true, reduceMotion: true)
        XCTAssertGreaterThan(grid.bounds.height, grid.bounds.width, "SETUP: the host is portrait")
        let island = CGRect(x: grid.bounds.width / 2 - 62, y: 11, width: 125, height: 37)
        injectReservedRegions([island], on: grid)
        try scrollThumb(toFraction: 0.5, on: grid)
        let thumb = try presenterThumb(on: grid)
        let label = grid.scrollDateLabel.view
        XCTAssertEqual(label.alpha, 1, accuracy: 0.01, "the island does not hide the label in portrait")
        XCTAssertEqual(label.frame.midY, thumb.midY, accuracy: 0.01, "the label stays beside the thumb")
        XCTAssertFalse(island.intersects(label.frame), "the island does not touch the label")
    }
}

private final class PresentationCountingLayer: CALayer {
    var presentationReads = 0
    override func presentation() -> Self? {
        presentationReads += 1
        return super.presentation()
    }
}
