import CoreGraphics
import SwiftUI

/// Every tunable number of the On This Day area, in one place for iPhone, iPad, iPhone Duo and Mac.
public enum OnThisDayMotion {
    // MARK: Area

    /// How long the area takes to open and close. The library below moves its rows over the same time.
    public static let areaDuration: TimeInterval = 0.38
    /// The spring that opens and closes the area. Reduce Motion replaces it with no animation.
    public static let areaAnimation = Animation.smooth(duration: areaDuration, extraBounce: 0.04)
    /// Space between the top bar and the area.
    public static let areaTopPadding: CGFloat = 8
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
    public static let cardCornerRadius: CGFloat = 14
    /// Cards drawn behind the shown card. More photos stay in the count, not in the drawing.
    public static let visibleCardsBehind = 2
    /// Offset of each card behind the shown one.
    public static let cardBehindOffset = CGSize(width: 7, height: -7)
    /// Rotation of each card behind the shown one, alternating in sign.
    public static let cardBehindRotationDegrees: Double = 2.5
    public static let cardBehindScaleStep: CGFloat = 0.035
    public static let cardBehindOpacityStep: Double = 0.18
    /// The animation of the next card moving to the front.
    public static let cardChangeAnimation = Animation.snappy(duration: 0.28)
    /// A vertical flick on the shown card longer than this changes the card. Horizontal drags scroll the years.
    public static let flickDistance: CGFloat = 36

    // MARK: Calendar control

    /// The calendar control bounces once per day while unseen memories exist. Set to false to turn it off.
    public static let attentionBounceIsEnabled = true

    // MARK: Show in Library

    /// How long the revealed photo stays marked in the library.
    public static let revealHighlightDuration: Duration = .milliseconds(1_400)
    public static let revealHighlightLineWidth: CGFloat = 3
    /// The pause before the mark appears, so the library has drawn the revealed row.
    public static let revealHighlightDelay: Duration = .milliseconds(120)
}
