import CoreGraphics
import Foundation
import PhotosCore
import Testing

@testable import TimelineCore

private func scrollDateIndexItems(_ count: Int) -> [PhotoItem] {
    (0..<count).map {
        PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "n\($0)"),
            captureTime: Date(timeIntervalSince1970: 1_780_000_000 + Double($0) * 86_400), mediaType: "image/jpeg")
    }
}

private func scrollDateMovementClassifier() -> (TimelineScrollDateLabelMovement, TimeInterval) -> Bool {
    var classifier = TimelineScrollDateLabelInputClassifier()
    return { classifier.isUserMovement($0, at: $1) }
}

private func scrollDateMovementFixture(
    programmatic: Bool = false, host: Bool = false, system: Bool = false, dragging: Bool = false,
    animating: Bool, applyingJump: Bool = false, layout: Bool = false
) -> TimelineScrollDateLabelMovement {
    .observed(
        isApplyingProgrammaticScroll: programmatic, hostAnimationActive: host, systemJumpActive: system,
        isLayout: layout, isTracking: false, isDragging: dragging, isDecelerating: false,
        isScrollAnimating: animating, isApplyingJump: applyingJump)
}

/// Feeds the same injected-clock movement to controller and platform-session tests.
@MainActor
@discardableResult
private func flickScrollDateLabel(
    _ controller: TimelineScrollDateLabelController, _ manual: ManualClock, frames: Int = 12,
    speed: Double = 2_000, from initialOffset: Double = 0
) -> Double {
    var offset = initialOffset
    for _ in 0..<frames {
        controller.userMoved(offsetY: offset)
        manual.advance(by: 1 / 120)
        offset += speed / 120
    }
    return offset
}

/// Behavior of the transient scroll date label: visibility policy, controller lifecycle, month lookup and placement.
@Suite struct TimelineScrollDateLabelPolicyTests {
    /// Feeds user movement at `speed` points per second for `duration` seconds at `rate` frames per second.
    private func scroll(
        _ policy: inout TimelineScrollDateLabelPolicy, from start: TimeInterval, offset: inout Double,
        speed: Double, duration: TimeInterval, rate: Double = 120
    ) -> TimeInterval {
        let step = 1 / rate
        var time = start
        policy.userMoved(offsetY: offset, at: time)
        while time < start + duration - step / 2 {
            time += step
            offset += speed * step
            policy.userMoved(offsetY: offset, at: time)
        }
        return time
    }

    @Test func slowInspectionScrollingNeverShowsTheLabel() {
        var policy = TimelineScrollDateLabelPolicy()
        var offset = 0.0
        _ = scroll(&policy, from: 0, offset: &offset, speed: 350, duration: 3)
        #expect(!policy.isVisible)
    }

    @Test func briskDragShowsTheLabelWhileTheFingerStillMoves() {
        var policy = TimelineScrollDateLabelPolicy()
        var offset = 0.0
        // 1,500 pt/s is an ordinary brisk drag. The label must be visible within the first 50 ms.
        _ = scroll(&policy, from: 0, offset: &offset, speed: 1_500, duration: 0.05)
        #expect(policy.isVisible)
        // The same holds at 60 frames per second.
        var slowDisplay = TimelineScrollDateLabelPolicy()
        offset = 0
        _ = scroll(&slowDisplay, from: 0, offset: &offset, speed: 1_500, duration: 0.05, rate: 60)
        #expect(slowDisplay.isVisible)
    }

    @Test func momentumKeepsTheLabelAndItHidesAboutOneSecondAfterTheStop() {
        var policy = TimelineScrollDateLabelPolicy()
        var offset = 0.0
        var time = scroll(&policy, from: 0, offset: &offset, speed: 2_000, duration: 0.2)
        #expect(policy.isVisible)
        // Momentum: the speed decays from 2,000 pt/s over about 1.5 s.
        var speed = 2_000.0
        while speed > 20 {
            time += 1 / 120
            speed *= 0.97
            offset += speed / 120
            policy.userMoved(offsetY: offset, at: time)
            policy.tick(at: time)
            #expect(policy.isVisible || speed < policy.tuning.sustainSpeed, "momentum above the sustain speed keeps it")
        }
        let stop = time
        let hidEarly = policy.tick(at: stop + 0.5)
        #expect(!hidEarly)
        #expect(policy.isVisible)
        let deadline = try! #require(policy.hideDeadline)
        #expect(deadline > stop - 1 && deadline <= stop + 1)
        let hidAtDeadline = policy.tick(at: deadline)
        #expect(hidAtDeadline)
        #expect(!policy.isVisible)
    }

    @Test func stopAndRestartNearTheThresholdDoesNotFlicker() {
        var policy = TimelineScrollDateLabelPolicy()
        var offset = 0.0
        var time = scroll(&policy, from: 0, offset: &offset, speed: 900, duration: 0.2)
        #expect(policy.isVisible)
        // Alternate between just below the show speed and a short rest, each shorter than the linger time.
        for _ in 0..<6 {
            time = scroll(&policy, from: time + 0.4, offset: &offset, speed: 550, duration: 0.3)
            let hid = policy.tick(at: time)
            #expect(!hid)
            #expect(policy.isVisible, "a restart within the linger time keeps the label")
        }
        // After it hides, the same near-threshold speed does not bring it back.
        policy.tick(at: time + 2)
        #expect(!policy.isVisible)
        _ = scroll(&policy, from: time + 2.1, offset: &offset, speed: 550, duration: 0.5)
        #expect(!policy.isVisible)
    }

    @Test func programmaticPlacementLayoutAndResizeNeverShowTheLabel() {
        var policy = TimelineScrollDateLabelPolicy()
        policy.userMoved(offsetY: 0, at: 0)
        policy.nonUserMoved()  // A placement of 50,000 pt must not count as speed.
        policy.userMoved(offsetY: 50_000, at: 0.01)
        #expect(!policy.isVisible)
        policy.userMoved(offsetY: 50_001, at: 0.02)
        #expect(!policy.isVisible)
    }

    @Test func nonJumpProgrammaticMovementKeepsTheCurrentLinger() {
        var policy = TimelineScrollDateLabelPolicy()
        var offset = 0.0
        _ = scroll(&policy, from: 0, offset: &offset, speed: 2_000, duration: 0.1)
        let deadline = policy.hideDeadline
        policy.nonUserMoved()  // Layout, resize, or a content-driven viewport adjustment.
        #expect(policy.isVisible)
        #expect(policy.hideDeadline == deadline)
        policy.userMoved(offsetY: 50_000, at: 0.2)
        policy.userMoved(offsetY: 50_000, at: 0.21)
        #expect(policy.hideDeadline == deadline, "stationary movement after layout does not extend the linger")
    }

    @Test func aMarkedJumpClearsTheLingerWithoutSuppressingThePolicy() {
        var policy = TimelineScrollDateLabelPolicy()
        var offset = 0.0
        _ = scroll(&policy, from: 0, offset: &offset, speed: 2_000, duration: 0.1)
        #expect(policy.isVisible, "SETUP: the flick shows the label")
        policy.nonUserMoved(isJump: true)
        #expect(!policy.isVisible)
        #expect(policy.hideDeadline == nil)
        #expect(!policy.isSuppressed, "a jump is not pinch or route suppression")
        _ = scroll(&policy, from: 0.2, offset: &offset, speed: 200, duration: 0.1)
        #expect(!policy.isVisible, "inspection scrolling still needs the normal show threshold")
        _ = scroll(&policy, from: 0.4, offset: &offset, speed: 2_000, duration: 0.1)
        #expect(policy.isVisible, "a later brisk drag shows the label again")
    }

    @Test func aMarkedJumpFromHiddenKeepsThePolicyHidden() {
        var policy = TimelineScrollDateLabelPolicy()
        policy.nonUserMoved(isJump: true)
        #expect(!policy.isVisible)
        #expect(policy.hideDeadline == nil)
    }

    @Test func pinchSuppressesTheLabelUntilResumed() {
        var policy = TimelineScrollDateLabelPolicy()
        var offset = 0.0
        var time = scroll(&policy, from: 0, offset: &offset, speed: 2_000, duration: 0.1)
        #expect(policy.isVisible)
        policy.suppress()
        #expect(!policy.isVisible)
        #expect(policy.hideDeadline == nil)
        time = scroll(&policy, from: time, offset: &offset, speed: 3_000, duration: 0.2)
        #expect(!policy.isVisible, "movement during a pinch never shows the label")
        policy.resume()
        _ = scroll(&policy, from: time + 0.1, offset: &offset, speed: 3_000, duration: 0.1)
        #expect(policy.isVisible)
    }

    @Test func aLongPauseStartsANewMeasurement() {
        var policy = TimelineScrollDateLabelPolicy()
        policy.userMoved(offsetY: 0, at: 0)
        // 300 pt in one sample after a 2 s pause is a slow scroll, not a 36,000 pt/s spike.
        policy.userMoved(offsetY: 300, at: 2)
        #expect(!policy.isVisible)
    }
}

@Suite struct TimelineScrollDateIndexTests {
    private func item(_ i: Int, _ y: Int, _ m: Int, _ d: Int) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "n\(i)"),
            captureTime: timelineTestUTCCalendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!,
            mediaType: "image/jpeg")
    }

    private func makeIndex(_ items: [PhotoItem], locale: String = "en_US") -> TimelineScrollDateIndex? {
        TimelineScrollDateIndex.build(
            items: items, revision: 7, calendar: timelineTestUTCCalendar, locale: Locale(identifier: locale))
    }

    @Test func mixedMonthViewportUsesTheMonthOfTheAnchorPhoto() throws {
        // One viewport of 12 photos spans three months.
        let items =
            (0..<4).map { item($0, 2026, 1, 28 + $0 % 3) } + (4..<8).map { item($0, 2026, 2, $0) }
            + (8..<12).map { item($0, 2026, 3, $0) }
        let index = try #require(makeIndex(items))
        #expect(index.month(containing: 0)?.text == "January 2026")
        #expect(index.month(containing: 3)?.text == "January 2026")
        #expect(index.month(containing: 4)?.text == "February 2026")
        #expect(index.month(containing: 11)?.text == "March 2026")
        #expect(index.month(containing: 5)?.range == 4..<8)
        #expect(index.revision == 7)
    }

    @Test func monthBoundaryAndYearBoundaryInDescendingOrder() throws {
        let items = [item(0, 2026, 1, 2), item(1, 2026, 1, 1), item(2, 2025, 12, 31), item(3, 2025, 12, 30)]
        let index = try #require(makeIndex(items, locale: "de_AT"))
        #expect(index.month(containing: 1)?.text == "Jänner 2026")
        #expect(index.month(containing: 2)?.text == "Dezember 2025")
        #expect(index.month(containing: 2)?.range == 2..<4)
    }

    @Test func singleMonthAndShortListsKeepTheLabel() throws {
        let single = try #require(makeIndex((0..<500).map { item($0, 2026, 6, 1 + $0 % 28) }))
        #expect(single.month(containing: 0)?.range == 0..<500)
        #expect(single.month(containing: 499)?.text == "June 2026")
        let short = try #require(makeIndex([item(0, 2026, 6, 1)]))
        #expect(short.month(containing: 0)?.text == "June 2026")
        #expect(short.month(containing: 1) == nil)
        #expect(short.month(containing: -1) == nil)
        #expect(makeIndex([]) == nil)
    }

    @Test func oneUnusableDateKeepsEveryOtherMonth() throws {
        let unusable = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "nan"), captureTime: Date(timeIntervalSinceReferenceDate: .nan),
            mediaType: "image/jpeg")
        let items = [unusable, item(1, 2026, 1, 5), item(2, 2026, 1, 6), unusable, item(4, 2026, 2, 1)]
        let index = try #require(makeIndex(items))
        #expect(index.month(containing: 0)?.text == "January 2026", "a leading unusable date joins the first month")
        #expect(index.month(containing: 3)?.text == "January 2026", "an inner unusable date joins its neighbor")
        #expect(index.month(containing: 4)?.text == "February 2026")
        #expect(makeIndex(Array(repeating: unusable, count: 3)) == nil)
    }

    @Test func calendarTimeZoneDecidesTheMonth() throws {
        // 23:30 UTC on 31 January is February in Vienna.
        let utc = timelineTestUTCCalendar
        var vienna = timelineTestUTCCalendar
        vienna.timeZone = TimeZone(identifier: "Europe/Vienna")!
        let date = utc.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 23, minute: 30))!
        let items = [PhotoItem(uid: PhotoUID(volumeID: "v", nodeID: "x"), captureTime: date, mediaType: "image/jpeg")]
        let inUTC = try #require(
            TimelineScrollDateIndex.build(items: items, revision: 1, calendar: utc, locale: Locale(identifier: "en_US"))
        )
        let inVienna = try #require(
            TimelineScrollDateIndex.build(
                items: items, revision: 1, calendar: vienna, locale: Locale(identifier: "en_US")))
        #expect(inUTC.month(containing: 0)?.text == "January 2026")
        #expect(inVienna.month(containing: 0)?.text == "February 2026")
    }

    @Test func largeLibraryBuildsOnceWithinBudget() throws {
        // 200,000 photos over about 16 years, newest first.
        let start = timelineTestUTCCalendar.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let items = (0..<200_000).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "n\($0)"),
                captureTime: start.addingTimeInterval(Double(-$0) * 2_500),
                mediaType: "image/jpeg")
        }
        let clock = ContinuousClock()
        var built: TimelineScrollDateIndex?
        let elapsed = clock.measure {
            built = TimelineScrollDateIndex.build(
                items: items, revision: 1, calendar: timelineTestUTCCalendar, locale: Locale(identifier: "en_US"))
        }
        let index = try #require(built)
        #expect(index.starts.count > 180 && index.starts.count < 200)
        #expect(elapsed < .seconds(2), "build took \(elapsed)")
        // Every lookup agrees with the marker list.
        for (position, startIndex) in index.starts.enumerated() {
            #expect(index.month(containing: startIndex)?.text == index.texts[position])
        }
    }
}

