import CoreGraphics
import Testing

@testable import GridCore

@Suite struct GridTopAccessoryMotionTests {
    @Test func aMoveWithoutDurationTakesTheHeightAtOnce() {
        var motion = GridTopAccessoryMotion()

        let moved = motion.move(to: 120, duration: 0, now: 10)

        #expect(moved)
        #expect(motion.current == 120)
        #expect(!motion.isMoving)
    }

    @Test func aTimedMoveEasesOutAndEndsExactlyOnTheTarget() {
        var motion = GridTopAccessoryMotion()
        _ = motion.move(to: 100, duration: 0.4, now: 10)
        #expect(motion.isMoving)
        #expect(motion.current == 0)

        let quarter = motion.advance(to: 10.1)
        let half = motion.advance(to: 10.2)
        // Ease-out: more than a linear share early on, always growing.
        #expect(quarter > 25)
        #expect(half > quarter)
        #expect(half < 100)

        let end = motion.advance(to: 10.6)
        #expect(end == 100)
        #expect(!motion.isMoving)
    }

    @Test func aNewTargetStartsFromTheCurrentHeight() {
        var motion = GridTopAccessoryMotion()
        _ = motion.move(to: 100, duration: 0.4, now: 0)
        let reached = motion.advance(to: 0.2)

        _ = motion.move(to: 0, duration: 0.4, now: 0.2)

        #expect(motion.current == reached)
        let back = motion.advance(to: 0.3)
        let end = motion.advance(to: 0.7)
        #expect(back < reached)
        #expect(end == 0)
    }

    @Test func theSameTargetChangesNothingAndFinishJumpsToTheTarget() {
        var motion = GridTopAccessoryMotion()
        _ = motion.move(to: 80, duration: 0.4, now: 0)
        let movedAgain = motion.move(to: 80, duration: 0.4, now: 0.1)
        #expect(!movedAgain)

        motion.finish()

        #expect(motion.current == 80)
        #expect(!motion.isMoving)
    }

    @Test func aNegativeHeightCountsAsNoArea() {
        var motion = GridTopAccessoryMotion()
        let moved = motion.move(to: -5, duration: 0, now: 0)
        #expect(!moved)
        #expect(motion.current == 0)
    }

    /// Only opening and closing animate: the area of a library that stays open changes its height at once, for
    /// example after a rotation or a text size change.
    @Test func closingAnimatesToNoSpace() {
        var motion = GridTopAccessoryMotion()
        _ = motion.move(to: 200, duration: 0, now: 0)
        let moved = motion.move(to: 0, duration: 0.4, now: 1)
        #expect(moved)
        #expect(motion.isMoving)
        let end = motion.advance(to: 1.4)
        #expect(end == 0)
    }

    @Test func aResizeOfTheOpenAreaAppliesAtOnce() {
        var motion = GridTopAccessoryMotion()
        _ = motion.move(to: 200, duration: 0, now: 0)

        let moved = motion.move(to: 160, duration: 0.4, now: 1)

        #expect(moved)
        #expect(motion.current == 160)
        #expect(!motion.isMoving)
    }

    /// A new height while the area opens redirects the move: it continues from where the rows are and still ends
    /// when the opening ends, so the rows never start over.
    @Test func aNewHeightDuringTheOpeningRedirectsTheMoveWithinItsTime() {
        var motion = GridTopAccessoryMotion()
        _ = motion.move(to: 8, duration: 0.4, now: 0)
        _ = motion.advance(to: 0.1)

        let moved = motion.move(to: 200, duration: 0.4, now: 0.1)

        #expect(moved)
        #expect(motion.isMoving)
        let next = motion.advance(to: 0.2)
        #expect(next > 8 && next < 200)
        let end = motion.advance(to: 0.4)
        #expect(end == 200)
    }

    /// Closing right after opening moves like the area itself: over the full duration from where the rows are.
    @Test func aCloseDuringTheOpeningTakesTheFullDuration() {
        var motion = GridTopAccessoryMotion()
        _ = motion.move(to: 200, duration: 0.4, now: 0)
        let reached = motion.advance(to: 0.35)

        let moved = motion.move(to: 0, duration: 0.4, now: 0.35)

        #expect(moved)
        let shortly = motion.advance(to: 0.4)
        #expect(shortly > 0 && shortly < reached)
        let end = motion.advance(to: 0.75)
        #expect(end == 0)
    }

    @Test func aReopenDuringTheClosingTakesTheFullDuration() {
        var motion = GridTopAccessoryMotion()
        _ = motion.move(to: 200, duration: 0, now: 0)
        _ = motion.move(to: 0, duration: 0.4, now: 1)
        let reached = motion.advance(to: 1.3)

        let moved = motion.move(to: 180, duration: 0.4, now: 1.3)

        #expect(moved)
        let shortly = motion.advance(to: 1.4)
        #expect(shortly > reached && shortly < 180)
        let end = motion.advance(to: 1.7)
        #expect(end == 180)
    }
}
