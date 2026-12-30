import CoreGraphics
import Foundation
import PhotosCore

/// The time source of the scroll date label. Production uses the monotonic system uptime; tests inject a manual
/// clock. `sleep(until:)` waits for an absolute instant, so a late registration cannot move the deadline.
public struct TimelineScrollDateLabelClock: Sendable {
    public let now: @Sendable () -> TimeInterval
    public let sleep: @Sendable (_ until: TimeInterval) async throws -> Void

    public init(
        now: @escaping @Sendable () -> TimeInterval,
        sleep: @escaping @Sendable (_ until: TimeInterval) async throws -> Void
    ) {
        self.now = now
        self.sleep = sleep
    }

    public static let system = TimelineScrollDateLabelClock(
        now: { ProcessInfo.processInfo.systemUptime },
        sleep: { deadline in
            let delay = deadline - ProcessInfo.processInfo.systemUptime
            if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        })
}

/// Shared state of one grid's scroll date label. The host forwards its content and viewport events and draws
/// `presentation`; this type owns the visibility policy, the month index build, the month lookup and the one pending
/// hide.
///
/// Scroll events only update numbers. The text is looked up only when the anchor photo leaves the current month.
/// At most one hide task waits at a time; a new deadline moves without a new task.
@MainActor
public final class TimelineScrollDateLabelController {
    public struct Presentation: Equatable, Sendable {
        public let isVisible: Bool
        /// The month and year of the anchor photo. It stays set while the label fades out.
        public let text: String?

        /// The shared duration for this visibility transition.
        public let fadeDuration: TimeInterval?

        public let slideDuration: TimeInterval?
        public let indicatorOffset: CGFloat

        public init(
            isVisible: Bool, text: String?, fadeDuration: TimeInterval?,
            slideDuration: TimeInterval? = nil, indicatorOffset: CGFloat = 0
        ) {
            self.isVisible = isVisible
            self.text = text
            self.fadeDuration = fadeDuration
            self.slideDuration = slideDuration
            self.indicatorOffset = indicatorOffset
        }

        public static let hidden = Presentation(isVisible: false, text: nil, fadeDuration: nil)
    }

    /// The period in view and the available year destinations for a library toolbar.
    public struct Navigation: Equatable, Sendable {
        public let month: String
        public let years: [TimelineScrollDateIndex.Year]
    }

    /// Called only when the month or the year destinations change, even while the scroll label is hidden.
    public var onDateNavigationChange: ((Navigation?) -> Void)?
    private var navigation: Navigation?

    /// Called with the new presentation whenever it changes.
    public var onChange: ((Presentation) -> Void)?
    /// Called when a newly built index is installed, so a host can prepare its text layout outside a scroll.
    public var onIndexInstalled: ((TimelineScrollDateIndex) -> Void)?
    public private(set) var presentation: Presentation = .hidden
    public private(set) var policy: TimelineScrollDateLabelPolicy
    public private(set) var index: TimelineScrollDateIndex?
    /// True after `retire()`: the host is gone.
    public private(set) var isRetired = false
    /// Hosts forward the native setting. Reduce Motion preserves visibility and text with no fade duration.
    public var reduceMotion = false {
        didSet {
            if reduceMotion != oldValue { publish() }
        }
    }

    private let clock: TimelineScrollDateLabelClock
    private let scheduler: TimelineScrollDateIndexScheduler
    private var classifier = TimelineScrollDateLabelInputClassifier()
    private var anchorFlatIndex: Int?
    private var month: TimelineScrollDateIndex.Month?
    private var lastMonthText: String?
    private var pendingYearJump: (start: Date, perform: (PhotoUID) -> Void)?
    private var hideTask: Task<Void, Never>?

    public init(
        clock: TimelineScrollDateLabelClock = .system, tuning: TimelineScrollDateLabelPolicy.Tuning = .standard,
        build: @escaping TimelineScrollDateIndexScheduler.Builder = TimelineScrollDateIndexScheduler.detachedBuild
    ) {
        self.clock = clock
        policy = TimelineScrollDateLabelPolicy(tuning: tuning)
        scheduler = TimelineScrollDateIndexScheduler(build: build)
        scheduler.onIndex = { [weak self] index, revision in
            guard let self, !isRetired, index != nil || revision == scheduler.revision else { return }
            setIndex(index)
            if let index { onIndexInstalled?(index) }
            if revision == scheduler.revision, let jump = pendingYearJump {
                pendingYearJump = nil
                if let uid = index?.firstPhoto(inYearStarting: jump.start) { jump.perform(uid) }
            }
        }
    }