/// Adapts the existing shared test clock to the label's absolute TimeInterval dependency.
private final class ManualClock: @unchecked Sendable {
    private let shared = TimelineRefreshTestClock()
    private let epoch: ContinuousClock.Instant

    init() { epoch = shared.now }

    var now: TimeInterval {
        let parts = epoch.duration(to: shared.now).components
        return 100 + Double(parts.seconds) + Double(parts.attoseconds) / 1_000_000_000_000_000_000
    }

    var waiterCount: Int { shared.pendingSleeps }

    var clock: TimelineScrollDateLabelClock {
        TimelineScrollDateLabelClock(
            now: { [self] in now },
            sleep: { [self] deadline in
                try await shared.dependency.sleepUntil(epoch.advanced(by: .seconds(deadline - 100)))
            })
    }

    func advance(by seconds: TimeInterval) { shared.advance(by: .seconds(seconds)) }
}

/// Lets queued main-actor tasks run. With a condition it waits until the condition holds or 5 s pass; without one it
/// lets other tasks run for 50 ms, so a test can show that nothing happens. A ContinuousClock deadline bounds both,
/// so a loaded machine cannot turn a fixed number of yields into a false failure.
@MainActor
private func settle(until condition: (() -> Bool)? = nil) async {
    let clock = ContinuousClock()
    let deadline = clock.now + (condition == nil ? .milliseconds(50) : .seconds(5))
    while clock.now < deadline {
        if let condition, condition() { return }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(1))
    }
}

