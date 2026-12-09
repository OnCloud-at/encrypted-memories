import Foundation

/// Time-aware hysteresis over `BackupStatusPresentation` so the backup row reads calmly (#1769).
///
/// The status splits into visible states and background steps. A background step (`isBackgroundStep`:
/// scanning, checking) changes the headline only after it ran without a break for `backgroundVisibleAfter`;
/// a visible state that returns within that time resets the run, so the headline never changed - also when
/// the previous state was uploading with its count. Once a background run is visible, the next background
/// headline still dwells `dwell`, so the row switches text at most about once a second.
///
/// Pause, waiting, finished and problem states apply at once, so nothing important is delayed, and leaving
/// the paused state applies at once too: the pause is the person's own state. An active visible state
/// (uploading) behind an already-visible background headline still waits at most `dwell`. Entering active
/// from a resting state waits for `activeEntryDelay`: a short pass without work never swaps the resting icon
/// for the spinning one and back.
///
/// While a headline is held back, numeric progress (count, remaining, speed, fraction) passes through
/// immediately, except for a shrinking denominator: stale queue rows are removed while their sources are
/// checked, so that total waits for a short quiet period and then updates once instead of counting down every
/// second.
///
/// It is a pure value type driven by an injected clock: the caller feeds each incoming presentation
/// via `ingest(_:now:)`, renders `Decision.display`, and - when `Decision.wakeAt` is non-nil -
/// schedules one `wake(now:)` at that time to apply a deferred switch. No repeating timer is used.
public struct BackupStatusStabilizer: Sendable {
    public struct Decision: Sendable, Equatable {
        /// The presentation to show right now.
        public var display: BackupStatusPresentation
        /// If non-nil, the caller should call `wake(now:)` once at this instant to apply a subtitle
        /// change that is currently being held back. nil = nothing pending.
        public var wakeAt: Date?
    }

    /// Minimum time a displayed headline stays put before a different background headline may replace it.
    public let dwell: TimeInterval
    /// Quiet period required before a decreasing active backup total becomes visible.
    public let denominatorDwell: TimeInterval
    /// How long an active status must last before it replaces a resting one on screen.
    public let activeEntryDelay: TimeInterval
    /// How long a background step must run without a break before its headline may become visible.
    public let backgroundVisibleAfter: TimeInterval

    private var displayed: BackupStatusPresentation?
    private var latestIncoming: BackupStatusPresentation?
    /// When the currently-displayed active subtitle was last applied.
    private var subtitleAppliedAt: Date?
    private var pendingDenominator: Int?
    private var denominatorDueAt: Date?
    /// When the active status that waits to replace the resting one arrived first.
    private var activeRequestedAt: Date?
    /// When the current uninterrupted run of background steps started; nil while a visible state is incoming.
    private var backgroundRunStartedAt: Date?

    public init(
        dwell: TimeInterval = 1.2,
        denominatorDwell: TimeInterval = 2.5,
        activeEntryDelay: TimeInterval = 1.0,
        backgroundVisibleAfter: TimeInterval = 2.5
    ) {
        self.dwell = max(0, dwell)
        self.denominatorDwell = max(0, denominatorDwell)
        self.activeEntryDelay = max(0, activeEntryDelay)
        self.backgroundVisibleAfter = max(0, backgroundVisibleAfter)
    }

    /// Feed the newest presentation and get what to display now.
    public mutating func ingest(_ incoming: BackupStatusPresentation, now: Date) -> Decision {
        latestIncoming = incoming
        return evaluate(now: now)
    }

    /// Re-evaluate a previously-held switch (call once at the `wakeAt` the last decision returned).
    public mutating func wake(now: Date) -> Decision {
        evaluate(now: now)
    }

    /// Ends a pending entry into the active state and a pending background run without changing the display.
    /// A caller that drops its scheduled wake calls it, so a later active status waits the full
    /// `activeEntryDelay` and a later background step the full `backgroundVisibleAfter` again instead of
    /// reusing an old start.
    public mutating func cancelPendingEntry() {
        activeRequestedAt = nil
        backgroundRunStartedAt = nil
    }

    /// The presentation currently on screen, if any (nil before the first ingest).
    public var current: BackupStatusPresentation? { displayed }

