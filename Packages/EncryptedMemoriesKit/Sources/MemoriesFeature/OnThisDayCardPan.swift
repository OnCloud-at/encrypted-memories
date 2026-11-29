import SwiftUI

/// The one recognizer for a drag that starts on a card. On iOS it is a pan that the scroll views wait for, so the year
/// row's native pan never starts on a thumbnail; while the area scrolls vertically at large text, a vertical drag on the
/// card goes to the area. On the Mac a mouse drag does not scroll, so a plain drag gesture serves.
struct OnThisDayCardSwipe: ViewModifier {
    /// The card is a thumbnail zone now; a card that only peeks in at an edge is not, and a drag on it scrolls the row.
    let isThumbnailZone: Bool
    let allowsVertical: Bool
    let onChanged: (CGSize) -> Void
    let onEnded: (CGSize) -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
            content.gesture(
                OnThisDayCardPan(
                    isThumbnailZone: isThumbnailZone, allowsVertical: allowsVertical, onChanged: onChanged,
                    onEnded: onEnded))
        #else
            content.gesture(
                DragGesture(minimumDistance: OnThisDayMotion.cardDragMinimumDistance)
                    .onChanged { onChanged($0.translation) }
                    .onEnded { onEnded($0.translation) },
                isEnabled: isThumbnailZone)
        #endif
    }
}

#if os(iOS)
    import SwiftUI
    import UIKit

    /// The one recognizer of the thumbnail zone on iOS. The scroll views around the card wait for it to fail
    /// (`UIGestureRecognizerDelegate.gestureRecognizer(_:shouldBeRequiredToFailBy:)`), so the year row's native pan
    /// never starts on a thumbnail. It begins for a horizontal drag (OnThisDaySwipe.isHorizontal), and for a vertical one
    /// only when `allowsVertical` is true; otherwise it fails, and the vertical drag scrolls the area.
    struct OnThisDayCardPan: UIGestureRecognizerRepresentable {
        let isThumbnailZone: Bool
        let allowsVertical: Bool
        let onChanged: (CGSize) -> Void
        let onEnded: (CGSize) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
            Coordinator(isThumbnailZone: isThumbnailZone, allowsVertical: allowsVertical)
        }

        func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
            let pan = UIPanGestureRecognizer()
            pan.maximumNumberOfTouches = 1
            pan.delegate = context.coordinator
            return pan
        }

        func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
            context.coordinator.isThumbnailZone = isThumbnailZone
            context.coordinator.allowsVertical = allowsVertical
        }

        func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
            let point = recognizer.translation(in: recognizer.view)
            let translation = CGSize(width: point.x, height: point.y)
            switch recognizer.state {
            case .changed: onChanged(translation)
            case .ended: onEnded(translation)
            case .cancelled, .failed: onChanged(.zero)
            default: break
            }
        }

        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            var isThumbnailZone: Bool
            var allowsVertical: Bool

            init(isThumbnailZone: Bool, allowsVertical: Bool) {
                self.isThumbnailZone = isThumbnailZone
                self.allowsVertical = allowsVertical
            }

            /// Decided when the touch begins: a card that only peeks in fails at once, so the row scrolls.
            func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
                guard isThumbnailZone else { return false }
                guard !allowsVertical, let pan = recognizer as? UIPanGestureRecognizer else { return true }
                let moved = pan.translation(in: pan.view)
                let direction = moved == .zero ? pan.velocity(in: pan.view) : moved
                return OnThisDaySwipe.isHorizontal(CGSize(width: direction.x, height: direction.y))
            }

            func gestureRecognizer(
                _ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
            ) -> Bool {
                other.view is UIScrollView
            }
        }
    }
#endif