@MainActor
@Suite struct TimelineScrollDateLabelControllerTests {
    private func items() -> [PhotoItem] {
        (0..<40).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "n\($0)"),
                captureTime: timelineTestUTCCalendar.date(
                    from: DateComponents(year: 2026, month: 1 + $0 / 10, day: 2))!,
                mediaType: "image/jpeg")
        }
    }

    private func makeController(
        _ manual: ManualClock, tuning: TimelineScrollDateLabelPolicy.Tuning = .standard
    ) -> (TimelineScrollDateLabelController, Recorder) {
        let controller = TimelineScrollDateLabelController(clock: manual.clock, tuning: tuning)
        let recorder = Recorder()
        controller.onChange = { recorder.changes.append($0) }
        controller.setIndex(
            TimelineScrollDateIndex.build(
                items: items(), revision: 1, calendar: timelineTestUTCCalendar, locale: Locale(identifier: "en_US")))
        controller.setAnchor(flatIndex: 0)
        return (controller, recorder)
    }

    private final class Recorder {
        var changes: [TimelineScrollDateLabelController.Presentation] = []
    }

    @Test func anIndicatorDragShowsAHiddenLabelWithoutASpeedThreshold() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        #expect(controller.presentation.isVisible)
        #expect(controller.policy.isDragOffset)
        #expect(controller.policy.isIndicatorDragging)
        #expect(controller.presentation.fadeDuration == 0.20)
        #expect(controller.presentation.slideDuration == 0.22)
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0, "an active drag cannot expire")
    }

    @Test func anIndicatorDragMovesAnAlreadyVisibleLabelWithoutRestartingItsFade() async {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        #expect(controller.presentation.isVisible)
        #expect(controller.policy.isDragOffset)
        #expect(recorder.changes.count == 2, "one show followed by one offset transition")
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0)
    }

    @Test func liveContactTargetsPublishImmediatelyWithoutRestartingTheSlide() {
        let (controller, recorder) = makeController(ManualClock())
        controller.indicatorDragBegan(offset: 30, radius: 18.15)
        let count = recorder.changes.count
        controller.indicatorDragMoved(offset: 30, radius: 18.15)
        #expect(recorder.changes.count == count)
        #expect(controller.presentation.slideDuration == 0.22)
        for offset in [CGFloat(40), 40.5, 55, 35] {
            controller.indicatorDragMoved(offset: offset, radius: 18.15)
            #expect(controller.presentation.indicatorOffset == offset)
            #expect(controller.presentation.slideDuration == nil)
            #expect(controller.presentation.isVisible && controller.policy.hideDeadline == nil)
        }
        controller.indicatorDragEnded()
        controller.indicatorDragMoved(offset: 70, radius: 18.15)
        #expect(controller.presentation.indicatorOffset == 0)
        #expect(controller.presentation.slideDuration == 0.22)
        controller.retire()
        controller.indicatorDragMoved(offset: 80, radius: 18.15)
        #expect(controller.presentation == .hidden)
    }

    @Test func radiusStepsEaseButEqualRadiusAndInvalidFallbackUpdatesStayDirect() {
        let (controller, _) = makeController(ManualClock())
        controller.indicatorDragBegan(offset: 30, radius: 18.15)
        controller.indicatorDragMoved(offset: 30, radius: 30.25)  // Same target, but remember the new radius.
        controller.indicatorDragMoved(offset: 31, radius: 30.25)
        #expect(controller.presentation.slideDuration == nil)
        controller.indicatorDragMoved(offset: 43, radius: 42.35)
        #expect(controller.presentation.slideDuration == 0.22)
        controller.indicatorDragMoved(offset: 44, radius: 42.35)
        #expect(controller.presentation.slideDuration == nil)
        controller.indicatorDragMoved(offset: 20, radius: .nan)
        #expect(controller.presentation.slideDuration == 0.22)
        controller.indicatorDragMoved(offset: 21, radius: .infinity)
        #expect(controller.presentation.slideDuration == nil)
        #expect(controller.presentation.isVisible && controller.policy.hideDeadline == nil)
    }

    @Test func liveMovementCannotReviveAContactAfterAJumpOrSuppression() {
        for suppress in [false, true] {
            let (controller, _) = makeController(ManualClock())
            controller.indicatorDragBegan(offset: 30, radius: 18.15)
            if suppress { controller.suppress() } else { controller.nonUserMoved(isJump: true) }
            let presentation = controller.presentation
            controller.indicatorDragMoved(offset: 80, radius: 18.15)
            #expect(controller.presentation == presentation)
        }
    }

    @Test func releasingTheIndicatorReturnsImmediatelyWhileTheLingerContinues() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        manual.advance(by: 5)
        await settle()
        #expect(controller.presentation.isVisible, "holding the indicator does not time out")
        controller.indicatorDragEnded()
        #expect(controller.policy.hideDeadline == manual.now + 1)
        #expect(!controller.policy.isDragOffset, "release starts the return without waiting for another scroll")
        #expect(!controller.policy.isIndicatorDragging)
        #expect(controller.presentation.slideDuration == 0.22)
        manual.advance(by: 0.9)
        await settle()
        #expect(controller.presentation.isVisible && !controller.policy.isDragOffset)
        manual.advance(by: 0.2)
        await settle { !controller.presentation.isVisible }
        #expect(!controller.presentation.isVisible)
        #expect(!controller.policy.isDragOffset, "the return finished before fade-out")
    }

    @Test(arguments: [false, true])
    func normalScrollingKeepsTheReleasedLabelAtItsUsualPosition(afterHide: Bool) async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        controller.indicatorDragEnded()
        if afterHide {
            manual.advance(by: 2)
            await settle { !controller.presentation.isVisible }
        }
        flickScrollDateLabel(controller, manual)
        #expect(controller.presentation.isVisible)
        #expect(!controller.policy.isDragOffset)
        #expect(!controller.policy.isIndicatorDragging)
        #expect(controller.presentation.slideDuration == 0.22)
    }

    @Test func aMarkedJumpDuringIndicatorDragHidesWithTheFastFade() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        controller.nonUserMoved(isJump: true)
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.fadeDuration == 0.35)
        controller.indicatorDragEnded()
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0, "ending the old drag cannot revive the label")
        #expect(controller.policy.hideDeadline == nil)
        #expect(!controller.policy.isDragOffset, "release also clears an offset left by a jump")
        flickScrollDateLabel(controller, manual)
        #expect(controller.presentation.isVisible && !controller.policy.isDragOffset)
    }

    @Test func suppressionAndRetirementCancelTheIndicatorDrag() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        controller.suppress()
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        controller.indicatorDragEnded()
        await settle(until: { manual.waiterCount == 0 })
        #expect(!controller.presentation.isVisible && manual.waiterCount == 0)
        controller.resume()
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        #expect(controller.presentation.isVisible)
        controller.retire()
        controller.indicatorDragEnded()
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        #expect(controller.presentation == .hidden)
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0)
    }

    @Test func reduceMotionShowsTheDragInformationWithoutFadeOrSlide() {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.reduceMotion = true
        controller.indicatorDragBegan(offset: 0, radius: 18.15)
        #expect(controller.presentation.isVisible && controller.policy.isDragOffset)
        #expect(controller.presentation.fadeDuration == nil)
        #expect(controller.presentation.slideDuration == nil)
    }

    @Test func endingAnInactiveIndicatorContactDoesNotPublishAMotion() {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        controller.indicatorDragEnded()
        #expect(recorder.changes.isEmpty)
        controller.suppress()
        let count = recorder.changes.count
        controller.indicatorDragEnded()
        #expect(recorder.changes.count == count)
    }

    @Test func fastViewportSamplesCannotRemoveTheHeldOffsetOrStartTheLinger() {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.indicatorDragBegan(offset: 30, radius: 18.15)
        for offset in [0.0, 5_000, 15_000, 25_000] {
            manual.advance(by: 0.016)
            controller.viewportMoved(.init(isTracking: true, isDragging: true), offsetY: offset)
            #expect(controller.presentation.isVisible)
            #expect(controller.policy.isIndicatorDragging)
            #expect(controller.presentation.indicatorOffset == 30)
            #expect(controller.policy.hideDeadline == nil)
        }
    }

    @Test func repeatedDragBeginKeepsTheFirstTargetAndItsPresentation() {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        controller.indicatorDragBegan(offset: 30, radius: 18.15)
        let initial = controller.presentation
        let count = recorder.changes.count
        controller.indicatorDragBegan(offset: 60, radius: 18.15)
        #expect(controller.presentation == initial)
        #expect(recorder.changes.count == count)
    }

    @Test func fastMovementAfterAJumpClearsTheOldContactOffsetAndPublishesTheNewShow() {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        controller.indicatorDragBegan(offset: 30, radius: 18.15)
        controller.nonUserMoved(isJump: true)
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.indicatorOffset == 30, "jump fade preserves the presented horizontal position")
        #expect(controller.policy.isDragOffset)
        #expect(!controller.policy.isIndicatorDragging)
        controller.userMoved(offsetY: 0)
        manual.advance(by: 0.016)
        controller.userMoved(offsetY: 5_000)
        #expect(controller.presentation.isVisible)
        #expect(!controller.policy.isDragOffset)
        #expect(controller.presentation.indicatorOffset == 0)
        #expect(recorder.changes.last == controller.presentation)
        #expect(controller.presentation.slideDuration == 0.22)
        controller.hide()
        #expect(controller.presentation.indicatorOffset == 0)
        #expect(!controller.policy.isDragOffset)
    }

    @Test func aReleasedDragUsesTheFastFadeEvenAfterASlowScroll() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        flickScrollDateLabel(controller, manual, frames: 48, speed: 620)
        controller.indicatorDragBegan(offset: 30, radius: 18.15)
        controller.indicatorDragEnded()
        manual.advance(by: 1.01)
        await settle { !controller.presentation.isVisible }
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.fadeDuration == 0.35)
    }

    @Test func crossingTheShowThresholdSlowlyUsesTheSlowFadeIn() {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual, frames: 48, speed: 650)
        #expect(controller.presentation.isVisible, "SETUP: the slow crossing still shows the label")
        #expect(recorder.changes.first?.fadeDuration == 0.40)
    }

    @Test func aFastCrossingUsesTheFastFadeIn() {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual, speed: 2_000)
        #expect(controller.presentation.isVisible)
        #expect(recorder.changes.first?.fadeDuration == 0.20)
    }

    @Test func aSlowStopUsesTheLastSustainingSpeedRatherThanThePeak() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        let offset = flickScrollDateLabel(controller, manual)
        flickScrollDateLabel(controller, manual, frames: 60, speed: 80, from: offset)
        #expect(
            controller.policy.hideDeadline.map { $0 < manual.now + controller.policy.tuning.linger - 0.1 } == true,
            "the late slow samples no longer extend the linger")
        manual.advance(by: 2)
        await settle { !controller.presentation.isVisible }
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.fadeDuration == 0.70)
    }

    @Test func aFastStopUsesTheFastFadeOut() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        manual.advance(by: 2)
        await settle { !controller.presentation.isVisible }
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.fadeDuration == 0.35)
    }

    @Test(arguments: [649.999, 650.0, 650.001])
    func fadeClassificationIncludesTheFastBoundary(speed: Double) async {
        let manual = ManualClock()
        var tuning = TimelineScrollDateLabelPolicy.Tuning.standard
        tuning.smoothing = 0.001  // The one-second sample makes the EMA exactly equal the test speed.
        let (controller, _) = makeController(manual, tuning: tuning)
        controller.userMoved(offsetY: 0)
        manual.advance(by: 1)
        controller.userMoved(offsetY: speed)
        #expect(controller.presentation.isVisible)
        #expect(controller.presentation.fadeDuration == (speed >= tuning.fastFadeSpeed ? 0.20 : 0.40))
        manual.advance(by: 2)
        await settle { !controller.presentation.isVisible }
        #expect(controller.presentation.fadeDuration == (speed >= tuning.fastFadeSpeed ? 0.35 : 0.70))
    }

    @Test(arguments: [true, false])
    func fadeInAndFadeOutPairsAreIndependent(editFadeIn: Bool) async {
        var tuning = TimelineScrollDateLabelPolicy.Tuning.standard
        if editFadeIn {
            tuning.fadeIn.slow = 0.81
            tuning.fadeIn.fast = 0.23
        } else {
            tuning.fadeOut.slow = 0.91
            tuning.fadeOut.fast = 0.46
        }
        for slow in [true, false] {
            let manual = ManualClock()
            let (controller, _) = makeController(manual, tuning: tuning)
            flickScrollDateLabel(controller, manual, frames: 48, speed: slow ? 650 : 2_000)
            #expect(controller.presentation.fadeDuration == (editFadeIn ? (slow ? 0.81 : 0.23) : (slow ? 0.40 : 0.20)))
            manual.advance(by: 2)
            await settle { !controller.presentation.isVisible }
            #expect(controller.presentation.fadeDuration == (editFadeIn ? (slow ? 0.70 : 0.35) : (slow ? 0.91 : 0.46)))
        }
    }

    @Test func aLongLingerKeepsTheLastSustainingClassEvenWhenLayoutResetsSpeed() async {
        let manual = ManualClock()
        var tuning = TimelineScrollDateLabelPolicy.Tuning.standard
        tuning.linger = 10
        let (controller, _) = makeController(manual, tuning: tuning)
        flickScrollDateLabel(controller, manual)
        controller.viewportMoved(.init(isLayout: true), offsetY: 50_000)
        manual.advance(by: 9)
        await settle()
        #expect(controller.presentation.isVisible)
        manual.advance(by: 2)
        await settle { !controller.presentation.isVisible }
        #expect(
            controller.presentation.fadeDuration == 0.35, "layout did not replace the last sustaining speed with zero")
    }

    @Test func reduceMotionKeepsTheInformationAndReturnsNoFadeDuration() {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.reduceMotion = true
        flickScrollDateLabel(controller, manual, frames: 48, speed: 650)
        #expect(controller.presentation.isVisible)
        #expect(controller.presentation.fadeDuration == nil)
        controller.viewportMoved(scrollDateMovementFixture(host: true, animating: true), offsetY: 50_000)
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.fadeDuration == nil)
    }

    @Test func aMarkedJumpAlwaysUsesTheFastFadeOut() {
        let manual = ManualClock()
        var tuning = TimelineScrollDateLabelPolicy.Tuning.standard
        tuning.fadeOut.fast = 0.27
        tuning.fadeOut.slow = 0.83
        let (controller, _) = makeController(manual, tuning: tuning)
        flickScrollDateLabel(controller, manual, frames: 48, speed: 650)
        controller.viewportMoved(scrollDateMovementFixture(host: true, animating: true), offsetY: 50_000)
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.fadeDuration == 0.27)
    }

    @Test(arguments: [false, true])
    func aMarkedJumpEndsTheVisibleLingerAndStartsTheFastFade(system: Bool) async {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        await settle { manual.waiterCount == 1 }
        #expect(controller.presentation.isVisible, "SETUP: the flick shows the label")
        manual.advance(by: 0.2)
        controller.viewportMoved(
            scrollDateMovementFixture(host: !system, system: system, animating: true), offsetY: 50_000)
        #expect(!controller.policy.isVisible, "a marked jump ends the linger in the same call")
        #expect(controller.policy.hideDeadline == nil)
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.text == "January 2026", "the text stays for the fade")
        #expect(controller.presentation.fadeDuration == 0.35, "a marked jump uses the fast fade-out")
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0, "the old linger cannot fire after the jump")
        manual.advance(by: 2)
        await settle { manual.waiterCount == 0 }
        #expect(recorder.changes.map(\.isVisible) == [true, false])
    }

    @Test func aMarkedJumpFromHiddenNeverShowsTheLabel() async {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        controller.viewportMoved(scrollDateMovementFixture(host: true, animating: true), offsetY: 50_000)
        #expect(!controller.policy.isVisible)
        #expect(!controller.presentation.isVisible)
        #expect(recorder.changes.isEmpty)
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0)
    }

    @Test func userMovementAfterAJumpUsesTheNormalShowThreshold() {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        controller.viewportMoved(scrollDateMovementFixture(host: true, animating: true), offsetY: 50_000)
        var offset = 50_000.0
        for _ in 0..<12 {
            manual.advance(by: 1 / 120)
            offset += 200 / 120
            controller.viewportMoved(.init(isDragging: true), offsetY: offset)
        }
        #expect(!controller.presentation.isVisible, "slow inspection movement does not show it after the jump")
        for _ in 0..<12 {
            manual.advance(by: 1 / 120)
            offset += 2_000 / 120
            controller.viewportMoved(.init(isDragging: true), offsetY: offset)
        }
        #expect(controller.presentation.isVisible, "a later brisk drag shows it under the normal threshold")
    }

    @Test func layoutResizeAndContentMovementsKeepTheExistingLinger() {
        for movement in [
            TimelineScrollDateLabelMovement(isLayout: true),
            .init(isHostDriven: true, isLayout: true),
            .init(isHostDriven: true),
            .init(isLayout: true, isJump: true),
        ] {
            let manual = ManualClock()
            let (controller, _) = makeController(manual)
            flickScrollDateLabel(controller, manual)
            let deadline = controller.policy.hideDeadline
            controller.viewportMoved(movement, offsetY: 50_000)
            manual.advance(by: 1 / 120)
            controller.userMoved(offsetY: 50_000)
            #expect(controller.presentation.isVisible)
            #expect(controller.policy.hideDeadline == deadline)
        }
    }

    @Test func briskScrollShowsTextAndHidesAfterLinger() async {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        #expect(
            controller.presentation
                == .init(isVisible: true, text: "January 2026", fadeDuration: TimelineScrollDateLabelMotion.fadeIn.fast)
        )
        await settle(until: { manual.waiterCount == 1 })
        #expect(manual.waiterCount == 1)
        manual.advance(by: 1.1)
        await settle(until: { !controller.presentation.isVisible })
        #expect(!controller.presentation.isVisible)
        #expect(controller.presentation.text == "January 2026", "the text stays while the label fades out")
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0)
        #expect(recorder.changes.map(\.isVisible) == [true, false])
    }

    @Test func anchorUpdatesTheTextOnlyWhenTheMonthChanges() {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        for anchor in [1, 5, 9] { controller.setAnchor(flatIndex: anchor) }
        #expect(recorder.changes.count == 1, "moving inside January publishes nothing")
        controller.setAnchor(flatIndex: 10)
        controller.setAnchor(flatIndex: 15)
        #expect(recorder.changes.map(\.text) == ["January 2026", "February 2026"])
    }

    @Test func movementWithinLingerMovesTheDeadlineWithoutANewTask() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        await settle(until: { manual.waiterCount == 1 })
        manual.advance(by: 0.8)
        flickScrollDateLabel(controller, manual, frames: 4)
        await settle()
        #expect(controller.presentation.isVisible)
        await settle(until: { manual.waiterCount == 1 })
        #expect(manual.waiterCount == 1, "one waiting hide at a time")
        manual.advance(by: 0.5)
        await settle()
        #expect(controller.presentation.isVisible, "the deadline moved with the new movement")
        manual.advance(by: 0.6)
        await settle(until: { !controller.presentation.isVisible })
        #expect(!controller.presentation.isVisible)
    }

    @Test func pinchAndRouteChangeHideAtOnceAndCancelThePendingFade() async {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        await settle(until: { manual.waiterCount == 1 })
        controller.suppress()
        #expect(!controller.presentation.isVisible)
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0, "the cancelled sleeper is gone")
        controller.resume()
        flickScrollDateLabel(controller, manual)
        #expect(controller.presentation.isVisible)
        #expect(recorder.changes.map(\.isVisible) == [true, false, true])
    }

    @Test func retiredHostReceivesNoDelayedCallback() async {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        await settle(until: { manual.waiterCount == 1 })
        // The host's callback keeps the host alive; retiring must release it.
        final class HostStandIn {}
        var host: HostStandIn? = HostStandIn()
        weak let weakHost = host
        controller.onChange = { [host] presentation in
            _ = host
            recorder.changes.append(presentation)
        }
        host = nil
        controller.retire()
        #expect(weakHost == nil, "retire drops the host callback")
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0, "retire cancels the pending hide")
        #expect(controller.isRetired)
        manual.advance(by: 5)
        await settle()
        flickScrollDateLabel(controller, manual)
        #expect(recorder.changes.map(\.isVisible) == [true])
    }

    @Test func aReplacedListHidesStaleDatesUntilItsMarkersArrive() async {
        let manual = ManualClock()
        let gated = GatedBuilder()
        let controller = TimelineScrollDateLabelController(clock: manual.clock, build: gated.build)
        controller.updateContent(items(), replacesList: true)
        await settle(until: { gated.waiting == 1 })
        gated.releaseAll()
        await settle(until: { controller.index != nil })
        controller.setAnchor(flatIndex: 0)
        flickScrollDateLabel(controller, manual)
        #expect(controller.presentation.isVisible)
        // Another account or filter: the label leaves at once and stays away while the new markers build.
        controller.updateContent(Array(items().reversed()), replacesList: true)
        #expect(controller.presentation == .hidden)
        await settle(until: { gated.waiting == 1 })
        flickScrollDateLabel(controller, manual)
        #expect(!controller.presentation.isVisible, "no markers, no label")
        gated.releaseAll()
        await settle(until: { controller.index != nil })
        flickScrollDateLabel(controller, manual)
        #expect(controller.presentation.isVisible, "the new list's markers show again")
    }

    @Test func aRefreshKeepsTheLabelWhileItsMarkersRebuild() async {
        let manual = ManualClock()
        let gated = GatedBuilder()
        let controller = TimelineScrollDateLabelController(clock: manual.clock, build: gated.build)
        controller.updateContent(items(), replacesList: true)
        await settle(until: { gated.waiting == 1 })
        gated.releaseAll()
        await settle(until: { controller.index != nil })
        controller.setAnchor(flatIndex: 0)
        flickScrollDateLabel(controller, manual)
        #expect(
            controller.presentation
                == .init(isVisible: true, text: "January 2026", fadeDuration: TimelineScrollDateLabelMotion.fadeIn.fast)
        )
        // A library update adds a photo: the label stays while the new markers build.
        controller.updateContent(items() + items().prefix(1), replacesList: false)
        await settle(until: { gated.waiting == 1 })
        #expect(
            controller.presentation
                == .init(isVisible: true, text: "January 2026", fadeDuration: TimelineScrollDateLabelMotion.fadeIn.fast)
        )
        gated.releaseAll()
        await settle(until: { controller.index?.itemCount == 41 })
        #expect(controller.presentation.isVisible)
    }

    @Test func aReplacedListNeverInstallsTheOldListsRunningBuild() async {
        let gated = GatedBuilder()
        let controller = TimelineScrollDateLabelController(clock: ManualClock().clock, build: gated.build)
        var installed: [Int] = []
        controller.onIndexInstalled = { installed.append($0.itemCount) }
        let old = items()
        controller.updateContent(old, replacesList: true)
        await settle(until: { gated.waiting == 1 })
        // Another account replaces the list while the old build still runs.
        let new = Array(old.prefix(25))
        controller.updateContent(new, replacesList: true)
        gated.releaseAll()
        await settle(until: { gated.waiting == 1 })
        #expect(installed.isEmpty, "the old list's markers never arrive")
        #expect(controller.index == nil)
        gated.releaseAll()
        await settle(until: { installed == [25] })
        #expect(installed == [25])
        #expect(gated.maximumRunning == 1)
    }

    @Test func suppressionsAndRouteHidesTakeEffectAtOnceWhileTheLingerHideFades() async {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        #expect(controller.presentation.isVisible && controller.presentation.fadeDuration != nil, "a show fades in")
        controller.hide()
        #expect(controller.presentation.fadeDuration == nil, "opening a photo hides at once")
        flickScrollDateLabel(controller, manual)
        controller.suppress()
        #expect(
            !controller.presentation.isVisible && controller.presentation.fadeDuration == nil,
            "a suppression hides at once")
        controller.resume()
        flickScrollDateLabel(controller, manual)
        await settle(until: { manual.waiterCount == 1 })
        manual.advance(by: 1.1)
        await settle(until: { !controller.presentation.isVisible })
        #expect(controller.presentation.fadeDuration != nil, "the hide after the linger time fades")
        flickScrollDateLabel(controller, manual)
        controller.setIndex(nil)
        #expect(
            !controller.presentation.isVisible && controller.presentation.fadeDuration == nil,
            "stale content hides at once")
    }

    @Test func aSuppressionDuringTheFadeOutStillReachesTheHostAtOnce() async {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        var immediate: [Bool] = []
        controller.onChange = { presentation in
            recorder.changes.append(presentation)
            immediate.append(controller.presentation.fadeDuration == nil)
        }
        flickScrollDateLabel(controller, manual)
        await settle(until: { manual.waiterCount == 1 })
        manual.advance(by: 1.1)
        await settle(until: { !controller.presentation.isVisible })
        #expect(immediate == [false, false], "the show and the linger hide fade")
        // The label fades out now; the app switcher or a viewer must not wait for the fade.
        controller.suppress()
        #expect(immediate == [false, false, true], "the host hears the immediate hide although nothing else changed")
        controller.resume()
        controller.hide()
        #expect(immediate == [false, false, true, true])
    }

    @Test func openingAPhotoHidesTheLabelAtOnceAndCancelsItsFade() async {
        let manual = ManualClock()
        let (controller, recorder) = makeController(manual)
        flickScrollDateLabel(controller, manual)
        await settle(until: { manual.waiterCount == 1 })
        controller.hide()
        #expect(controller.presentation.isVisible == false)
        await settle(until: { manual.waiterCount == 0 })
        #expect(manual.waiterCount == 0)
        #expect(recorder.changes.map(\.isVisible) == [true, false])
    }

    @Test func classifiedMovementsDriveTheLabel() {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        var offset = 0.0
        // Host-driven and layout movements never show the label, however fast.
        for movement in [TimelineScrollDateLabelMovement(isHostDriven: true), .init(isLayout: true)] {
            for _ in 0..<12 {
                controller.viewportMoved(movement, offsetY: offset)
                manual.advance(by: 1 / 120)
                offset += 5_000 / 120
            }
            #expect(!controller.presentation.isVisible)
        }
        // A continuous movement without flags (a native indicator drag) shows it.
        for _ in 0..<12 {
            controller.viewportMoved(.init(), offsetY: offset)
            manual.advance(by: 1 / 120)
            offset += 2_000 / 120
        }
        #expect(controller.presentation.isVisible)
    }

    @Test func resizeAndProgrammaticPlacementDoNotShowTheLabel() {
        let manual = ManualClock()
        let (controller, _) = makeController(manual)
        controller.userMoved(offsetY: 0)
        manual.advance(by: 1 / 120)
        controller.nonUserMoved()
        controller.userMoved(offsetY: 30_000)
        manual.advance(by: 1 / 120)
        controller.userMoved(offsetY: 30_001)
        #expect(!controller.presentation.isVisible)
    }
}

