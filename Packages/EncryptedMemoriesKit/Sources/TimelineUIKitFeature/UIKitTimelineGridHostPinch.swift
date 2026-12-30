#if canImport(UIKit)
    import CoreGraphics
    import GridCore
    import UIKit

    /// Level changes of the iOS grid host. The pinch and the two menu commands move one `GridZoomSession`; the
    /// render loop in `UIKitTimelineGridHost.swift` draws its frames.
    extension UIKitTimelineGridHostView {
        func zoomInOneStep() {
            stepZoom(by: -1)
        }

        func zoomOutOneStep() {
            stepZoom(by: 1)
        }

        func zoomAvailability() -> (canZoomIn: Bool, canZoomOut: Bool) {
            guard let context = currentGridContext() else {
                return (canZoomIn: false, canZoomOut: false)
            }
            return (
                canZoomIn: context.level > 0,
                canZoomOut: context.level < context.engine.levelCount - 1
            )
        }

        /// A menu command holds the photo at the centre of the grid. A running level change keeps its photo and
        /// only gets the new target.
        private func stepZoom(by direction: Int) {
            guard let context = currentGridContext() else { return }
            let target = context.engine.clampLevel(context.level + direction)
            guard target != context.level, beginZoom(holding: CGPoint(x: bounds.midX, y: bounds.midY)) else { return }
            zoom?.step(to: target, at: CACurrentMediaTime())
            commitZoom()
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                guard beginPinch(at: gesture.location(in: self)) else { return }
                scrubPinch(scale: gesture.scale)
            case .changed:
                scrubPinch(scale: gesture.scale)
            case .ended, .cancelled, .failed:
                if gesture.state == .ended { scrubPinch(scale: gesture.scale) }
                finishPinch(cancelled: gesture.state != .ended)
            default:
                break
            }
        }

        func beginPinch(at point: CGPoint) -> Bool {
            if let zoom, !zoom.holdsPhoto(at: point) { endZoom() }
            guard beginZoom(holding: point) else { return false }
            setPinchInputActive(true)
            pinchBase = zoom?.scrubOrigin
            return true
        }

        func finishPinch(cancelled: Bool) {
            setPinchInputActive(false)
            guard pinchBase != nil else { return }
            pinchBase = nil
            zoom?.release(at: CACurrentMediaTime(), cancelled: cancelled)
            commitZoom()
        }

        /// UIKit reports cumulative scale. Spreading the fingers moves toward lower level IDs.
        func scrubPinch(scale: CGFloat) {
            guard let pinchBase else { return }
            zoom?.scrub(
                toLevel: pinchBase - Double(GridPinchDensityPolicy.continuousLevelDelta(pinchScale: scale)),
                at: CACurrentMediaTime())
            requestRender()
        }

        /// Starts a level change that holds the photo under `point`. A running change goes on with the photo
        /// that it holds.
        private func beginZoom(holding point: CGPoint) -> Bool {
            if zoom != nil { return true }
            guard let context = currentGridContext() else { return false }
            let width = bounds.width
            let scrollY = scrollView.clampedVerticalOffset(scrollView.contentOffset.y)
            zoom = GridZoomSession(
                engine: context.engine, bounds: { _ in GridRenderBounds(fullWidth: width) },
                viewportHeight: bounds.height, minimumScrollY: scrollView.verticalOffsetRange.lowerBound,
                bottomInset: scrollView.adjustedContentInset.bottom,
                start: GridZoomState(level: context.level, columnPhase: committedPhase, scrollY: scrollY),
                anchor: point, preferredMode: displayMode, reduceMotion: reducesGridMotion)
            guard zoom != nil else { return false }
            swipeSelection.cancel()
            zoomActions.isBlocked = true
            zoomLockedOffsetY = scrollY
            userHasScrolledTimeline = true
            requestRender()
            return true
        }

        /// Adopts the settled grid of the level that the level change ends on. The session draws until it rests
        /// there.
        private func commitZoom() {
            guard let target = zoom?.targetLevel, let state = zoom?.state(forLevel: target) else { return }
            committedPhase = state.columnPhase
            if state.level != currentGridContext()?.level { adoptZoomedLevel(state.level) }
            if zoom?.isSettled == true { endZoom() } else { zoomLockedOffsetY = state.scrollY }
            refreshContentSize()
            isApplyingProgrammaticScroll = true
            scrollView.setContentOffset(
                CGPoint(x: 0, y: scrollView.clampedVerticalOffset(state.scrollY)), animated: false)
            isApplyingProgrammaticScroll = false
            requestRender()
        }

        /// Drops a running level change at once. The committed level stays.
        func endZoom() {
            zoom = nil
            pendingZoomWarm = []
            pinchBase = nil
            zoomLockedOffsetY = nil
            setPinchInputActive(false)
        }
    }
#endif
