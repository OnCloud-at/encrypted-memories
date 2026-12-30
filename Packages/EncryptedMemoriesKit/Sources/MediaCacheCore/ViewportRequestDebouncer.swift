import Foundation
import PhotosCore

/// Coalesces per-frame viewport thumbnail requests into a single enqueue once the viewport has been
/// stable for a short window (~100 ms). During a fast scroll the visible set changes every frame; without
/// this, the visible set would be re-enqueued/reprioritised dozens of times per second. This emits the
/// settled set exactly once per stable viewport so a visible-priority fetch interrupts the background
/// crawl after the scroll comes to rest - matching Apple Photos, where thumbnails fill in when you stop.
///
/// Pure policy: the caller supplies `now` (monotonic seconds), so it is fully deterministic and unit
/// testable with no timers. Thread-safe (NSLock) because the render path and the settle check may touch
/// it from different threads.
public final class ViewportRequestDebouncer: @unchecked Sendable {
    private let lock = NSLock()
    private let window: TimeInterval
    private var pending: [ThumbnailRequest]?
    private var lastChangeAt: TimeInterval = 0
    private var unflushed = false

    /// - Parameter window: how long the viewport must stay unchanged before its set is emitted.
    public init(window: TimeInterval = 0.1) {
        self.window = window
    }

    public var settleWindow: TimeInterval { window }

    /// Record the latest visible set. Resets the settle timer only when the set actually changed, so a
    /// stationary viewport (same set every frame) is allowed to settle and emit.
    public func note(_ requests: [ThumbnailRequest], at now: TimeInterval) {
        lock.withLock {
            guard requests != pending else { return }  // Repeated requests keep settling without resetting the timer.
            pending = requests
            lastChangeAt = now
            unflushed = true
        }
    }

    /// Returns the settled set to enqueue exactly once, or `nil` if the viewport has not been stable for
    /// `window` seconds yet, or the current settled set was already emitted.
    public func flushIfStable(at now: TimeInterval) -> [ThumbnailRequest]? {
        lock.withLock {
            guard unflushed, now - lastChangeAt >= window else { return nil }
            unflushed = false
            return pending
        }
    }

    /// True when there is a noted set that has not yet been emitted (settled or still settling). The caller
    /// uses this - not its own per-frame queue - to decide whether to re-arm the settle check, so a fast
    /// scroll's final viewport still gets emitted after the scroll stops.
    public func hasPendingUnflushed() -> Bool {
        lock.withLock { unflushed }
    }
}