@Suite struct TimelineScrollDateLabelGeometryTests {
    @Test func actualThumbLengthDeterminesTheCenterAtFiveFractions() {
        for (top, expected) in zip([CGFloat(100), 250, 400, 550, 700], [CGFloat(150), 300, 450, 600, 750]) {
            #expect(
                TimelineScrollDateLabelGeometry.centerY(
                    thumbTop: top, thumbLength: 100, viewportTop: 0, viewportBottom: 900, labelHeight: 30) == expected)
        }
        #expect(
            TimelineScrollDateLabelGeometry.centerY(
                thumbTop: 100, thumbLength: 7, viewportTop: 0, viewportBottom: 900, labelHeight: 30) == 103.5,
            "a squeezed native thumb keeps its actual center")
    }

    @Test func thumbContactRequiresVisibleOpacityAndTheActualEnvelope() {
        let thumb = CGRect(x: 434, y: 100, width: 3, height: 36)
        let boundary = Float(0.01)
        for (alpha, expected) in [(Float(0), false), (boundary, false), (boundary.nextUp, true), (1, true)] {
            #expect(
                TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                    at: CGPoint(x: 438, y: 118), radius: 18, thumb: thumb, viewportRightX: 440,
                    effectiveAlpha: alpha) == expected)
        }
        #expect(
            !TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                at: CGPoint(x: 438, y: 200), radius: 18, thumb: thumb, viewportRightX: 440, effectiveAlpha: 1))
        for empty in [CGRect(x: 0, y: 0, width: 0, height: 36), CGRect(x: 0, y: 0, width: 3, height: 0)] {
            #expect(
                !TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                    at: .zero, radius: 18, thumb: empty, viewportRightX: 440, effectiveAlpha: 1))
        }
        #expect(
            TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                at: CGPoint(x: 440, y: 118), radius: 1, thumb: thumb, viewportRightX: 440, effectiveAlpha: 1))
        for (x, expected) in [(CGFloat(415.99), false), (416, true), (458, true), (458.01, false)] {
            #expect(
                TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                    at: CGPoint(x: x, y: 118), radius: 18, thumb: thumb,
                    viewportRightX: 440, effectiveAlpha: 1) == expected)
        }
    }

    @Test func aLandscapeContactNeverMovesTheLabelTowardThePhysicalEdge() {
        // Landscape safe-right inset62: normal edge766, native thumb at779, physical edge844.
        let thumb = CGRect(x: 779, y: 100, width: 3, height: 36)
        #expect(
            TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                at: CGPoint(x: 840, y: 118), radius: 18.15, thumb: thumb, viewportRightX: 844, effectiveAlpha: 1))
        #expect(
            TimelineScrollDateLabelGeometry.indicatorDragOffset(
                normalRightX: 766, thumbLeftX: 779, contactX: 840, contactRadius: 18.15) == 0)
    }

    @Test func initialLargeContactsLeaveRoomForTheReportedFingerInsideTheDistanceCeiling() {
        let thumb = CGRect(x: 434, y: 100, width: 3, height: 36)
        for radius in [CGFloat(18.15), 30.25, 42.35, 54.46] {
            for x in stride(from: CGFloat(370), through: 438, by: 1) {
                let accepted = TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                    at: CGPoint(x: x, y: 118), radius: radius, thumb: thumb,
                    viewportRightX: 440, effectiveAlpha: 1)
                if accepted {
                    let offset = TimelineScrollDateLabelGeometry.indicatorDragOffset(
                        normalRightX: 424, thumbLeftX: 434, contactX: x, contactRadius: radius)
                    #expect(424 - offset <= x - radius - 16.964134412507207 + 0.000_001)
                }
            }
            #expect(
                TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                    at: CGPoint(x: 438, y: 118), radius: radius, thumb: thumb,
                    viewportRightX: 440, effectiveAlpha: 1))
        }
        #expect(
            !TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                at: CGPoint(x: 380, y: 118), radius: 54.46, thumb: thumb, viewportRightX: 440, effectiveAlpha: 1))
    }

    @Test func thumbContactContinuationUsesCurrentAlignmentAndOnePendingTouchSample() {
        let thumb = CGRect(x: 434, y: 100, width: 3, height: 36)
        for (y, previous, expected) in [
            (CGFloat(118), CGFloat(118), true),
            (118, 218, true),  // The current sample aligns; the previous sample does not.
            (218, 118, true),  // Touch delivered before the matching native layout.
            (218, 218, false),  // A second touch confirms that the thumb did not follow.
            (81.85, 81.85, true), (154.15, 154.15, true),
            (81.84, 81.84, false), (154.16, 154.16, false),
        ] {
            #expect(
                TimelineScrollDateLabelGeometry.continuesIndicatorContactAfterMove(
                    at: y, previousY: previous, radius: 18.15, thumb: thumb, atTop: false, atBottom: false) == expected)
        }
        for (y, newThumb, previousThumb, expected) in [
            (CGFloat(218), thumb.offsetBy(dx: 0, dy: 100), thumb, true),
            (118, thumb.offsetBy(dx: 0, dy: 100), thumb, true),
            (118, thumb.offsetBy(dx: 0, dy: 105), thumb.offsetBy(dx: 0, dy: 100), false),
            (118, CGRect.zero, thumb, false),
            (118, CGRect(x: 434, y: 100, width: 0, height: 36), thumb, false),
            (118, CGRect(x: 434, y: 100, width: 3, height: 0), thumb, false),
        ] {
            #expect(
                TimelineScrollDateLabelGeometry.continuesIndicatorContactAfterLayout(
                    at: y, radius: 18.15, thumb: newThumb, previousThumb: previousThumb,
                    atTop: false, atBottom: false) == expected)
        }
        for radius in [CGFloat(0), -1, .nan, .infinity] {
            #expect(TimelineScrollDateLabelGeometry.keepsIndicatorContact(atY: 82, radius: radius, thumb: thumb))
            #expect(!TimelineScrollDateLabelGeometry.keepsIndicatorContact(atY: 81, radius: radius, thumb: thumb))
        }
    }

    @Test func clampedTrackEndsKeepOnlyTheirOwnSideOpenDuringTheHold() {
        let thumb = CGRect(x: 434, y: 100, width: 3, height: 36)
        for (top, bottom) in [(true, false), (false, true), (false, false)] {
            for (y, expected) in [(CGFloat(-200), top), (400, bottom), (118, true)] {
                #expect(
                    TimelineScrollDateLabelGeometry.continuesIndicatorContactAfterMove(
                        at: y, previousY: y, radius: 18, thumb: thumb, atTop: top, atBottom: bottom) == expected)
                #expect(
                    TimelineScrollDateLabelGeometry.continuesIndicatorContactAfterLayout(
                        at: y, radius: 18, thumb: thumb, previousThumb: thumb,
                        atTop: top, atBottom: bottom) == expected)
            }
        }
        for invalidThumb in [
            CGRect.zero, CGRect(x: 434, y: 100, width: 0, height: 36),
            CGRect(x: 434, y: 100, width: 3, height: 0),
        ] {
            #expect(
                !TimelineScrollDateLabelGeometry.continuesIndicatorContactAfterMove(
                    at: -200, previousY: -200, radius: 18, thumb: invalidThumb, atTop: true, atBottom: true))
            #expect(
                !TimelineScrollDateLabelGeometry.continuesIndicatorContactAfterLayout(
                    at: -200, radius: 18, thumb: invalidThumb, previousThumb: thumb, atTop: true, atBottom: true))
        }
        // An open end is a continuation rule only; it never enlarges the initial touch target.
        #expect(
            !TimelineScrollDateLabelGeometry.acceptsIndicatorContact(
                at: CGPoint(x: 435, y: -200), radius: 18, thumb: thumb, viewportRightX: 440, effectiveAlpha: 1))
    }

    @Test func fingerEdgeUsesTheReportedRadiusAndOneCalibratedGap() {
        for x in [CGFloat(420), 428, 434, 438] {
            for radius in [CGFloat(18.15), 30.25, 42.35, 54.46] {
                let offset = TimelineScrollDateLabelGeometry.indicatorDragOffset(
                    normalRightX: 424, thumbLeftX: 434, contactX: x, contactRadius: radius)
                #expect(abs(424 - offset - (x - radius - 16.964134412507207)) < 0.000_001)
            }
        }
    }

    @Test func unavailableFingerRadiusUsesTheSmallestMeasuredContact() {
        for radius in [CGFloat(0), -1, .nan, .infinity, -.infinity] {
            let offset = TimelineScrollDateLabelGeometry.indicatorDragOffset(
                normalRightX: 424, thumbLeftX: 434, contactX: 438, contactRadius: radius)
            #expect(abs(10 + offset - 31.116033603126795) < 0.000_001)
        }
    }

    @Test func anExtremeContactStopsAtTheDistanceCeilingWithoutHiding() {
        for (x, radius) in [(CGFloat(438), CGFloat(1_000)), (400, 54.46), (-1_000, 18.15)] {
            let offset = TimelineScrollDateLabelGeometry.indicatorDragOffset(
                normalRightX: 424, thumbLeftX: 434, contactX: x, contactRadius: radius)
            #expect(abs(10 + offset - 87.80379838123918) < 0.000_001)
            var policy = TimelineScrollDateLabelPolicy()
            policy.indicatorDragBegan(offset: offset, radius: 18.15)
            #expect(policy.isVisible && policy.hideDeadline == nil)
        }
    }

    @Test func followsTheScrollIndicatorFromTopToBottom() {
        func center(_ offset: CGFloat) -> CGFloat? {
            TimelineScrollDateLabelGeometry.centerY(
                thumbTop: 100 + min(max((offset + 100) / 10_000, 0), 1) * 670, thumbLength: 30, viewportTop: 100,
                viewportBottom: 800, labelHeight: 30)
        }
        #expect(center(-100) == 115)
        #expect(center(9_900) == 785)
        #expect(center(4_900) == 450)
        #expect(center(-400) == 115, "rubber band at the top stays on the track")
        #expect(center(20_000) == 785)
    }

    @Test func skipsAFoldBandWithoutCoveringIt() throws {
        let band: ClosedRange<CGFloat> = 430...470
        var previous: CGFloat = 0
        for step in 0...100 {
            let y = try #require(
                TimelineScrollDateLabelGeometry.centerY(
                    thumbTop: 100 + CGFloat(step) / 100 * 670, thumbLength: 30, viewportTop: 100, viewportBottom: 800,
                    labelHeight: 30, avoiding: [band]))
            #expect(y - 15 >= 100 && y + 15 <= 800)
            #expect(y + 15 <= band.lowerBound || y - 15 >= band.upperBound, "label at \(y) covers the fold")
            #expect(y >= previous, "the label moves in one direction")
            previous = y
        }
    }

    @Test func onlyRegionsReachingTheLabelFrameMoveTheLabel() {
        let verticalFold = CGRect(x: 455, y: 0, width: 40, height: 669)  // Open device: crease in the middle.
        let tabletopFold = CGRect(x: 0, y: 310, width: 951, height: 50)
        let leadingCamera = CGRect(x: 20, y: 0, width: 60, height: 30)
        let bands = TimelineScrollDateLabelGeometry.bands(
            avoiding: [tabletopFold, verticalFold, leadingCamera], trailingColumnFrom: 700, trailingEdge: 951)
        #expect(bands == [310...360])
        // The crease of an open 867 pt wide grid lies left of the label's span for a label up to about 278 pt wide:
        // the span reaches 851 - 78 (slide) - 278 = 495, the crease's trailing edge. This test uses an 80 pt span.
        let labelTrailingEdge = 867 - TimelineScrollDateLabelMotion.indicatorGap
        #expect(labelTrailingEdge - 80 > verticalFold.maxX)
        let foldBands = TimelineScrollDateLabelGeometry.bands(
            avoiding: [verticalFold], trailingColumnFrom: labelTrailingEdge - 80, trailingEdge: labelTrailingEdge)
        #expect(foldBands.isEmpty)
    }

    /// The slide reach that the band check uses is the farthest slide of the drag offset: no contact position slides
    /// the label farther, and a contact far to the left reaches it exactly.
    @Test func theMaximumSlideIsTheFarthestDragOffset() {
        let normalRight: CGFloat = 836
        let thumbLeft: CGFloat = 843
        let reach = TimelineScrollDateLabelGeometry.maximumIndicatorSlide(
            normalRightX: normalRight, thumbLeftX: thumbLeft)
        #expect(reach > 0)
        var farthest: CGFloat = 0
        for contactX in stride(from: CGFloat(-200), through: 1_000, by: 1) {
            let offset = TimelineScrollDateLabelGeometry.indicatorDragOffset(
                normalRightX: normalRight, thumbLeftX: thumbLeft, contactX: contactX, contactRadius: 18)
            #expect(offset <= reach + 0.0001, "contact \(contactX) slides \(offset), beyond the reach \(reach)")
            farthest = max(farthest, offset)
        }
        #expect(abs(farthest - reach) < 0.0001)
        // A thumb far right of the resting edge never pulls the label left of it.
        #expect(
            TimelineScrollDateLabelGeometry.maximumIndicatorSlide(normalRightX: 100, thumbLeftX: 500) == 0)
    }

    /// The band filter is strict: a region that only touches the label's trailing or leading edge, or has no
    /// height, cannot cover the label. A region that overlaps the frame by any amount does.
    @Test func onlyARegionOverlappingTheLabelFrameProducesABand() {
        let touchingTrailing = CGRect(x: 377, y: 100, width: 40, height: 50)
        let touchingLeading = CGRect(x: 257, y: 200, width: 40, height: 50)
        let noHeight = CGRect(x: 320, y: 300, width: 20, height: 0)
        let overlapping = CGRect(x: 370, y: 400, width: 40, height: 50)
        let bands = TimelineScrollDateLabelGeometry.bands(
            avoiding: [touchingTrailing, touchingLeading, noHeight, overlapping],
            trailingColumnFrom: 297, trailingEdge: 377)
        #expect(bands == [400...450])
    }

    /// A camera plateau on the trailing side edge of a phone in landscape is a full-height strip inside the
    /// trailing safe-area inset. The label's trailing edge stops one indicator gap left of the inset's leading
    /// edge, so the strip lies entirely beyond the label's frame and must not remove all room from the track
    /// (#1605). In portrait the same occlusion sits above the top safe area and never reaches the track.
    @Test func aLandscapeSideOcclusionInsideTheTrailingInsetLeavesRoomForTheLabel() {
        let width: CGFloat = 956
        let trailingInset: CGFloat = 62
        let height: CGFloat = 440
        let safeBottom: CGFloat = 21
        let sideOcclusion = CGRect(x: width - trailingInset, y: 0, width: trailingInset, height: height)
        let labelTrailingEdge = width - trailingInset - TimelineScrollDateLabelMotion.indicatorGap
        let bands = TimelineScrollDateLabelGeometry.bands(
            avoiding: [sideOcclusion], trailingColumnFrom: labelTrailingEdge - 80, trailingEdge: labelTrailingEdge)
        #expect(bands.isEmpty, "a region beyond the label's trailing edge never holds the label; bands \(bands)")
        let center = TimelineScrollDateLabelGeometry.centerY(
            thumbTop: 0, thumbLength: height - safeBottom, viewportTop: 0, viewportBottom: height - safeBottom,
            labelHeight: 33, avoiding: bands)
        #expect(center == (height - safeBottom) / 2)
    }

    /// Portrait stays unchanged: the camera island lies above the top safe area. It produces no band only for this
    /// test's own span (the trailing edge minus 80 pt). On a 393 pt wide iPhone the presenter's span, with the slide
    /// reach, is about 199 to 377 and does include the island at x 134 to 259. Its band 11...48 is harmless: it lies
    /// above the safe-area top 59, so the track starts below it and the label stays at the thumb center.
    @Test func aPortraitCameraIslandStaysLeftOfTheLabelFrame() {
        let width: CGFloat = 393
        let safeTop: CGFloat = 59
        let island = CGRect(x: 134, y: 11, width: 125, height: 37)
        let labelTrailingEdge = width - TimelineScrollDateLabelMotion.indicatorGap
        let bands = TimelineScrollDateLabelGeometry.bands(
            avoiding: [island], trailingColumnFrom: labelTrailingEdge - 80, trailingEdge: labelTrailingEdge)
        #expect(bands.isEmpty)
        // The label is placed at the thumb center, below the safe-area top.
        let center = TimelineScrollDateLabelGeometry.centerY(
            thumbTop: safeTop, thumbLength: 700, viewportTop: safeTop, viewportBottom: 800, labelHeight: 33,
            avoiding: bands)
        #expect(center == safeTop + 700 / 2)
    }

    @Test func theEndOfTheTrackStaysPlacedDespiteRounding() throws {
        // A native thumb at the bottom stays placed despite fractional viewport and label dimensions.
        let y = try #require(
            TimelineScrollDateLabelGeometry.centerY(
                thumbTop: 745.75 - 44.07, thumbLength: 44.07, viewportTop: 114.94, viewportBottom: 745.75,
                labelHeight: 44.07,
                avoiding: [435.21...446.74]))
        #expect(abs(y - (745.75 - 44.07 / 2)) < 0.001)
    }

    /// Deterministic random layouts: whenever some free segment can hold the label, every scroll fraction places it
    /// inside the track and outside every band.
    @Test func everyFractionPlacesTheLabelWhenAnySegmentHoldsIt() {
        var random = SplitMix64(seed: 0x777)
        var checked = 0
        for _ in 0..<20_000 {
            let top = random.next(in: 0...200)
            let bottom = top + random.next(in: 40...900)
            let height = random.next(in: 20...60)
            var bands: [ClosedRange<CGFloat>] = []
            for _ in 0..<Int(random.next(in: 0...2.99)) {
                let lower = random.next(in: top...bottom)
                bands.append(lower...(lower + random.next(in: 1...80)))
            }
            bands.sort { $0.lowerBound < $1.lowerBound }
            let fits = Self.freeSegments(top: top, bottom: bottom, bands: bands).contains {
                $0.upperBound - $0.lowerBound >= height
            }
            for fraction in [0, 0.25, 0.5, 0.999_999, 1, random.next(in: 0...1)] as [CGFloat] {
                let y = TimelineScrollDateLabelGeometry.centerY(
                    thumbTop: top + fraction * (bottom - top - height), thumbLength: height, viewportTop: top,
                    viewportBottom: bottom,
                    labelHeight: height, avoiding: bands)
                guard fits else {
                    #expect(y == nil)
                    continue
                }
                guard let y else {
                    Issue.record(
                        "no place for fraction \(fraction), track \(top)...\(bottom), height \(height), bands \(bands)")
                    return
                }
                let tolerance: CGFloat = 0.000_1
                #expect(y - height / 2 >= top - tolerance && y + height / 2 <= bottom + tolerance)
                for band in bands {
                    let clear =
                        y + height / 2 <= band.lowerBound + tolerance || y - height / 2 >= band.upperBound - tolerance
                    #expect(clear, "label at \(y) covers \(band)")
                }
                checked += 1
            }
        }
        #expect(checked > 50_000)
    }

    /// Reference free segments for the property test, computed independently from the production visitor.
    private static func freeSegments(
        top: CGFloat, bottom: CGFloat, bands: [ClosedRange<CGFloat>]
    ) -> [ClosedRange<CGFloat>] {
        var segments: [ClosedRange<CGFloat>] = []
        var cursor = top
        for band in bands where band.upperBound > cursor && band.lowerBound < bottom {
            if band.lowerBound > cursor { segments.append(cursor...band.lowerBound) }
            cursor = max(cursor, band.upperBound)
        }
        if cursor < bottom { segments.append(cursor...bottom) }
        return segments
    }

    @Test func returnsNilWhenNoSegmentHoldsTheLabel() {
        #expect(
            TimelineScrollDateLabelGeometry.centerY(
                thumbTop: 0, thumbLength: 30, viewportTop: 0, viewportBottom: 50, labelHeight: 30,
                avoiding: [10...40]) == nil)
    }
}

