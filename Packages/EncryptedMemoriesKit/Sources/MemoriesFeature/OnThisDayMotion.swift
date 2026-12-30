import CoreGraphics
import SwiftUI

/// Every tunable number of the On This Day area, in one place for iPhone, iPad, iPhone Duo and Mac.
public enum OnThisDayMotion {
    // MARK: Area

    /// How long the area takes to open and close. The library below moves its rows over the same time.
    public static let areaDuration: TimeInterval = 0.38
    /// The curve that opens and closes the area: the ease-out cubic of `GridTopAccessoryMotion`, so the area and
    /// the library rows below it move as one. Reduce Motion replaces it with no animation.
    public static let areaAnimation = Animation.timingCurve(0.33, 1, 0.68, 1, duration: areaDuration)
    /// Space between the top bar and the area.
    public static let areaTopPadding: CGFloat = 8
    /// The largest share of the library's height that the area takes. Taller content, for example at the largest
    /// text sizes, in landscape or on the outer display of iPhone Duo, scrolls inside the area.
    public static let areaMaxHeightFraction: CGFloat = 0.6
    /// How long "No longer in your library" stays.
    public static let noticeDuration: Duration = .seconds(3)

    /// The animation of every opening and closing of the area, or none under Reduce Motion.
    public static func areaAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : areaAnimation
    }
    /// Space between the area and the first row of the library.
    public static let areaBottomPadding: CGFloat = 12
    /// Space between two year stacks.
    public static let stackSpacing: CGFloat = 20
    /// Leading and trailing margin of the stack row, so the next year visibly continues.
    public static let rowMargin: CGFloat = 20

    // MARK: Stack

    /// Side of the shown card at the default text size. It scales with Dynamic Type.
    public static let cardSide: CGFloat = 148
    /// The largest card side at the largest text sizes, so the open area leaves room for the library on the short
    /// outer display of iPhone Duo. The labels below the card keep growing.
    public static let cardSideLimit: CGFloat = 210
    /// At the standard scales the card grows with the row. At higher scales further growth requires enough pixels.
    static func cardSide(availableWidth: CGFloat, displayScale: CGFloat, thumbnailPixels: CGFloat) -> CGFloat {
        let target = min(cardSideLimit, max(cardSide, availableWidth / 4.5))
        guard displayScale > 2 else { return target }
        return min(target, max(cardSide, thumbnailPixels / displayScale))
    }

    /// The share of the area's largest height that a card may take, so a short area (landscape, the outer display of
    /// iPhone Duo, large text) still shows the card with its label and controls.
    public static let cardShareOfArea: CGFloat = 0.5
    /// The smallest card side that this share may lead to.
    public static let cardSideFloor: CGFloat = 96
    /// The width that the label, the pager and Show in Library of a stack need at the default text size. It grows
    /// with Dynamic Type, so large text wraps by words, not by syllables.
    public static let stackTextWidth: CGFloat = 120
    public static let cardCornerRadius: CGFloat = 14
    /// The one shape of a card: its photo, its playing video and its touch area.
    static let cardShape = RoundedRectangle(cornerRadius: cardCornerRadius)
    /// Cards drawn behind the shown card. More photos stay in the count, not in the drawing.
    public static let visibleCardsBehind = 2
    /// Offset of each card behind the shown one.
    public static let cardBehindOffset = CGSize(width: 7, height: -7)
    /// Rotation of each card behind the shown one, alternating in sign.
    public static let cardBehindRotationDegrees: Double = 2.5
    public static let cardBehindScaleStep: CGFloat = 0.035
    public static let cardBehindOpacityStep: Double = 0.18
    /// The share of a playing card that must stay visible; a card that scrolls further out stops its video.
    public static let playbackVisibleFraction: Double = 0.5
    /// The animation of the next card moving to the front.
    public static let cardChangeAnimation = Animation.snappy(duration: 0.28)
    /// A vertical flick on the shown card longer than this changes the card (OnThisDaySwipe).
    public static let flickDistance: CGFloat = 36
    /// A drag on the shown card starts after this distance; a shorter touch is a tap that opens the viewer. A quick
    /// flick that lifts the finger before the drag begins counts from this distance, too.
    public static let cardDragMinimumDistance: CGFloat = 10
    /// The share of a horizontal drag that the shown card follows, as the only cue while the drag lasts.
    public static let cardDragFollowShare: CGFloat = 0.3
    /// The thumbnail zone reaches this far beyond the card, so a real finger finds it every time. It stays clear of the
    /// year's title below the card.
    public static let cardTouchSlop: CGFloat = 6

    // MARK: Calendar control

    /// The calendar control bounces once per day while unseen memories exist. Set to false to turn it off.
    public static let attentionBounceIsEnabled = true

    // MARK: Show in Library

    /// How long the revealed photo stays marked in the library.
    public static let revealHighlightDuration: Duration = .milliseconds(1_400)
    public static let revealHighlightLineWidth: CGFloat = 3
    /// The pause before the mark appears, so the library has drawn the revealed row.
    public static let revealHighlightDelay: Duration = .milliseconds(120)
    /// How often the mark reads the tile's frame again, so it stays on the tile while the library moves.
    public static let revealHighlightFollowInterval: Duration = .milliseconds(16)
}
