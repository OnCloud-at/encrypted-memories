import CoreGraphics

/// The space that a host area takes above the first row of a grid, such as the On This Day memories, and its move
/// to a new height. The grid adds `current` to its layout origin and keeps its scroll offset, so the visible rows move
/// down with the area and return to the same place when it closes. Both platform grid hosts use it.
public struct GridTopAccessoryMotion: Equatable, Sendable {
    /// The height the area ends at.
    public private(set) var target: CGFloat = 0
    /// The height the layout holds now.
    public private(set) var current: CGFloat = 0
    private var from: CGFloat = 0
    private var start: Double = 0
    private var duration: Double = 0

    public init() {}

    /// True while `current` moves towards `target`.
    public var isMoving: Bool { current != target }

    /// Starts a move to `height` from the current height. A duration of zero takes the height at once. Returns false
    /// when the target stays the same.
    /// `duration` and `now` are in seconds.
    public mutating func move(to height: CGFloat, duration: Double, now: Double) -> Bool {
        let height = max(0, height)
        guard height != target else { return false }
        target = height
        from = current
        start = now
        self.duration = duration
        if duration <= 0 { current = height }
        return true
    }

    /// The height at `now`, eased out over the move's duration.
    @discardableResult
    public mutating func advance(to now: Double) -> CGFloat {
        guard isMoving else { return current }
        let progress = duration > 0 ? min(1, max(0, (now - start) / duration)) : 1
        let remaining = 1 - progress
        let eased = 1 - remaining * remaining * remaining
        current = progress >= 1 ? target : from + (target - from) * eased
        return current
    }

    /// Ends the move at its target, for example before a jump that replaces the viewport.
    public mutating func finish() {
        current = target
    }
}