@Suite struct TimelineScrollDateLabelEligibilityTests {
    private func projection(
        query: String, names: [PhotoUID: String], semantic: Set<PhotoUID>? = nil
    ) -> TimelineSearchProjection {
        let calendar = Calendar(identifier: .gregorian)
        let items = (0..<3).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "n\($0)"),
                captureTime: calendar.date(from: DateComponents(year: 2026, month: 1 + $0, day: 1))!,
                mediaType: "image/jpeg")
        }
        let section = TimelineSection(id: "s", date: items[0].captureTime, title: "s", items: items)
        return TimelineSearchProjection(
            key: TimelineSearchProjectionKey(
                sourceRevision: 1, query: query,
                context: TimelineSearchContext(photoNames: PhotoNameIndex(names: names, revision: 1)),
                semanticMatches: semantic, refinement: .all),
            sections: [section])
    }

    @Test func libraryAndDateOrderedResultsShowTheLabel() {
        #expect(
            TimelineScrollDateLabelEligibility.showsLabel(
                isLoading: false, hasFailure: false, hasProjectionCriteria: false, resolvedProjection: nil))
        let dateOrdered = projection(query: "beach", names: [:])
        #expect(dateOrdered.isDateOrdered)
        #expect(
            TimelineScrollDateLabelEligibility.showsLabel(
                isLoading: false, hasFailure: false, hasProjectionCriteria: true, resolvedProjection: dateOrdered))
    }

    @Test func aFailedLoadShowsNoLabelEvenWithCachedPhotos() {
        #expect(
            !TimelineScrollDateLabelEligibility.showsLabel(
                isLoading: false, hasFailure: true, hasProjectionCriteria: false, resolvedProjection: nil))
        #expect(
            !TimelineScrollDateLabelEligibility.showsLabel(
                isLoading: false, hasFailure: true, hasProjectionCriteria: true,
                resolvedProjection: projection(query: "beach", names: [:])))
    }

    @Test func loadingPendingAndNameLedResultsShowNoLabel() {
        #expect(
            !TimelineScrollDateLabelEligibility.showsLabel(
                isLoading: true, hasFailure: false, hasProjectionCriteria: false, resolvedProjection: nil))
        #expect(
            !TimelineScrollDateLabelEligibility.showsLabel(
                isLoading: false, hasFailure: false, hasProjectionCriteria: true, resolvedProjection: nil),
            "a pending projection")
        let nameLed = projection(
            query: "IMG_0001", names: [PhotoUID(volumeID: "v", nodeID: "n0"): "IMG_0001.HEIC"],
            semantic: [PhotoUID(volumeID: "v", nodeID: "n1"), PhotoUID(volumeID: "v", nodeID: "n2")])
        #expect(nameLed.presentationItems.count == 3)
        #expect(!nameLed.isDateOrdered)
        #expect(
            !TimelineScrollDateLabelEligibility.showsLabel(
                isLoading: false, hasFailure: false, hasProjectionCriteria: true, resolvedProjection: nameLed))
    }
}

