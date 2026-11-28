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
}