    private mutating func evaluate(now: Date) -> Decision {
        guard let incoming = latestIncoming else {
            return Decision(display: displayed ?? Self.restingIdle, wakeAt: nil)
        }
        guard let current = displayed else {
            apply(incoming, at: now)
            return Decision(display: incoming, wakeAt: nil)
        }

        // Leaving the paused state applies at once: the pause is the person's own state, so the first
        // status after Resume never waits behind "Paused".
        if current.accessory == .paused {
            activeRequestedAt = nil
            backgroundRunStartedAt = nil
            clearPendingDenominator()
            apply(incoming, at: now)
            return Decision(display: incoming, wakeAt: nil)
        }

        // A background step never replaces the headline on its own: it must run without a break for
        // `backgroundVisibleAfter` first. A visible state ends that run, so a short step never shows.
        if incoming.isBackgroundStep {
            return evaluateBackground(incoming, current: current, now: now)
        }
        backgroundRunStartedAt = nil

        // A resting status stays until the active one has lasted `activeEntryDelay`; a newer active status keeps the
        // start of that wait. A status that rests again before then ends the wait without a visible change.
        if incoming.isActive && !current.isActive {
            let requestedAt = activeRequestedAt ?? now
            activeRequestedAt = requestedAt
            let due = requestedAt.addingTimeInterval(activeEntryDelay)
            if now < due { return Decision(display: current, wakeAt: due) }
        }
        activeRequestedAt = nil

        // Any other structural change - entering active after the entry delay, leaving active, or any non-active
        // target (completed, paused, waiting, attention, idle) - applies at once.
        if !incoming.isActive || !current.isActive || incoming.photoTotalIsKnown != current.photoTotalIsKnown {
            clearPendingDenominator()
            apply(incoming, at: now)
            return Decision(display: incoming, wakeAt: nil)
        }

        // Both active and the calm subtitle is unchanged: let numbers/progress through immediately.
        if Self.sameSubtitle(current, incoming) {
            return applyActiveNumbers(incoming, over: current, now: now)
        }

        // Both active but the subtitle differs: hold the current coherent presentation until the
        // dwell elapses, so the visible text switches at most once per `dwell`.
        let due = (subtitleAppliedAt ?? now).addingTimeInterval(dwell)
        if now >= due {
            subtitleAppliedAt = now
            return applyActiveNumbers(incoming, over: current, now: now)
        }
        let numeric = applyActiveNumbers(current, over: current, now: now, latestTotal: incoming.total)
        return Decision(display: numeric.display, wakeAt: Self.earlier(due, numeric.wakeAt))
    }

    /// A background step becomes the headline only after its run lasted `backgroundVisibleAfter` without a
    /// visible state in between. Until then the current headline stays, while the count and the progress
    /// bar keep moving live from the incoming status.
    private mutating func evaluateBackground(
        _ incoming: BackupStatusPresentation,
        current: BackupStatusPresentation,
        now: Date
    ) -> Decision {
        // Same headline and icon: numbers/progress pass through immediately.
        if Self.sameSubtitle(current, incoming) {
            return applyActiveNumbers(incoming, over: current, now: now)
        }

        let runStartedAt = backgroundRunStartedAt ?? now
        backgroundRunStartedAt = runStartedAt
        let visibleDue = runStartedAt.addingTimeInterval(backgroundVisibleAfter)
        // Inside an already-visible background run, the next background headline still dwells.
        let dwellDue = current.isBackgroundStep ? (subtitleAppliedAt ?? now).addingTimeInterval(dwell) : nil

        let dwellElapsed = dwellDue.map { now >= $0 } ?? true
        if now >= visibleDue && dwellElapsed {
            clearPendingDenominator()
            apply(incoming, at: now)
            subtitleAppliedAt = now
            return Decision(display: incoming, wakeAt: nil)
        }

        var nextWake: Date?
        if now < visibleDue { nextWake = visibleDue }
        if let dwellDue, now < dwellDue { nextWake = Self.earlier(nextWake, dwellDue) }

        // Hold the whole current presentation - headline, icon, detail fields and total all stay - and
        // take over only the live numbers and the knowledge gate that shows them.
        var held = current
        held.backedUp = incoming.backedUp
        held.remainingCount = incoming.remainingCount
        held.uploadSpeedBytesPerSecond = incoming.uploadSpeedBytesPerSecond
        held.progressFraction = incoming.progressFraction
        held.photoTotalIsKnown = incoming.photoTotalIsKnown
        let numeric = applyActiveNumbers(held, over: current, now: now, latestTotal: incoming.total)
        return Decision(display: numeric.display, wakeAt: Self.earlier(nextWake, numeric.wakeAt))
    }

    /// Applies same-phase numeric progress immediately while coalescing only a shrinking total. The
    /// queue total may legitimately fall as missing/stale sources are removed; resetting the deadline
    /// for each new value makes the UI wait for quiet and then publish one final denominator.
    private mutating func applyActiveNumbers(
        _ candidate: BackupStatusPresentation,
        over current: BackupStatusPresentation,
        now: Date,
        latestTotal: Int? = nil
    ) -> Decision {
        let targetTotal = latestTotal ?? candidate.total
        var output = candidate

        guard targetTotal > 0, targetTotal < current.total else {
            clearPendingDenominator()
            displayed = output
            return Decision(display: output, wakeAt: nil)
        }

        if pendingDenominator != targetTotal {
            pendingDenominator = targetTotal
            denominatorDueAt = now.addingTimeInterval(denominatorDwell)
        }
        if let due = denominatorDueAt, now < due {
            output.total = current.total
            displayed = output
            return Decision(display: output, wakeAt: due)
        }

        output.total = targetTotal
        clearPendingDenominator()
        displayed = output
        return Decision(display: output, wakeAt: nil)
    }

    private mutating func apply(_ presentation: BackupStatusPresentation, at now: Date) {
        displayed = presentation
        subtitleAppliedAt = presentation.isActive ? now : nil
    }

    private mutating func clearPendingDenominator() {
        pendingDenominator = nil
        denominatorDueAt = nil
    }

    private static func earlier(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case (let lhs?, let rhs?): min(lhs, rhs)
        case (let lhs?, nil): lhs
        case (nil, let rhs?): rhs
        case (nil, nil): nil
        }
    }

    private static func sameSubtitle(_ a: BackupStatusPresentation, _ b: BackupStatusPresentation) -> Bool {
        // Dwell on the phase (headline) + icon; the numeric subtitle and upload percentage within an
        // unchanged phase pass through immediately (they advance on their own).
        a.headlineKey == b.headlineKey && a.accessory == b.accessory
    }

    private static let restingIdle = BackupStatusPresentation(BackupStatus())
}