/// A builder whose builds finish only when the test releases them.
@MainActor
private final class GatedBuilder {
    private(set) var requested: [Int] = []
    private(set) var running = 0
    private(set) var maximumRunning = 0
    private var gates: [CheckedContinuation<Void, Never>] = []
    /// Set by a cancellation that reached a build.
    let cancellations = TimelineTestCounter()

    var build: TimelineScrollDateIndexScheduler.Builder {
        { [self] items, revision in
            let counter = cancellations
            await withTaskCancellationHandler {
                await self.wait(count: items.count)
            } onCancel: {
                counter.increment()
            }
            await self.finish()
            return TimelineScrollDateIndex.build(
                items: items, revision: revision, calendar: Calendar(identifier: .gregorian),
                locale: Locale(identifier: "en_US"))
        }
    }

    private func wait(count: Int) async {
        requested.append(count)
        running += 1
        maximumRunning = max(maximumRunning, running)
        await withCheckedContinuation { gates.append($0) }
    }

    private func finish() { running -= 1 }

    var waiting: Int { gates.count }

    func releaseAll() {
        let released = gates
        gates.removeAll()
        released.forEach { $0.resume() }
    }
}

@MainActor
@Suite struct TimelineScrollDateIndexSchedulerTests {
    @Test func refreshesDuringABuildCoalesceToTheNewestList() async {
        let gated = GatedBuilder()
        let scheduler = TimelineScrollDateIndexScheduler(build: gated.build)
        var received: [Int?] = []
        scheduler.onIndex = { received.append($0?.itemCount) }
        scheduler.update(items: scrollDateIndexItems(10))
        await settle(until: { gated.waiting == 1 })
        // Five refreshes arrive while the first build runs.
        for count in 11...15 { scheduler.update(items: scrollDateIndexItems(count)) }
        gated.releaseAll()
        await settle(until: { gated.waiting == 1 })
        gated.releaseAll()
        await settle(until: { received == [10, 15] })
        #expect(gated.requested == [10, 15], "the stale lists 11 to 14 are skipped")
        #expect(received == [10, 15], "every finished build reports, the newest last")
    }

    @Test func anEmptyListReportsNilAndDropsTheRunningBuild() async {
        let gated = GatedBuilder()
        let scheduler = TimelineScrollDateIndexScheduler(build: gated.build)
        var received: [Int?] = []
        scheduler.onIndex = { received.append($0?.itemCount) }
        scheduler.update(items: scrollDateIndexItems(10))
        await settle(until: { gated.waiting == 1 })
        scheduler.update(items: [])
        gated.releaseAll()
        await settle()
        #expect(received == [nil], "the old list's index never arrives after the empty list")
        #expect(gated.running == 0)
    }

    @Test func cancelStopsEveryLaterResult() async {
        let gated = GatedBuilder()
        let scheduler = TimelineScrollDateIndexScheduler(build: gated.build)
        var received: [Int?] = []
        scheduler.onIndex = { received.append($0?.itemCount) }
        scheduler.update(items: scrollDateIndexItems(10))
        await settle(until: { gated.waiting == 1 })
        scheduler.cancel()
        gated.releaseAll()
        await settle()
        #expect(received.isEmpty)
        // A later update starts a new build.
        scheduler.update(items: scrollDateIndexItems(3))
        await settle(until: { gated.waiting == 1 })
        gated.releaseAll()
        await settle(until: { received == [3] })
        #expect(received == [3])
    }
}

@MainActor
@Suite struct TimelineScrollDateLabelReplacementTests {
    @Test func aLookupOutsideTheMarkersKeepsTheLastMonth() {
        let calendar = timelineTestUTCCalendar
        let manual = ManualClock()
        let controller = TimelineScrollDateLabelController(clock: manual.clock)
        let photos = (0..<20).map {
            PhotoItem(
                uid: PhotoUID(volumeID: "v", nodeID: "n\($0)"),
                captureTime: calendar.date(from: DateComponents(year: 2026, month: 3, day: 1 + $0))!,
                mediaType: "image/jpeg")
        }
        controller.setIndex(
            TimelineScrollDateIndex.build(
                items: photos, revision: 1, calendar: calendar, locale: Locale(identifier: "en_US")))
        controller.setAnchor(flatIndex: 5)
        var offset = 0.0
        for _ in 0..<12 {
            controller.userMoved(offsetY: offset)
            manual.advance(by: 1 / 120)
            offset += 2_000 / 120
        }
        #expect(
            controller.presentation
                == .init(isVisible: true, text: "March 2026", fadeDuration: TimelineScrollDateLabelMotion.fadeIn.fast))
        // A refresh grew the list; its markers are still building, so index 30 lies outside the current ones.
        controller.setAnchor(flatIndex: 30)
        #expect(
            controller.presentation
                == .init(isVisible: true, text: "March 2026", fadeDuration: TimelineScrollDateLabelMotion.fadeIn.fast),
            "no flicker during a refresh")
    }
}

/// A small deterministic generator, so the property tests repeat exactly.
private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func next(in range: ClosedRange<CGFloat>) -> CGFloat {
        let unit = CGFloat(nextUInt64() >> 11) / CGFloat(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }
}

@MainActor
@Suite struct TimelineScrollDateIndexSchedulerCancellationTests {
    @Test func cancellingReachesTheBuildAndTheNextBuildWaitsForIt() async {
        let gated = GatedBuilder()
        let scheduler = TimelineScrollDateIndexScheduler(build: gated.build)
        var received: [Int?] = []
        scheduler.onIndex = { received.append($0?.itemCount) }
        scheduler.update(items: scrollDateIndexItems(10))
        await settle(until: { gated.waiting == 1 })
        scheduler.cancel()
        #expect(gated.cancellations.value == 1, "the cancellation reaches the running build")
        // A new list arrives while the cancelled build has not ended yet.
        scheduler.update(items: scrollDateIndexItems(4))
        await settle()
        #expect(gated.requested == [10], "the next build waits for the cancelled one")
        gated.releaseAll()
        await settle(until: { gated.waiting == 1 })
        #expect(gated.requested == [10, 4])
        #expect(gated.maximumRunning == 1, "never two builds at once")
        gated.releaseAll()
        await settle(until: { received == [4] })
        #expect(received == [4], "the cancelled build reports nothing")
    }

    @Test func theDefaultBuilderStopsWhenCancelled() async {
        let many = scrollDateIndexItems(200_000)
        let task = Task { await TimelineScrollDateIndexScheduler.detachedBuild(many, 1) }
        task.cancel()
        let index = await task.value
        #expect(index == nil, "a cancelled build returns no index")
    }
}

@Suite struct TimelineScrollDateLabelInputTests {
    @Test func hostDrivenAndLayoutMovementsNeverCount() {
        let counts = scrollDateMovementClassifier()
        #expect(!counts(.init(isHostDriven: true, isDragging: true), 0))
        #expect(!counts(.init(isLayout: true, isDecelerating: true), 0.01))
        #expect(!counts(.init(isTracking: true, isJump: true), 0.02))
    }

    @Test func touchDecelerationAndSystemAnimationsCount() {
        let counts = scrollDateMovementClassifier()
        #expect(counts(.init(isTracking: true), 0))
        #expect(counts(.init(isDragging: true), 0.01))
        #expect(counts(.init(isDecelerating: true), 0.02))
        #expect(counts(.init(isSystemAnimation: true), 0.03), "a keyboard page key")
    }

    @Test func onlyAContinuousUnflaggedMovementCounts() {
        let counts = scrollDateMovementClassifier()
        #expect(!counts(.init(), 0), "one jump alone is layout-like")
        #expect(counts(.init(), 0.008), "the next frame continues the movement")
        #expect(counts(.init(), 0.016))
        #expect(!counts(.init(), 0.5), "a later single change starts over")
        #expect(!counts(.init(isLayout: true), 0.508))
        #expect(!counts(.init(), 0.516), "a layout pass breaks the continuation")
    }

