import CoreGraphics
import Foundation
import SwiftUI

/// Where a drag starts in a year stack decides what it does, for iPhone, iPad, iPhone Duo and a mouse on the Mac:
/// - on the shown card (the thumbnail zone, while at least `minimumVisibleShare` of it shows) a horizontal drag always
///   changes the photo, at any speed and length: to the left the next photo, to the right the previous one; a
///   vertical flick longer than `OnThisDayMotion.flickDistance` changes it, too (up the next one);
/// - on the year's title, its counter row and the gaps around the cards (the text zone) the year row's own scroll view
///   takes the drag and scrolls the years.
/// The zones do not overlap, and each has one recognizer, so no two gestures compete for a touch. A two-finger trackpad
/// swipe on the Mac is a scroll, not a drag, and always scrolls the row.
public enum OnThisDaySwipe: Equatable, Sendable {
    /// The zone where a drag starts.
    public enum Zone: Equatable, Sendable {
        case thumbnail
        case text
    }

    /// Change the shown photo by this step: +1 the next photo, -1 the previous one.
    case photo(step: Int)
    /// Nothing changes.
    case none

    /// A drag counts as horizontal up to this angle, in degrees, off the horizontal; a real finger drags diagonally.
    public static let horizontalToleranceDegrees: Double = 35
    /// A card is a thumbnail zone only while at least this share of its width shows in the year row. The thin strip of
    /// a stack that peeks in at an edge belongs to the text zone, so a drag there scrolls the years.
    public static let minimumVisibleShare: Double = 0.6

    /// The zone of a card of which `visibleShare` of its width shows in the year row.
    public static func zone(cardVisibleShare visibleShare: Double) -> Zone {
        visibleShare >= minimumVisibleShare ? .thumbnail : .text
    }

    /// Whether a touch at `point`, in the shown card's own coordinates, starts on a card of side `side`: on its shape
    /// grown by `OnThisDayMotion.cardTouchSlop`, the thumbnail zone. SwiftUI also hands a touch near a gesture to it,
    /// so the card's recognizer asks this first; a touch beside the card, in the gap or on the year's text, belongs to
    /// the text zone and scrolls the years.
    public static func startsOnCard(_ point: CGPoint, side: CGFloat) -> Bool {
        let slop = OnThisDayMotion.cardTouchSlop
        let zone = CGRect(x: 0, y: 0, width: side, height: side).insetBy(dx: -slop, dy: -slop)
        return OnThisDayMotion.cardShape.path(in: zone).contains(point)
    }

    /// The share of `card`'s width that lies inside `visible`, both in one coordinate space.
    public static func visibleShare(of card: CGRect, in visible: CGRect) -> Double {
        guard card.width > 0 else { return 0 }
        let overlap = card.intersection(visible)
        guard !overlap.isNull else { return 0 }
        return Double(overlap.width / card.width)
    }

    /// Whether a drag that moved by `translation` counts as horizontal.
    public static func isHorizontal(_ translation: CGSize) -> Bool {
        let dx = abs(Double(translation.width))
        let dy = abs(Double(translation.height))
        guard dx > 0 || dy > 0 else { return false }
        return atan2(dy, dx) * 180 / .pi <= horizontalToleranceDegrees
    }

    /// Whether a scroll view takes a drag that moved by `translation` as vertical: steeper than 45 degrees. While the
    /// area is capped and scrolls vertically, the card leaves such a drag to the area and keeps every other one.
    public static func scrollsVertically(_ translation: CGSize) -> Bool {
        abs(translation.height) > abs(translation.width)
    }

    /// Whether a drag on the shown card that moved by `translation` changes the photo by its horizontal direction, and
    /// the card follows it: up to `horizontalToleranceDegrees` off the horizontal, and while the area scrolls
    /// vertically every drag that the area leaves to the card.
    public static func movesSideways(_ translation: CGSize, areaScrolls: Bool) -> Bool {
        guard translation.width != 0 else { return false }
        return areaScrolls ? !scrollsVertically(translation) : isHorizontal(translation)
    }

    /// What a drag that started on the shown card and moved by `translation` does. While the area scrolls vertically
    /// (`areaScrolls`), a vertical drag belongs to the area and never reaches the card.
    public static func action(translation: CGSize, areaScrolls: Bool) -> OnThisDaySwipe {
        if movesSideways(translation, areaScrolls: areaScrolls) {
            // To the left shows what follows.
            return .photo(step: translation.width < 0 ? 1 : -1)
        }
        guard !areaScrolls, abs(translation.height) > OnThisDayMotion.flickDistance else { return .none }
        return .photo(step: translation.height < 0 ? 1 : -1)
    }
}

/// When a stack gives haptic feedback. Only what a person does gives feedback; a change that the app makes itself, such
/// as a new library or a reset, gives none. The iOS host plays the system feedback for the event; the Mac plays none.
public enum OnThisDayHaptic: Equatable, Sendable {
    /// The shown photo changed.
    case cardChanged
    /// The person asked for a photo beyond the first or the last one of the stack.
    case reachedStackEnd
    /// The person scrolled the year row to another stack.
    case yearsScrolledToStack

    /// The feedback for a person's request to show the photo at `requested` in a stack of `count` photos that showed
    /// `shown`. Nil when nothing changes and no end was reached.
    public static func forPhotoRequest(shown: Int, requested: Int, count: Int) -> OnThisDayHaptic? {
        guard requested != shown else { return nil }
        guard (0..<count).contains(requested) else { return .reachedStackEnd }
        return .cardChanged
    }

    /// The feedback when a person's scroll of the year row comes to rest on the stack `to` after it started on the
    /// stack `from`. Nil when it rests where it started, and when either stack is unknown.
    public static func forYearsScroll(from: String?, to: String?) -> OnThisDayHaptic? {
        guard let from, let to, from != to else { return nil }
        return .yearsScrolledToStack
    }
}

/// How much of the shown card a person sees: the part inside the year row beside what covers it
/// (`OnThisDayRowInsets`), and inside the area while it scrolls vertically. This one measure decides the card's zone
/// (the share of its width, `OnThisDaySwipe.zone(cardVisibleShare:)`) and whether its video keeps playing (the share of
/// its area, both axes, at least `OnThisDayMotion.playbackVisibleFraction`).
struct OnThisDayCardVisibility: Equatable {
    let zone: OnThisDaySwipe.Zone
    let keepsVideo: Bool

    /// - Parameters:
    ///   - card: the card's rectangle.
    ///   - row: the visible rectangle of the year row, or nil outside a row.
    ///   - area: the visible rectangle of the area's vertical scroll view, or nil.
    ///   - insets: what covers the row at its edges.
    ///   All rectangles are in one coordinate space.
    init(card: CGRect, row: CGRect?, area: CGRect?, insets: OnThisDayRowInsets) {
        var visible = row.map(insets.uncovered) ?? card
        if let area { visible = visible.intersection(area) }
        zone = OnThisDaySwipe.zone(cardVisibleShare: OnThisDaySwipe.visibleShare(of: card, in: visible))
        let overlap = card.intersection(visible)
        let cardArea = card.width * card.height
        let shownArea = overlap.isNull ? 0 : overlap.width * overlap.height
        keepsVideo = cardArea > 0 && Double(shownArea / cardArea) >= OnThisDayMotion.playbackVisibleFraction
    }
}
