import Foundation

/// Time-aware hysteresis over `BackupStatusPresentation` so the backup row reads calmly (#1769).
///
/// The status splits into visible states and background steps. A background step (`isBackgroundStep`:
/// scanning, checking) changes the headline only after it ran without a break for `backgroundVisibleAfter`;
/// a visible state that returns within that time resets the run, so the headline never changed - also when
/// the previous state was uploading with its count. Once a background run is visible, the next background
/// headline still dwells `dwell`, so the row switches text at most about once a second.
///
/// Pause, waiting, finished and problem states apply at once, so nothing important is delayed. Leaving the
/// person's own pause applies at once too; a pause that the system causes (no network, a throttle limit of zero)
/// keeps the waits, because it can end and return within seconds. An active visible state (uploading) behind an
/// already-visible background headline still waits at most `dwell`. Entering active from a resting state waits
/// for `activeEntryDelay`: a short pass without work never swaps the resting icon for the spinning one and back.
/// A checking step with rows left, or a scan that reports more rows than the resting row knew, follows the same
/// entry wait, so a resting row such as "all backed up" never stays longer than `activeEntryDelay` once such work
/// is known. Rows that already wait (retry, network) are no new work: a re-scan of an unchanged library over a
/// waiting row takes the long delay. A step without known work
/// waits for `backgroundVisibleAfter` as long as it runs without a break; a visible state in between ends that run,
/// and the next step starts it again.
///
/// While a headline is held back, numeric progress (count, remaining, speed, fraction) passes through
/// immediately, except for a shrinking denominator: stale queue rows are removed while their sources are
/// checked, so that total waits for a short quiet period and then updates once instead of counting down every
/// second. A knowledge change (`photoTotalIsKnown`) updates those numbers and the bar at once too, but it
/// never skips the dwell of the headline. A held resting row never runs the denominator logic at all, so a
/// queue total cannot reach a photo-count row, and a held row never shows more backed up than its total.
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
        clearPendingDenominator()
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

        // Leaving the person's own pause applies at once, so the first status after Resume never waits behind
        // "Paused". A pause that the system causes (the network is away, a throttle limit of zero) can end and
        // return within seconds: it keeps every wait below, so "Paused" never flaps to a running state and back.
        if current.isUserPaused {
            apply(incoming, at: now)
            return Decision(display: incoming, wakeAt: nil)
        }

        // A background step never replaces the headline on its own: it must run without a break for
        // `backgroundVisibleAfter` first. A visible state ends that run, so a short step never shows. The one
        // exception is a step with known work (`hasKnownWork`) that follows a resting row: it takes the entry wait
        // below, so a resting row never claims "all backed up" for longer than `activeEntryDelay` once work is
        // known. A step without known work never starts that wait. A wait that already runs (an active status came
        // before, no resting status since) keeps its start across such a step: continuous activity is not a blip.
        if incoming.isBackgroundStep && !(incoming.hasKnownWork(over: current) && !current.isActive) {
            return evaluateBackground(incoming, current: current, now: now)
        }
        backgroundRunStartedAt = nil

        // A resting status stays until the active one has lasted `activeEntryDelay`; a newer active status keeps the
        // start of that wait. A status that rests again before then ends the wait without a visible change.
        if incoming.isActive && !current.isActive {
            let requestedAt = activeRequestedAt ?? now
            activeRequestedAt = requestedAt
            let due = requestedAt.addingTimeInterval(activeEntryDelay)
            if now < due {
                return Decision(display: current, wakeAt: due)
            }
        }
        activeRequestedAt = nil

        // Any other structural change - entering active after the entry delay, leaving active, or any non-active
        // target (completed, paused, waiting, attention, idle) - applies at once. A knowledge change
        // (photoTotalIsKnown) alone is not structural: it reaches the numbers and the bar through the paths
        // below, while the headline still dwells.
        if !incoming.isActive || !current.isActive {
            clearPendingDenominator()
            apply(incoming, at: now)
            return Decision(display: incoming, wakeAt: nil)
        }

        // Both active and the calm subtitle is unchanged: let numbers/progress through immediately.
        if Self.sameSubtitle(current, incoming) {
            return applyActiveNumbers(incoming, over: current, now: now)
        }

        // Both active but the subtitle differs: hold the headline until the dwell elapses, so the visible
        // text switches at most once per `dwell`; the live numbers and the bar follow meanwhile.
        let due = (subtitleAppliedAt ?? now).addingTimeInterval(dwell)
        if now >= due {
            subtitleAppliedAt = now
            return applyActiveNumbers(incoming, over: current, now: now)
        }
        let numeric = applyActiveNumbers(
            Self.heldPresentation(current, incoming), over: current, now: now, latestTotal: incoming.total)
        return Decision(display: numeric.display, wakeAt: Self.earlier(due, numeric.wakeAt))
    }

    /// A background step becomes the headline only after its run lasted `backgroundVisibleAfter` without a
    /// visible state in between; once one is visible, the dwell alone governs the next background headline.
    /// Until then the current headline stays, while the live numbers and the progress bar keep moving.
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
        let dwellDue = current.isBackgroundStep ? (subtitleAppliedAt ?? now).addingTimeInterval(dwell) : nil
        let dwellElapsed = dwellDue.map { now >= $0 } ?? true
        // The long delay guards the first background headline; once one is visible, the dwell alone governs.
        let canShow = current.isBackgroundStep ? dwellElapsed : now >= visibleDue

        if canShow {
            // The swap shows the incoming total; a total that waited for its quiet period must not outlive it.
            clearPendingDenominator()
            apply(incoming, at: now)
            subtitleAppliedAt = now
            return Decision(display: incoming, wakeAt: nil)
        }

        var nextWake: Date?
        if !current.isBackgroundStep && now < visibleDue { nextWake = visibleDue }
        if let dwellDue, now < dwellDue { nextWake = Self.earlier(nextWake, dwellDue) }

        if current.isActive {
            let numeric = applyActiveNumbers(
                Self.heldPresentation(current, incoming), over: current, now: now, latestTotal: incoming.total)
            return Decision(display: numeric.display, wakeAt: Self.earlier(nextWake, numeric.wakeAt))
        }
        // A resting row never runs the denominator logic: a parked queue total must not reach it.
        let held = Self.heldPresentation(current, incoming)
        displayed = held
        return Decision(display: held, wakeAt: nextWake)
    }

    /// The held row: the whole current presentation stays - headline, icon, detail fields - with the live
    /// numbers of the incoming status. A resting row keeps its own backed-up count and total, because those
    /// are photo counts, never queue rows; a queue-count row (an active one) takes the live count and a
    /// growing total at once (only a shrinking total waits for its quiet period in `applyActiveNumbers`).
    private static func heldPresentation(
        _ current: BackupStatusPresentation,
        _ incoming: BackupStatusPresentation
    ) -> BackupStatusPresentation {
        var held = current
        if current.isActive {
            held.backedUp = incoming.backedUp
            if incoming.total > current.total { held.total = incoming.total }
        }
        held.remainingCount = incoming.remainingCount
        // A scan reports no speed, though a drain can still upload beside it: the row keeps its last speed.
        if !incoming.isScanning { held.uploadSpeedBytesPerSecond = incoming.uploadSpeedBytesPerSecond }
        held.progressFraction = incoming.progressFraction
        held.photoTotalIsKnown = incoming.photoTotalIsKnown
        // The one place for the invariant: a held row never shows more backed up than its total.
        if held.total > 0 { held.backedUp = min(held.backedUp, held.total) }
        return held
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
