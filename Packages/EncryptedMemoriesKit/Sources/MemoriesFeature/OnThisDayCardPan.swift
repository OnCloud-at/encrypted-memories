import SwiftUI

/// The one recognizer for a drag that starts on a card. On iOS it is a pan that the scroll views wait for, so the year
/// row's native pan never starts on a thumbnail; while the area scrolls vertically at large text, a drag that the area
/// takes as vertical (`OnThisDaySwipe.scrollsVertically`) goes to the area. On the Mac a mouse drag never scrolls the
/// row or the area (a trackpad scroll does, and it is not a drag), so a plain drag gesture serves, and every drag on
/// the card follows the rules of an area that does not scroll (`areaTakesVerticalDrags`).
struct OnThisDayCardSwipe: ViewModifier {
    /// The card is a thumbnail zone now; a card that only peeks in at an edge is not, and a drag on it scrolls the row.
    let isThumbnailZone: Bool
    /// The side of the card; only a touch on it starts the card's drag (`OnThisDaySwipe.startsOnCard`).
    let cardSide: CGFloat
    let allowsVertical: Bool
    let onChanged: (CGSize) -> Void
    let onEnded: (CGSize) -> Void
    /// Whether the area, while it scrolls vertically (`areaScrolls`), takes a vertical drag that starts on a card. On
    /// iOS it does; on the Mac a mouse drag never scrolls the area, so the card keeps it as a vertical flick.
    static func areaTakesVerticalDrags(areaScrolls: Bool) -> Bool {
        #if os(iOS)
            areaScrolls
        #else
            false
        #endif
    }

    /// The way of a mouse drag while it lasts; it returns to zero when the drag ends or is cancelled, and so does the
    /// card's offset.
    @GestureState private var mouseDrag = CGSize.zero

    func body(content: Content) -> some View {
        #if os(iOS)
            content.gesture(
                OnThisDayCardPan(
                    isThumbnailZone: isThumbnailZone, cardSide: cardSide, allowsVertical: allowsVertical,
                    onChanged: onChanged, onEnded: onEnded))
        #else
            content
                .gesture(
                    DragGesture(minimumDistance: OnThisDayMotion.cardDragMinimumDistance)
                        .updating($mouseDrag) { value, drag, _ in
                            if OnThisDaySwipe.startsOnCard(value.startLocation, side: cardSide) {
                                drag = value.translation
                            }
                        }
                        .onEnded {
                            if OnThisDaySwipe.startsOnCard($0.startLocation, side: cardSide) { onEnded($0.translation) }
                        },
                    isEnabled: isThumbnailZone
                )
                .onChange(of: mouseDrag) { _, drag in onChanged(drag) }
        #endif
    }
}

#if os(iOS)
    // The subclass interface of UIKit, which lets the card's pan set its own state; it imports UIKit, too.
    import UIKit.UIGestureRecognizerSubclass

    /// The one recognizer of the thumbnail zone on iOS. The scroll views around the card wait for it to fail
    /// (`UIGestureRecognizerDelegate.gestureRecognizer(_:shouldBeRequiredToFailBy:)`), so the year row's native pan
    /// never starts on a thumbnail. While the area scrolls vertically (`allowsVertical` false) it fails for a drag that
    /// the area takes as vertical (OnThisDaySwipe.scrollsVertically), so the area scrolls; every other drag stays on
    /// the card.
    struct OnThisDayCardPan: UIGestureRecognizerRepresentable {
        let isThumbnailZone: Bool
        let cardSide: CGFloat
        let allowsVertical: Bool
        let onChanged: (CGSize) -> Void
        let onEnded: (CGSize) -> Void

        func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
            Coordinator(
                isThumbnailZone: isThumbnailZone, cardSide: cardSide, allowsVertical: allowsVertical,
                converter: converter)
        }

        func makeUIGestureRecognizer(context: Context) -> OnThisDayCardPanRecognizer {
            let pan = OnThisDayCardPanRecognizer()
            pan.maximumNumberOfTouches = 1
            pan.delegate = context.coordinator
            return pan
        }

        func updateUIGestureRecognizer(_ recognizer: OnThisDayCardPanRecognizer, context: Context) {
            context.coordinator.isThumbnailZone = isThumbnailZone
            context.coordinator.cardSide = cardSide
            context.coordinator.allowsVertical = allowsVertical
        }

        func handleUIGestureRecognizerAction(_ recognizer: OnThisDayCardPanRecognizer, context: Context) {
            let translation = recognizer.travelled
            switch recognizer.state {
            case .changed: onChanged(translation)
            case .ended: onEnded(translation)
            case .cancelled, .failed: onChanged(.zero)
            default: break
            }
        }

        final class Coordinator: NSObject, UIGestureRecognizerDelegate {
            var isThumbnailZone: Bool
            var cardSide: CGFloat
            var allowsVertical: Bool
            /// Converts a touch into the card's own coordinates.
            private let converter: UIGestureRecognizerRepresentableCoordinateSpaceConverter

            init(
                isThumbnailZone: Bool, cardSide: CGFloat, allowsVertical: Bool,
                converter: UIGestureRecognizerRepresentableCoordinateSpaceConverter
            ) {
                self.isThumbnailZone = isThumbnailZone
                self.cardSide = cardSide
                self.allowsVertical = allowsVertical
                self.converter = converter
            }

            /// Only a touch on a card of the thumbnail zone: SwiftUI also hands this recognizer a touch near the card,
            /// and the scroll views would then wait for it (`shouldBeRequiredToFailBy`) instead of scrolling the years.
            /// A card that only peeks in at an edge receives no touch at all, so the row scrolls at once.
            func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
                guard isThumbnailZone else { return false }
                let point = converter.convert(globalPoint: touch.location(in: nil))
                return OnThisDaySwipe.startsOnCard(point, side: cardSide)
            }

            /// Asked once the finger moved far enough for a pan: while the area scrolls vertically, a drag that the
            /// area takes as vertical is left to it.
            func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
                guard !allowsVertical, let pan = recognizer as? OnThisDayCardPanRecognizer else { return true }
                let moved = pan.travelled
                guard moved == .zero else { return !OnThisDaySwipe.scrollsVertically(moved) }
                let velocity = pan.velocity(in: pan.view)
                return !OnThisDaySwipe.scrollsVertically(CGSize(width: velocity.x, height: velocity.y))
            }

            func gestureRecognizer(
                _ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer
            ) -> Bool {
                other.view is UIScrollView
            }
        }
    }

    /// The pan of the thumbnail zone. It measures the drag from where the finger first touched the card: UIKit's own
    /// translation starts only where the pan begins, so a quick flick would lose most of its way. A flick can even lift
    /// the finger before the pan begins; then the pan ends with the flick's way, once the finger moved at least
    /// `OnThisDayMotion.cardDragMinimumDistance`, the same distance that starts a drag on the Mac.
    final class OnThisDayCardPanRecognizer: UIPanGestureRecognizer {
        private var start: CGPoint?

        /// The way of the finger since it touched the card.
        var travelled: CGSize {
            guard let start else { return .zero }
            let now = location(in: view)
            return CGSize(width: now.x - start.x, height: now.y - start.y)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if start == nil, let touch = touches.first { start = touch.location(in: view) }
            super.touchesBegan(touches, with: event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            if state == .possible, hypot(travelled.width, travelled.height) >= OnThisDayMotion.cardDragMinimumDistance {
                // The delegate still decides whether the flick may begin (its zone and direction).
                state = .ended
            }
            super.touchesEnded(touches, with: event)
        }

        override func reset() {
            super.reset()
            start = nil
        }
    }
#endif
