import Foundation
import PhotosCore
import Testing

@MainActor @Suite struct ContinuedTaskSubmissionTests {
    /// The scheduler as the submission sees it: registrations, submissions and their answers.
    @MainActor private final class Scheduler {
        var sceneActive = true
        var registrationSucceeds = true
        var submitError: (any Error)?
        var beforeAnswer: (() -> Void)?
        var onSlotReleased: (() -> Void)?
        /// The scheduler answers off the main thread, as `submitTaskRequest(_:)` from iOS 27 does.
        var answersOffTheMainThread = false
        private(set) var registered: [String] = []
        private(set) var submitted: [String] = []
        private var counter = 0

        func makeSubmission() -> ContinuedTaskSubmission {
            ContinuedTaskSubmission(
                kind: .continuedBackup,
                isSceneActive: { [unowned self] in sceneActive },
                makeIdentifier: { [unowned self] in
                    counter += 1
                    return "continued.\(counter)"
                },
                register: { [unowned self] identifier in
                    registered.append(identifier)
                    return registrationSucceeds
                },
                blocking: { [unowned self] identifier in
                    submitted.append(identifier)
                    let error = submitError
                    beforeAnswer?()
                    if let error { throw error }
                },
                offMainThread: { [unowned self] identifier in
                    guard answersOffTheMainThread else { return nil }
                    submitted.append(identifier)
                    let error = submitError.map { _ in CocoaError(.featureUnsupported) }
                    return {
                        try await Task.sleep(for: .milliseconds(10))
                        if let error { throw error }
                    }
                },
                onSlotReleased: { [unowned self] in onSlotReleased?() },
                log: BackgroundWorkLog { _, _ in })
        }
    }

    @Test func theEndOfTheTaskLeavesRoomForTheNextRun() {
        let scheduler = Scheduler()
        let submission = scheduler.makeSubmission()
        scheduler.sceneActive = false
        submission.consider(runID: "A")
        scheduler.sceneActive = true
        submission.consider(runID: nil)
        #expect(!submission.hasActiveTask)

        submission.consider(runID: "A")
        submission.consider(runID: nil)
        submission.consider(runID: "B")
        scheduler.onSlotReleased = { [weak submission] in submission?.consider(runID: "B") }

        submission.taskEnded("an-earlier-task")
        #expect(submission.hasActiveTask, "only the current task's end counts")
        submission.taskEnded("continued.1")
        #expect(submission.isCurrent("continued.2"), "an eligible replacement is reconsidered when the slot frees")
        #expect(scheduler.submitted == ["continued.1", "continued.2"])
    }

    @Test func aRefusedSubmissionLeavesRoomForTheNextRunWithANewIdentifier() {
        let scheduler = Scheduler()
        let submission = scheduler.makeSubmission()
        scheduler.submitError = CocoaError(.featureUnsupported)
        scheduler.beforeAnswer = { [weak scheduler, weak submission] in
            scheduler?.beforeAnswer = nil
            scheduler?.submitError = nil
            submission?.consider(runID: nil)
            submission?.consider(runID: "B")
        }
        scheduler.onSlotReleased = { [weak submission] in submission?.consider(runID: "B") }

        submission.consider(runID: "A")
        #expect(scheduler.registered == ["continued.1", "continued.2"])
        #expect(submission.isCurrent("continued.2"), "refusing the old request leaves room for the replacement")
    }

    @Test func endingTheLiveActivityPreventsAnotherSubmissionUntilRelaunch() {
        let scheduler = Scheduler()
        let submission = scheduler.makeSubmission()
        scheduler.onSlotReleased = { [weak submission] in submission?.consider(runID: "B") }
        submission.consider(runID: "A")
        submission.expirationHandler(for: "an-earlier-task")()
        #expect(submission.isCurrent("continued.1"))
        submission.expirationHandler(for: "continued.1")()
        submission.taskEnded("continued.1")

        submission.foregroundDidResume()
        submission.consider(runID: "B")
        #expect(!submission.hasActiveTask)
        #expect(scheduler.submitted == ["continued.1"])

        let restarted = scheduler.makeSubmission()
        restarted.consider(runID: "B")
        #expect(restarted.isCurrent("continued.2"))
    }

    @Test func aRunningBackupCanSubmitWhenItsSceneReturns() {
        let scheduler = Scheduler()
        let submission = scheduler.makeSubmission()
        scheduler.sceneActive = false
        submission.consider(runID: "A")
        #expect(!submission.hasActiveTask)

        scheduler.sceneActive = true
        scheduler.submitError = CocoaError(.featureUnsupported)
        submission.consider(runID: "A")
        #expect(!submission.hasActiveTask)
        submission.consider(runID: nil)
        submission.consider(runID: "A")
        #expect(scheduler.submitted == ["continued.1"], "a transfer gap does not repeat a refusal for the same run")

        scheduler.submitError = nil
        submission.consider(runID: "B")
        #expect(submission.isCurrent("continued.2"), "another run is still eligible")
        submission.taskEnded("continued.2")
        submission.foregroundDidResume()
        submission.consider(runID: "B")
        #expect(submission.isCurrent("continued.3"), "a real foreground return may try the current run again")
    }
}