    /// The host shows new items.
    ///
    /// - A refresh of the same list (`replacesList == false`, for example new photos during a library update) keeps the
    ///   current markers until the new ones are built, so a refresh during a scroll neither hides nor restarts the
    ///   label. For one build period an anchor below a newly inserted photo can name the month of its old position.
    /// - A replaced list (`replacesList == true`: another account, filter, search result or order) hides the label and
    ///   drops the old markers at once, so no month of the old list appears.
    public func updateContent(_ items: [PhotoItem], replacesList: Bool) {
        guard !isRetired else { return }
        if replacesList {
            // The running build is for the old list; it must not install its markers for the new one.
            clearContent()
        }
        scheduler.update(items: items)
    }

    /// The surface stopped showing dates (disabled, loading or failed): no markers and no label.
    public func clearContent() {
        pendingYearJump = nil
        scheduler.cancel()
        setIndex(nil)
    }

    /// Resolves the latest tap once the displayed list has its index. The earlier index can still supply the label.
    public func jump(toYearStarting start: Date, perform: @escaping (PhotoUID) -> Void) {
        guard !isRetired, let index else { return }
        guard index.revision == scheduler.revision else {
            pendingYearJump = (start, perform)
            return
        }
        if let uid = index.firstPhoto(inYearStarting: start) { perform(uid) }
    }

    /// Installs the markers of the current content, or nil while they are not ready. A missing index hides the label,
    /// so a loading or replaced list never shows a stale month.
    public func setIndex(_ newIndex: TimelineScrollDateIndex?) {
        guard newIndex != index else { return }
        index = newIndex
        month = nil
        if newIndex == nil {
            lastMonthText = nil
            policy.hide()
        }
        if onDateNavigationChange != nil { resolveAnchorMonth() }
        publish(animated: newIndex != nil)
    }

    /// The flat index of the photo that anchors the visible area: the first photo row below the top bar.
    public func setAnchor(flatIndex: Int?) {
        anchorFlatIndex = flatIndex
        guard policy.isVisible || onDateNavigationChange != nil else { return }
        if let flatIndex, let month, month.range.contains(flatIndex) { return }
        resolveAnchorMonth()
        if policy.isVisible { publish() }
    }

    /// One viewport movement as the host observed it. The shared classifier decides whether it counts as user
    /// scrolling.
    public func viewportMoved(_ movement: TimelineScrollDateLabelMovement, offsetY: Double) {
        guard !isRetired else { return }
        if classifier.isUserMovement(movement, at: clock.now()) {
            userMoved(offsetY: offsetY)
        } else {
            nonUserMoved(isJump: movement.isJump && !movement.isLayout)
        }
    }

    /// Applies the host state: a suppressing state hides the label at once, the others let it show again on the next
    /// brisk scroll.
    public func updateHost(_ state: TimelineScrollDateLabelHostState) {
        if !state.hasWindow || !state.isActive || state.isBackgrounded { pendingYearJump = nil }
        if state.suppressesLabel { suppress() } else { resume() }
    }

    /// The adapter identified a native indicator drag. Visibility and offset are shared policy decisions.
    public func indicatorDragBegan(offset: CGFloat, radius: CGFloat) {
        guard !isRetired else { return }
        policy.indicatorDragBegan(offset: offset, radius: radius)
        if policy.isIndicatorDragging { cancelHide() }
        publish()
    }

    /// One validated contact sample from an adapter: the finger's x and radius, the label's usual trailing edge and
    /// the native thumb's leading edge, all in the host's coordinates. The shared geometry turns them into the label
    /// offset. Returns whether the contact holds.
    @discardableResult
    public func indicatorContact(
        atX x: CGFloat, radius: CGFloat, normalRightX: CGFloat, thumbLeftX: CGFloat, began: Bool
    ) -> Bool {
        let offset = TimelineScrollDateLabelGeometry.indicatorDragOffset(
            normalRightX: normalRightX, thumbLeftX: thumbLeftX, contactX: x, contactRadius: radius)
        if began {
            indicatorDragBegan(offset: offset, radius: radius)
        } else {
            indicatorDragMoved(offset: offset, radius: radius)
        }
        return policy.isIndicatorDragging
    }

    /// One horizontal move of the label away from a finger on the native indicator.
    public struct IndicatorSlide: Equatable, Sendable {
        /// Points to the left of the label's usual place.
        public let offset: CGFloat
        /// The slide's duration, or nil to move at once.
        public let duration: TimeInterval?
        /// Whether the move follows a live finger, so a running onset slide keeps its remaining animation.
        public let tracking: Bool
    }

