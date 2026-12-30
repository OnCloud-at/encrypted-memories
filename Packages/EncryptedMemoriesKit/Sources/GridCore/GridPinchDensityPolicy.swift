import CoreGraphics

/// Maps a cumulative pinch-gesture scale onto discrete grid density steps.
///
/// Shared policy for mapping a discrete pinch to level changes. The recognizer supplies cumulative scale;
/// this policy returns the number of ladder steps. Positive steps zoom in, and negative steps zoom out.
public enum GridPinchDensityPolicy {
    /// Finger-scale ratio worth one density step.
    public static let scaleRatioPerStep: CGFloat = 2.0

    /// Positive displacement zooms in. The session bounds the result against the active ladder.
    public static func continuousLevelDelta(pinchScale: CGFloat) -> CGFloat {
        guard pinchScale.isFinite, pinchScale > 0 else { return 0 }
        return log2(pinchScale) / log2(scaleRatioPerStep)
    }

    /// AppKit trackpad input: `NSEvent.magnification` accumulates additively (a running sum of per-event
    /// deltas, not a scale factor), so the macOS host maps it linearly - this much accumulated magnification
    /// is worth one density step. Lives beside the UIKit scale tuning so the two platform curves cannot
    /// drift apart unseen.
    public static let magnificationPerLevel: CGFloat = 0.42

    /// Continuous ladder displacement for a cumulative AppKit `magnification` sum. Positive means zoom IN
    /// (toward lower level ids), mirroring `continuousLevelDelta(pinchScale:)` for UIKit's multiplicative scale.
    public static func continuousLevelDelta(magnification: CGFloat) -> CGFloat {
        guard magnification.isFinite else { return 0 }
        return magnification / magnificationPerLevel
    }
}