    @Test func jumpsCountOnlyWhileTheirAnimationRuns() {
        #expect(
            scrollDateMovementFixture(host: true, animating: true).isHostDriven, "the tab retap animation is a jump")
        #expect(
            scrollDateMovementFixture(system: true, animating: true).isHostDriven,
            "the status-bar scroll to top is a jump")
        #expect(!scrollDateMovementFixture(system: true, animating: true).isSystemAnimation)
        // A touch ended the jump animation without a callback: the stale flag must not swallow the person's flick.
        let interrupted = scrollDateMovementFixture(host: true, system: true, dragging: true, animating: false)
        #expect(!interrupted.isHostDriven)
        #expect(interrupted.isDragging)
        #expect(
            scrollDateMovementFixture(animating: true).isSystemAnimation, "a keyboard page key is the person's input")
        #expect(scrollDateMovementFixture(programmatic: true, animating: false).isHostDriven)
        #expect(
            !scrollDateMovementFixture(programmatic: true, animating: false).isJump,
            "generic host adjustments only reset speed")
        #expect(scrollDateMovementFixture(host: true, animating: true).isJump)
        #expect(scrollDateMovementFixture(system: true, animating: true).isJump)
        #expect(!interrupted.isJump)
        #expect(
            scrollDateMovementFixture(programmatic: true, animating: false, applyingJump: true).isJump,
            "a synchronous navigation jump")
        #expect(
            !scrollDateMovementFixture(host: true, animating: true, layout: true).isJump,
            "layout is not a navigation jump")
        #expect(
            !scrollDateMovementFixture(programmatic: true, animating: false, applyingJump: true, layout: true).isJump)
    }

    @Test func everySuppressingHostStateHidesTheLabel() {
        let showing = TimelineScrollDateLabelHostState(
            hasWindow: true, isActive: true, isBackgrounded: false, isTransforming: false, hasItems: true,
            isScrollable: true)
        #expect(!showing.suppressesLabel)
        var states: [TimelineScrollDateLabelHostState] = []
        for change in 0..<6 {
            var state = showing
            switch change {
            case 0: state.hasWindow = false
            case 1: state.isActive = false
            case 2: state.isBackgrounded = true
            case 3: state.isTransforming = true
            case 4: state.hasItems = false
            default: state.isScrollable = false
            }
            states.append(state)
        }
        #expect(states.allSatisfy { $0.suppressesLabel })
    }
}

@Suite struct TimelineScrollDateLabelTextSizeCacheTests {
    @Test func nativeMeasurementRunsOnceUntilInvalidation() {
        var cache = TimelineScrollDateLabelTextSizeCache(horizontalPadding: 12, verticalPadding: 6)
        var measurements = 0
        let first = cache.fittingSize {
            measurements += 1
            return CGSize(width: 106.2, height: 17.3)
        }
        let repeated = cache.fittingSize {
            measurements += 1
            return CGSize(width: 200, height: 25)
        }
        #expect(first == CGSize(width: 131, height: 30))
        #expect(repeated == first)
        #expect(measurements == 1)
        cache.invalidate()
        let resized = cache.fittingSize {
            measurements += 1
            return CGSize(width: 200, height: 25)
        }
        #expect(resized == CGSize(width: 224, height: 37))
        #expect(measurements == 2)
    }

    @Test func platformPaddingKeepsNativeContentFitting() {
        var cache = TimelineScrollDateLabelTextSizeCache(horizontalPadding: 10, verticalPadding: 6)
        let size = cache.fittingSize { CGSize(width: 110.201, height: 18) }
        #expect(size == CGSize(width: 131, height: 30))
        #expect(
            cache.contentFrame(in: CGRect(origin: .zero, size: size)) == CGRect(x: 10, y: 6, width: 111, height: 18))
    }
}

@MainActor
@Suite struct TimelineScrollDateLabelSessionTests {
    @Test func enablingUsesTheLatestContentAndDisablingDropsItsIndex() async throws {
        let gated = GatedBuilder()
        let controller = TimelineScrollDateLabelController(clock: ManualClock().clock, build: gated.build)
        let session = TimelineScrollDateLabelSession(controller: controller)
        let item = PhotoItem(
            uid: PhotoUID(volumeID: "v", nodeID: "item"), captureTime: Date(timeIntervalSince1970: 1_780_000_000),
            mediaType: "image/jpeg")
        session.contentChanged([item], replacesList: true)
        await settle()
        #expect(gated.requested.isEmpty, "disabled content does not build an index")
        session.setEnabled(true)
        await settle(until: { gated.waiting == 1 })
        try #require(gated.requested == [1], "enabling builds the retained content")
        gated.releaseAll()
        await settle(until: { controller.index != nil })
        #expect(controller.index?.itemCount == 1)
        session.setEnabled(false)
        #expect(controller.index == nil)
        session.contentChanged([item, item], replacesList: false)
        session.setEnabled(true)
        await settle(until: { gated.waiting == 1 })
        #expect(gated.requested == [1, 2], "re-enabling builds the newest content")
        gated.releaseAll()
        await settle(until: { controller.index?.itemCount == 2 })
        #expect(controller.index?.itemCount == 2)
    }

    // MARK: - Presentation shared by the native presenters

    /// Records what the session asks the native label to do, in order.
    @MainActor
    private final class RecordingDisplay: TimelineScrollDateLabelDisplay {
        var events: [String] = []
        private(set) var displayedText: String?
        private(set) var measurements = 0

        func setText(_ text: String) {
            displayedText = text
            events.append("text \(text)")
        }

        func prepareTextLayout() {
            measurements += 1
            events.append("measure")
        }

        func applyIndicatorOffset(of presentation: TimelineScrollDateLabelController.Presentation) {
            events.append("offset \(presentation.indicatorOffset)")
        }

        func setShown(_ shown: Bool, duration: TimeInterval?, changesVisibility: Bool) {
            let kind = changesVisibility ? "visibility" : "fade"
            events.append("\(kind) \(shown) \(duration.map { "\($0)" } ?? "now")")
        }

        func presentationDidApply() { events.append("applied") }
    }

    @MainActor
    private struct Shared {
        let manual = ManualClock()
        let controller: TimelineScrollDateLabelController
        let session: TimelineScrollDateLabelSession
        let display = RecordingDisplay()
        let items: [PhotoItem]

        /// Ten photos per month, January to April 2026.
        init(count: Int = 40) {
            controller = TimelineScrollDateLabelController(
                clock: manual.clock,
                build: { items, revision in
                    TimelineScrollDateIndex.build(
                        items: items, revision: revision, calendar: timelineTestUTCCalendar,
                        locale: Locale(identifier: "en_US"))
                })
            session = TimelineScrollDateLabelSession(controller: controller)
            items = (0..<count).map {
                PhotoItem(
                    uid: PhotoUID(volumeID: "v", nodeID: "n\($0)"),
                    captureTime: timelineTestUTCCalendar.date(
                        from: DateComponents(year: 2026, month: 1 + $0 / 10, day: 2))!,
                    mediaType: "image/jpeg")
            }
            session.attach(display, reduceMotion: false)
        }

        func month(_ flatIndex: Int) -> String? { controller.index?.month(containing: flatIndex)?.text }

        /// Turns the label on with the photos and waits for their months.
        func enable() async throws {
            session.contentChanged(items, replacesList: true)
            session.setEnabled(true)
            await settle(until: { controller.index != nil })
            try #require(controller.index != nil, "SETUP: the months are built")
        }

        /// A brisk scroll through the session, as a host forwards it.
        func flick() {
            var offset = 0.0
            for _ in 0..<12 {
                session.viewportMoved(.init(isTracking: true), offsetY: offset)
                manual.advance(by: 1 / 120)
                offset += 2_000 / 120
            }
        }
    }

    @Test func attachingWiresTheControllerAndForwardsReduceMotion() {
        let controller = TimelineScrollDateLabelController(clock: ManualClock().clock)
        let session = TimelineScrollDateLabelSession(controller: controller)
        let display = RecordingDisplay()
        session.attach(display, reduceMotion: true)
        #expect(controller.reduceMotion)
        #expect(controller.onChange != nil && controller.onIndexInstalled != nil)
        session.setReduceMotion(false)
        #expect(!controller.reduceMotion)
    }

    @Test func aShowSetsTheTextAndTheOffsetFadesInOnceAndThenLaysOut() async throws {
        let shared = Shared()
        try await shared.enable()
        shared.session.setAnchor(flatIndex: 25)
        shared.display.events.removeAll()
        shared.flick()
        let fade = try #require(shared.controller.presentation.fadeDuration, "SETUP: a normal show fades")
        let text = try #require(shared.month(25))
        #expect(shared.display.events == ["text \(text)", "offset 0.0", "visibility true \(fade)", "applied"])
        #expect(shared.session.isShown)
    }

    @Test func onlyAChangedFadeDurationRepeatsTheTransitionOfAnUnchangedVisibility() async throws {
        let shared = Shared()
        try await shared.enable()
        shared.session.setAnchor(flatIndex: 5)
        shared.flick()
        #expect(shared.session.isShown, "SETUP: the label shows")

        shared.display.events.removeAll()
        shared.session.setReduceMotion(true)
        let text = try #require(shared.month(5))
        #expect(
            shared.display.events == ["text \(text)", "offset 0.0", "fade true now", "applied"],
            "Reduce Motion during a fade ends the fade at once")

        shared.display.events.removeAll()
        shared.session.setAnchor(flatIndex: 35)
        let next = try #require(shared.month(35))
        #expect(next != text, "SETUP: another month")
        #expect(
            shared.display.events == ["text \(next)", "offset 0.0", "applied"],
            "a new month with the same visibility and fade starts no transition")
    }

    @Test func aHideEndsTheLabelAtOnce() async throws {
        let shared = Shared()
        try await shared.enable()
        shared.session.setAnchor(flatIndex: 5)
        shared.flick()
        #expect(shared.session.isShown, "SETUP: the label shows")
        shared.display.events.removeAll()
        shared.controller.hide()
        let transitions = shared.display.events.filter { $0.hasPrefix("visibility") || $0.hasPrefix("fade") }
        #expect(transitions == ["visibility false now"])
        #expect(shared.display.events.last == "applied")
        #expect(!shared.session.isShown)
    }

    @Test func newMonthsPrepareTheFirstMonthOnceAndOnlyBeforeAnyText() async throws {
        let shared = Shared()
        try await shared.enable()
        let first = try #require(shared.month(0))
        #expect(shared.display.displayedText == first, "the first month is shaped before any scroll")
        #expect(shared.display.measurements == 1)

        let previous = shared.controller.index
        shared.session.contentChanged(Array(shared.items.dropFirst(10)), replacesList: false)
        await settle(until: { shared.controller.index != previous })
        try #require(shared.controller.index != previous, "SETUP: the refreshed months are installed")
        #expect(shared.display.displayedText == first, "a label with text keeps it")
        #expect(shared.display.measurements == 1, "the text is measured once")
    }

    @Test func aDisabledLabelIgnoresMovementsAndAnchors() async throws {
        let shared = Shared()
        shared.session.contentChanged(shared.items, replacesList: true)
        shared.flick()
        #expect(!shared.controller.policy.isVisible, "a disabled label does not measure scrolling")
        shared.session.setAnchor(flatIndex: 25)

        try await shared.enable()
        shared.flick()
        #expect(!shared.controller.presentation.isVisible, "the anchor sent while disabled was ignored")
        shared.session.setAnchor(flatIndex: 25)
        #expect(shared.controller.presentation.isVisible, "CONTROL: an anchor of the enabled label shows it")
        #expect(shared.controller.presentation.text == shared.month(25))
    }

    @Test func noMonthReachesTheDisplayAfterRetiring() async throws {
        let retired = Shared()
        retired.session.contentChanged(retired.items, replacesList: true)
        retired.session.setEnabled(true)
        retired.session.retire()
        let control = Shared()
        try await control.enable()
        #expect(control.display.displayedText != nil, "CONTROL: built months reach a live display")
        await settle()
        #expect(retired.display.displayedText == nil && retired.display.measurements == 0)
        #expect(retired.display.events.isEmpty, "a retired label draws nothing: \(retired.display.events)")
    }
}

/// The contact state that every platform's native-indicator observer shares (#777).
@Suite struct TimelineScrollDateLabelIndicatorContactTests {
    private let thumb = CGRect(x: 434, y: 100, width: 3, height: 36)

    private func held(at y: CGFloat = 118) -> TimelineScrollDateLabelIndicatorContact {
        var contact = TimelineScrollDateLabelIndicatorContact()
        _ = contact.thumbDidLayout(thumb, clampedEnds: (false, false))
        #expect(contact.accepts(at: CGPoint(x: 435, y: y), radius: 0, viewportRightX: 440, effectiveAlpha: 1))
        contact.hold(at: CGPoint(x: 435, y: y), radius: 0)
        return contact
    }