    /// The slide that a label at `currentOffset` needs for `presentation`, or nil when it already sits at the target
    /// and the presentation animates. A hidden label moves at once, so it fades in beside the contact; a visible label
    /// uses the presentation's slide duration and follows a held contact directly.
    public func indicatorSlide(
        for presentation: Presentation, currentOffset: CGFloat, labelHidden: Bool
    ) -> IndicatorSlide? {
        let target = presentation.indicatorOffset
        guard target != currentOffset || presentation.slideDuration == nil else { return nil }
        return IndicatorSlide(
            offset: target, duration: labelHidden ? nil : presentation.slideDuration,
            tracking: policy.isIndicatorDragging && !reduceMotion && !labelHidden)
    }

    /// Retirement suppresses the policy and ends its contact, so the policy rejects subsequent movement.
    public func indicatorDragMoved(offset: CGFloat, radius: CGFloat) {
        if policy.indicatorDragMoved(offset: offset, radius: radius) { publish() }
    }

    public func indicatorDragEnded() {
        guard !isRetired else { return }
        policy.indicatorDragEnded(at: clock.now())
        publish()
        scheduleHideIfNeeded()
    }

    /// A viewport movement that the user drives.
    public func userMoved(offsetY: Double) {
        guard !isRetired else { return }
        let wasVisible = policy.isVisible
        policy.userMoved(offsetY: offsetY, at: clock.now())
        if policy.isVisible != wasVisible { publish() }
        scheduleHideIfNeeded()
    }

    /// A movement without user input. A marked navigation jump cancels the linger and starts the fast fade-out.
    /// Layout, resize and content-driven adjustments only reset the speed sample.
    public func nonUserMoved(isJump: Bool = false) {
        policy.nonUserMoved(isJump: isJump)
        if isJump {
            cancelHide()
            publish()
        }
    }

    /// Hides the label at once, for example when a photo opens over the grid. A new brisk scroll can show it again.
    public func hide() {
        pendingYearJump = nil
        cancelHide()
        policy.hide()
        publish(animated: false)
    }

    /// Hides the label at once and cancels its pending hide: pinch, route change, inactive surface.
    public func suppress() {
        guard !policy.isSuppressed else { return }
        policy.suppress()
        cancelHide()
        publish(animated: false)
    }

    public func resume() {
        guard policy.isSuppressed, !isRetired else { return }
        policy.resume()
    }

    /// Ends this label for good: the host is gone. No later callback reaches the host.
    public func retire() {
        isRetired = true
        pendingYearJump = nil
        scheduler.cancel()
        policy.suppress()
        cancelHide()
        onChange = nil
        onIndexInstalled = nil
        onDateNavigationChange = nil
        presentation = .hidden
    }

    private func publish(animated: Bool = true) {
        let visible = policy.isVisible && !policy.isSuppressed
        var text = presentation.text
        if visible, let anchorFlatIndex {
            if month?.range.contains(anchorFlatIndex) != true { resolveAnchorMonth() }
            text = lastMonthText
        }
        if index == nil { text = nil }
        let next = Presentation(
            isVisible: visible && text != nil, text: text,
            fadeDuration: animated && !reduceMotion ? policy.fadeDuration : nil,
            slideDuration: animated && !reduceMotion ? policy.slideDuration : nil,
            indicatorOffset: policy.indicatorOffset)
        // An immediate hide also reaches the host when the label is already fading out, so the fade stops at once.
        guard next != presentation || (!animated && !next.isVisible) else { return }
        presentation = next
        onChange?(next)
    }

    private func resolveAnchorMonth() {
        month = anchorFlatIndex.flatMap { index?.month(containing: $0) }
        // Both surfaces keep the last resolved date while a same-list refresh has an unresolved anchor.
        if let month { lastMonthText = month.text }
        guard let onDateNavigationChange else { return }
        let next: Navigation? =
            if let lastMonthText, let index {
                Navigation(month: lastMonthText, years: index.years)
            } else {
                nil
            }
        guard next != navigation else { return }
        navigation = next
        onDateNavigationChange(next)
    }

    private func scheduleHideIfNeeded() {
        guard hideTask == nil, policy.isVisible, policy.hideDeadline != nil else { return }
        let clock = clock
        hideTask = Task { [weak self] in
            while let deadline = self?.policy.hideDeadline {
                do {
                    try await clock.sleep(deadline)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                if policy.tick(at: clock.now()) {
                    hideTask = nil
                    publish()
                    return
                }
                guard policy.isVisible else { break }  // Another path hid it; loop ends on a nil deadline.
            }
            self?.hideTask = nil
        }
    }

    private func cancelHide() {
        hideTask?.cancel()
        hideTask = nil
    }
}
