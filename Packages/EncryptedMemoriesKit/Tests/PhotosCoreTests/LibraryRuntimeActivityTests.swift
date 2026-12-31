import Foundation
import Testing

@testable import PhotosCore

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

@Suite struct LibraryRuntimeActivityTests {
    @Test func independentActivitiesCannotClearEachOthersDemand() {
        let state = LibraryRuntimeState()
        let first = state.beginActivity(.videoPlayback)
        let second = state.beginActivity(.videoPlayback)
        let transfer = state.beginActivity(.userTransfer)
        state.update { $0.hasVisibleMediaDemand = false }
        #expect(state.snapshot().activeVideoPlaybackCount == 2)
        #expect(state.snapshot().activeUserTransferCount == 1)
        first.end()
        first.end()
        #expect(state.snapshot().activeVideoPlaybackCount == 1)
        second.end()
        #expect(state.snapshot().activeVideoPlaybackCount == 0)
        #expect(state.snapshot().activeUserTransferCount == 1)
        transfer.end()
        #expect(state.snapshot().activeUserTransferCount == 0)
    }

    #if DEBUG
        @Test func aSelectionOfUploadsEndsOnlyAfterItsLastFile() async {
            let state = LibraryRuntimeState()
            let first = state.beginActivity(.userTransfer)
            let pauses = Counter()
            let (started, start) = AsyncStream<LibraryRuntimeActivityRegistration>.makeStream()
            let (decisions, decide) = AsyncStream<Bool>.makeStream()
            let observedWaiting: @Sendable () -> Void = { decide.yield(true) }
            let ended = Task {
                await LibraryRuntimeState.$observedContinuingUserTransfer.withValue(observedWaiting) {
                    await state.userTransfersEnded {
                        pauses.increment()
                        guard pauses.value == 1 else { return }
                        start.yield(state.beginActivity(.userTransfer))
                        start.finish()
                    }
                }
                decide.yield(false)
            }
            first.end()
            var files = started.makeAsyncIterator()
            let second = await files.next()
            var waiter = decisions.makeAsyncIterator()
            #expect(await waiter.next() == true, "the grace still holds while the second file runs")
            #expect(state.snapshot().activeUserTransferCount == 1)
            second?.end()
            await ended.value
            #expect(state.snapshot().activeUserTransferCount == 0)
        }
    #endif

    @Test func oldAccountActivityCannotEndNewAccountDemand() {
        let state = LibraryRuntimeState()
        let old = state.beginActivity(.videoPlayback)
        #expect(old.isActive)
        state.beginNewGeneration()
        #expect(!old.isActive)
        let current = state.beginActivity(.videoPlayback)
        #expect(current.isActive)
        old.end()
        #expect(state.snapshot().activeVideoPlaybackCount == 1)
        current.end()
        #expect(!current.isActive)
        #expect(state.snapshot().activeVideoPlaybackCount == 0)
    }

    @Test func aRunningUploadIsCountedAndDoesNotMakeAutomaticWorkWait() {
        let state = LibraryRuntimeState()
        let first = state.beginActivity(.upload)
        let second = state.beginActivity(.upload)
        #expect(state.runningUploadCount() == 2)
        #expect(state.snapshot().activeUserTransferCount == 0)
        // The backup prepares its next item while one uploads; an upload must not hold that preparation back.
        let preparation = LibraryWorkRequest(workload: .backupHashing, intent: .automatic, memoryClass: .small)
        #expect(LibraryResourcePolicy().budget(for: preparation, snapshot: state.snapshot()).isAdmitted)
        first.end()
        first.end()
        #expect(state.runningUploadCount() == 1)
        second.end()
        #expect(state.runningUploadCount() == 0)
    }

    @Test func aRunningUploadPublishesNoSnapshot() async throws {
        // Every published snapshot wakes the subscribers and restarts the recovery wait of the resource coordinator;
        // uploads start and end all the time.
        let state = LibraryRuntimeState()
        var updates = state.updates().makeAsyncIterator()
        _ = await updates.next()  // the current state
        // The consumer counts what it receives until the heat change, which ends it.
        let consumer = Task { () -> Int in
            var received = 0
            while let snapshot = await updates.next() {
                received += 1
                if snapshot.thermalLevel == .serious { break }
            }
            return received
        }
        // The consumer waits for the next snapshot, so a published one reaches it and is not merged with the next.
        for _ in 0..<1_000 { await Task.yield() }
        let upload = state.beginActivity(.upload)
        #expect(state.runningUploadCount() == 1)
        upload.end()
        #expect(state.runningUploadCount() == 0)
        state.update { $0.thermalLevel = .serious }
        #expect(await consumer.value == 1, "only the heat change reached the subscriber")
    }

    @Test func aNewGenerationEndsEveryUploadRegistration() {
        let state = LibraryRuntimeState()
        let old = state.beginActivity(.upload)
        state.beginNewGeneration()
        #expect(!old.isActive)
        #expect(state.runningUploadCount() == 0)
        old.end()
        #expect(state.runningUploadCount() == 0)
    }

    @Test func activePlaybackAndTransfersYieldAutomaticWorkButAllowInteractiveSearch() {
        for activity in [LibraryRuntimeActivity.videoPlayback, .userTransfer, .search] {
            let state = LibraryRuntimeState()
            let registration = state.beginActivity(activity)
            let policy = LibraryResourcePolicy()
            let automatic = LibraryWorkRequest(workload: .mlInference, intent: .automatic, memoryClass: .small)
            let interactive = LibraryWorkRequest(workload: .mlInference, intent: .interactive, memoryClass: .small)
            #expect(!policy.budget(for: automatic, snapshot: state.snapshot()).isAdmitted)
            #expect(policy.budget(for: interactive, snapshot: state.snapshot()).isAdmitted)
            registration.end()
            #expect(policy.budget(for: automatic, snapshot: state.snapshot()).isAdmitted)
        }
    }

    @Test func releasingAnOwnerReleasesItsActivity() {
        let state = LibraryRuntimeState()
        var owner: LibraryRuntimeActivityRegistration? = state.beginActivity(.search)
        #expect(owner != nil)
        #expect(state.snapshot().activeSearchCount == 1)
        owner = nil
        #expect(state.snapshot().activeSearchCount == 0)
    }
}