    @Test func touchDownNeedsAThumbSnapshotAndVisibleOpacity() {
        var contact = TimelineScrollDateLabelIndicatorContact()
        let point = CGPoint(x: 435, y: 118)
        #expect(!contact.accepts(at: point, radius: 0, viewportRightX: 440, effectiveAlpha: 1), "no thumb yet")
        let stored = contact.thumbDidLayout(thumb, clampedEnds: (false, false))
        #expect(stored)
        #expect(contact.thumbRect == thumb)
        let boundary = TimelineScrollDateLabelMotion.indicatorContactAlphaThreshold
        #expect(!contact.accepts(at: point, radius: 0, viewportRightX: 440, effectiveAlpha: boundary))
        #expect(contact.accepts(at: point, radius: 0, viewportRightX: 440, effectiveAlpha: boundary.nextUp))
        #expect(!contact.isHeld, "acceptance alone holds nothing")
        let cleared = contact.thumbDidLayout(nil, clampedEnds: (false, false))
        #expect(cleared, "no hold, nothing ends")
        #expect(!contact.accepts(at: point, radius: 0, viewportRightX: 440, effectiveAlpha: 1), "the thumb is gone")
    }

    @Test func aZeroRadiusUsesTheSharedFallbackEnvelope() {
        var contact = TimelineScrollDateLabelIndicatorContact()
        _ = contact.thumbDidLayout(thumb, clampedEnds: (false, false))
        let fallback = TimelineScrollDateLabelMotion.indicatorFallbackRadius
        #expect(
            contact.accepts(at: CGPoint(x: 435, y: 100 - fallback), radius: 0, viewportRightX: 440, effectiveAlpha: 1))
        #expect(
            !contact.accepts(
                at: CGPoint(x: 435, y: (100 - fallback).nextDown), radius: 0, viewportRightX: 440, effectiveAlpha: 1))
    }

    @Test func aHeldContactContinuesThroughEitherCallbackOrder() {
        // The finger moves first, then the thumb follows.
        var touchFirst = held()
        let fingerMoved = touchFirst.move(to: CGPoint(x: 435, y: 218), radius: 0, atTop: false, atBottom: false)
        #expect(fingerMoved)
        let thumbFollowed = touchFirst.thumbDidLayout(thumb.offsetBy(dx: 0, dy: 100), clampedEnds: (false, false))
        #expect(thumbFollowed)
        let fingerMovedAgain = touchFirst.move(to: CGPoint(x: 435, y: 220), radius: 0, atTop: false, atBottom: false)
        #expect(fingerMovedAgain)
        #expect(touchFirst.isHeld)

        // The thumb moves first, then the finger sample arrives.
        var layoutFirst = held()
        let thumbMoved = layoutFirst.thumbDidLayout(thumb.offsetBy(dx: 0, dy: 100), clampedEnds: (false, false))
        #expect(thumbMoved)
        let fingerFollowed = layoutFirst.move(to: CGPoint(x: 435, y: 218), radius: 0, atTop: false, atBottom: false)
        #expect(fingerFollowed)
        #expect(layoutFirst.isHeld)
    }

    @Test func anOrdinaryPanSeparatesTheContactAndNeverBindsAgain() {
        var contact = held()
        let pending = contact.move(to: CGPoint(x: 435, y: 318), radius: 0, atTop: false, atBottom: false)
        #expect(pending, "one pending")
        let separated = contact.move(to: CGPoint(x: 435, y: 328), radius: 0, atTop: false, atBottom: false)
        #expect(!separated, "separated")
        #expect(!contact.isHeld)
        let rebound = contact.move(to: CGPoint(x: 435, y: 118), radius: 0, atTop: false, atBottom: false)
        #expect(!rebound, "no rebind")
        #expect(!contact.isHeld)
        let endedAgain = contact.end()
        #expect(!endedAgain, "the separation already ended it")
    }

    @Test func aLayoutThatLeavesTheFingerEndsTheHold() {
        var contact = held()
        let pending = contact.thumbDidLayout(thumb.offsetBy(dx: 0, dy: 300), clampedEnds: (false, false))
        #expect(pending, "the previous thumb still aligns: the finger sample may follow")
        let bothMissed = contact.thumbDidLayout(thumb.offsetBy(dx: 0, dy: 305), clampedEnds: (false, false))
        #expect(!bothMissed, "neither thumb aligns with the finger")
        #expect(!contact.isHeld)
        var missing = held()
        let thumbGone = missing.thumbDidLayout(nil, clampedEnds: (false, false))
        #expect(!thumbGone, "a missing thumb ends the hold")
        #expect(!missing.isHeld)
    }

    @Test func aHoldSurvivesAFadeBecauseOnlyGeometryDecidesContinuation() {
        var contact = held()
        // The rendered opacity is a touch-down input only; geometry alone keeps the hold.
        let unchangedThumb = contact.thumbDidLayout(thumb, clampedEnds: (false, false))
        #expect(unchangedThumb)
        let movedAfterFade = contact.move(to: CGPoint(x: 430, y: 120), radius: 0, atTop: false, atBottom: false)
        #expect(movedAfterFade)
        #expect(contact.isHeld)
    }

    @Test func onlyTheClampedEndStaysOpenDuringAHold() {
        for (top, bottom) in [(true, false), (false, true)] {
            var contact = held()
            let beyond: CGFloat = top ? -200 : 500
            let beyondEnd = contact.move(to: CGPoint(x: 435, y: beyond), radius: 0, atTop: top, atBottom: bottom)
            #expect(beyondEnd)
            let furtherBeyond = contact.move(
                to: CGPoint(x: 435, y: beyond * 1.5), radius: 0, atTop: top, atBottom: bottom)
            #expect(furtherBeyond)
            let clampedLayout = contact.thumbDidLayout(thumb, clampedEnds: (top, bottom))
            #expect(clampedLayout, "an unchanged clamped thumb")
            let returned = contact.move(to: CGPoint(x: 435, y: 118), radius: 0, atTop: top, atBottom: bottom)
            #expect(returned, "return")
            #expect(contact.isHeld)

            var opposite = held()
            let other: CGFloat = top ? 500 : -200
            let towardOtherEnd = opposite.move(to: CGPoint(x: 435, y: other), radius: 0, atTop: top, atBottom: bottom)
            #expect(towardOtherEnd)
            let beyondOtherEnd = opposite.move(
                to: CGPoint(x: 435, y: other * 1.5), radius: 0, atTop: top, atBottom: bottom)
            #expect(!beyondOtherEnd)
        }
    }

    @Test func theClampedEndsAreReadOnlyWhileAContactIsHeld() {
        final class Reads { var count = 0 }
        let reads = Reads()
        func ends() -> (top: Bool, bottom: Bool) {
            reads.count += 1
            return (false, false)
        }
        var free = TimelineScrollDateLabelIndicatorContact()
        let stored = free.thumbDidLayout(thumb, clampedEnds: ends())
        #expect(stored)
        #expect(reads.count == 0, "without a hold, the adapter's scroll range is not read")
        var holding = held()
        let followed = holding.thumbDidLayout(thumb.offsetBy(dx: 0, dy: 10), clampedEnds: ends())
        #expect(followed)
        #expect(reads.count == 1, "a held contact reads the ends once for each layout")
    }

    @Test func endingReportsTheContactExactlyOnce() {
        var contact = held()
        let first = contact.end()
        #expect(first)
        let second = contact.end()
        #expect(!second)
        #expect(!contact.isHeld)
        #expect(contact.thumbRect == thumb, "the shared thumb snapshot outlives the contact")
    }

    @Test func clampedEndsAllowHalfADevicePixel() {
        let range: ClosedRange<CGFloat> = 0...1_000.25
        for (scale, offset, top, bottom) in [
            (CGFloat(2), CGFloat(0), true, false),
            (2, 0.125, true, false),  // A quarter pixel inside the top.
            (2, 0.25, true, false),  // Exactly half a pixel.
            (2, CGFloat(0.25).nextUp, false, false),
            (2, 1_000.125, false, true),  // A quarter pixel short of the fractional bottom.
            (2, 1_000, false, true),  // Exactly half a pixel short.
            (2, CGFloat(1_000).nextDown, false, false),
            (2, 1_000.25, false, true),
            (1, 999.75, false, true),  // Half a pixel at 1x is half a point.
            (1, CGFloat(999.75).nextDown, false, false),
            (3, 1_000.25 - 0.5 / 3, false, true),
        ] {
            let ends = TimelineScrollDateLabelGeometry.clampedEnds(offset: offset, range: range, scale: scale)
            #expect(ends.top == top && ends.bottom == bottom, "offset \(offset) at \(scale)x")
        }
        let collapsed = TimelineScrollDateLabelGeometry.clampedEnds(offset: 0, range: 0...0, scale: 2)
        #expect(collapsed.top && collapsed.bottom, "content that does not scroll sits at both ends")
    }
}

@MainActor
@Suite struct TimelineScrollDateLabelControllerContactTests {
    @Test func aContactSampleUsesTheSharedOffsetAndReportsTheHold() {
        let controller = TimelineScrollDateLabelController()
        let fallback = TimelineScrollDateLabelMotion.indicatorFallbackRadius
        #expect(controller.indicatorContact(atX: 770, radius: 0, normalRightX: 744, thumbLeftX: 785, began: true))
        let expected = TimelineScrollDateLabelGeometry.indicatorDragOffset(
            normalRightX: 744, thumbLeftX: 785, contactX: 770, contactRadius: fallback)
        #expect(expected > 0, "SETUP: the finger moves the label")
        #expect(controller.policy.indicatorOffset == expected)
        #expect(abs(expected - (744 - (770 - fallback - TimelineScrollDateLabelMotion.indicatorFingerGap))) < 0.000_001)
        #expect(controller.indicatorContact(atX: 760, radius: 0, normalRightX: 744, thumbLeftX: 785, began: false))
        #expect(
            controller.policy.indicatorOffset
                == TimelineScrollDateLabelGeometry.indicatorDragOffset(
                    normalRightX: 744, thumbLeftX: 785, contactX: 760, contactRadius: 0))
        controller.indicatorDragEnded()
        #expect(!controller.indicatorContact(atX: 760, radius: 0, normalRightX: 744, thumbLeftX: 785, began: false))
        controller.suppress()
        #expect(!controller.indicatorContact(atX: 770, radius: 0, normalRightX: 744, thumbLeftX: 785, began: true))
    }

    @Test func theSlideMovesAHiddenLabelAtOnceAndFollowsOnlyAHeldContactDirectly() {
        typealias Slide = TimelineScrollDateLabelController.IndicatorSlide
        let controller = TimelineScrollDateLabelController()
        let animated = TimelineScrollDateLabelController.Presentation(
            isVisible: true, text: "May 2026", fadeDuration: 0.2, slideDuration: 0.22, indicatorOffset: 30)
        let immediate = TimelineScrollDateLabelController.Presentation(
            isVisible: true, text: "May 2026", fadeDuration: nil, slideDuration: nil, indicatorOffset: 30)

        #expect(
            controller.indicatorSlide(for: animated, currentOffset: 0, labelHidden: true)
                == Slide(offset: 30, duration: nil, tracking: false), "a hidden label fades in beside the contact")
        #expect(
            controller.indicatorSlide(for: animated, currentOffset: 0, labelHidden: false)
                == Slide(offset: 30, duration: 0.22, tracking: false), "a visible label slides; no contact is held")
        #expect(
            controller.indicatorSlide(for: animated, currentOffset: 30, labelHidden: false) == nil,
            "a label at its target keeps its running slide")
        #expect(
            controller.indicatorSlide(for: immediate, currentOffset: 30, labelHidden: false)
                == Slide(offset: 30, duration: nil, tracking: false), "an immediate presentation always applies")

        controller.indicatorDragBegan(offset: 30, radius: 18.15)
        #expect(controller.policy.isIndicatorDragging, "SETUP: a contact is held")
        #expect(
            controller.indicatorSlide(for: animated, currentOffset: 0, labelHidden: false)
                == Slide(offset: 30, duration: 0.22, tracking: true), "a held contact tracks a visible label")
        #expect(
            controller.indicatorSlide(for: animated, currentOffset: 0, labelHidden: true)
                == Slide(offset: 30, duration: nil, tracking: false), "a hidden label never tracks")
        controller.reduceMotion = true
        #expect(
            controller.indicatorSlide(for: immediate, currentOffset: 0, labelHidden: false)
                == Slide(offset: 30, duration: nil, tracking: false), "Reduce Motion moves at once")
    }
}
