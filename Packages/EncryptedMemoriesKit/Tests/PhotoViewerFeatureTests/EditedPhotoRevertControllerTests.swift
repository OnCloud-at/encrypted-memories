import PhotosCore
import XCTest

@testable import PhotoViewerCore

@MainActor
final class EditedPhotoRevertControllerTests: XCTestCase {
    private struct Boom: Error {}

    // MARK: - Confirmation

    func testCancelChangesNothingAndTheNextConfirmStartsNothing() async {
        let controller = EditedPhotoRevertController()
        let runs = Counter()
        controller.request()
        controller.cancel()
        XCTAssertEqual(controller.phase, .idle)

        controller.confirm(perform: { await runs.increment() }, onSuccess: {})
        await controller.current?.value

        let count = await runs.value
        XCTAssertEqual(count, 0, "a cancelled confirmation never starts the revert")
        XCTAssertEqual(controller.phase, .idle)
    }

    func testConfirmWithoutARequestStartsNothing() async {
        let controller = EditedPhotoRevertController()
        let runs = Counter()
        controller.confirm(perform: { await runs.increment() }, onSuccess: {})
        await controller.current?.value
        let count = await runs.value
        XCTAssertEqual(count, 0)
        XCTAssertEqual(controller.phase, .idle)
    }

    // MARK: - Single flight

    /// A repeated tap on "Revert" while the first revert runs starts one revert only.
    func testARepeatedConfirmWhileTheRevertRunsStartsOneRevert() async {
        let controller = EditedPhotoRevertController()
        let runs = Counter()
        let gate = Gate()
        controller.request()
        controller.confirm(
            perform: {
                await runs.increment()
                await gate.wait()
            }, onSuccess: {})
        let started = await gate.waitUntilEntered()
        XCTAssertTrue(started, "the revert did not start")
        XCTAssertEqual(controller.phase, .running)

        controller.confirm(perform: { await runs.increment() }, onSuccess: {})
        controller.request()
        XCTAssertEqual(controller.phase, .running, "a request while the revert runs changes nothing")
        await gate.open()
        await controller.current?.value

        let count = await runs.value
        XCTAssertEqual(count, 1)
        XCTAssertEqual(controller.phase, .idle)
    }

    // MARK: - Result

    /// A failure shows once and offers no retry: while it shows, neither a request nor a confirm starts anything.
    func testAFailureShowsOnceAndOffersNoRetry() async {
        let controller = EditedPhotoRevertController()
        let runs = Counter()
        var successes = 0
        controller.request()
        controller.confirm(
            perform: {
                await runs.increment()
                throw Boom()
            }, onSuccess: { successes += 1 })
        await controller.current?.value
        XCTAssertEqual(controller.phase, .failed)
        XCTAssertTrue(controller.showsFailure)
        XCTAssertEqual(successes, 0)

        controller.request()
        controller.confirm(perform: { await runs.increment() }, onSuccess: {})
        await controller.current?.value
        XCTAssertEqual(controller.phase, .failed, "no retry while the failure shows")
        let runsWhileFailed = await runs.value
        XCTAssertEqual(runsWhileFailed, 1)

        controller.dismissFailure()
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(controller.showsFailure, "the failure does not come back")
    }

    // MARK: - The revert of one photo

    private let main = PhotoItem(
        uid: PhotoUID(volumeID: "own", nodeID: "edited"), captureTime: Date(timeIntervalSince1970: 1),
        mediaType: "image/jpeg")
    private let original = PhotoItem(
        uid: PhotoUID(volumeID: "own", nodeID: "original"), captureTime: Date(timeIntervalSince1970: 1),
        mediaType: "image/heic")

    func testTheRevertOfOnePhotoCallsTheReverterThenTheHostWorkThenOnSuccess() async {
        let controller = EditedPhotoRevertController()
        let reverter = SpyReverter()
        let events = Events()
        controller.request()

        controller.confirm(
            main: main, original: original, reverter: reverter,
            onReverted: { photo in await events.add("reverted \(photo.uid.nodeID)") },
            onSuccess: { Task { await events.add("success") } })
        await controller.current?.value
        // `onSuccess` hops through a task; wait for its event.
        for _ in 0..<50 where await events.count < 2 { await Task.yield() }

        let calls = await reverter.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.main.uid, main.uid)
        XCTAssertEqual(calls.first?.original.uid, original.uid)
        let order = await events.all
        XCTAssertEqual(order, ["reverted edited", "success"], "the host work comes before the success callback")
        XCTAssertEqual(controller.phase, .idle)
    }

    func testAFailedRevertRunsNeitherTheHostWorkNorOnSuccess() async {
        let controller = EditedPhotoRevertController()
        let reverter = SpyReverter(error: Boom())
        let events = Events()
        controller.request()

        controller.confirm(
            main: main, original: original, reverter: reverter,
            onReverted: { _ in await events.add("reverted") },
            onSuccess: { Task { await events.add("success") } })
        await controller.current?.value
        await Task.yield()

        let order = await events.all
        XCTAssertEqual(order, [])
        XCTAssertEqual(controller.phase, .failed)
    }

    // MARK: - Paging

    /// The viewer closes while the revert runs. The production success closure captures the viewer, the viewer keeps its
    /// model, and the model keeps the controller, so the controller never goes away by itself: a weak reference alone
    /// does not stop the callback. The test captures the controller in `onSuccess` the way production does, and the
    /// viewer's teardown detaches it. The work that belongs to every outcome runs in `perform` and still happens.
    func testADetachedControllerRunsNoSuccessCallbackButTheHostWorkStillRuns() async {
        let controller = EditedPhotoRevertController()
        let gate = Gate()
        let callbacks = Counter()
        let hostWork = Counter()
        controller.request()
        controller.confirm(
            perform: {
                await gate.wait()
                await hostWork.increment()
            },
            onSuccess: { [controller] in
                _ = controller
                Task { await callbacks.increment() }
            })
        let started = await gate.waitUntilEntered()
        XCTAssertTrue(started, "the revert did not start")

        controller.detach()
        await gate.open()
        await controller.current?.value
        for _ in 0..<20 { await Task.yield() }

        let work = await hostWork.value
        let count = await callbacks.value
        XCTAssertEqual(work, 1, "the host work of the revert runs although the viewer closed")
        XCTAssertEqual(count, 0, "a detached controller runs no success callback")
        XCTAssertEqual(controller.phase, .idle)
    }

    // MARK: - A failure after the viewer closed

    /// The viewer closes while the revert runs and the revert fails: the host hears of it once, and nothing waits to
    /// show a second time. The controller shows no failure of its own, because no viewer is left to draw it.
    func testAFailureAfterTheViewerClosedReachesTheHostOnce() async {
        let controller = EditedPhotoRevertController()
        let gate = Gate()
        var hostCalls = 0
        var successes = 0
        controller.request()
        controller.confirm(
            perform: {
                await gate.wait()
                throw Boom()
            }, onSuccess: { successes += 1 }, onFailureAfterClose: { hostCalls += 1 })
        let started = await gate.waitUntilEntered()
        XCTAssertTrue(started, "the revert did not start")

        controller.detach()
        await gate.open()
        await controller.current?.value
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(hostCalls, 1, "the closed viewer's failure reaches the host once")
        XCTAssertEqual(successes, 0)
        XCTAssertEqual(controller.phase, .idle)
        XCTAssertFalse(controller.showsFailure, "no viewer is left to show the failure again")
    }

    /// The viewer went away without a `detach`, so the controller itself is gone when the revert fails: the host still
    /// hears of it, because the failure belongs to the person and not to the viewer.
    func testAFailureAfterTheControllerWentAwayReachesTheHostOnce() async {
        var controller: EditedPhotoRevertController? = EditedPhotoRevertController()
        let gate = Gate()
        var hostCalls = 0
        controller?.request()
        controller?.confirm(
            perform: {
                await gate.wait()
                throw Boom()
            }, onSuccess: {}, onFailureAfterClose: { hostCalls += 1 })
        let started = await gate.waitUntilEntered()
        XCTAssertTrue(started, "the revert did not start")
        let task = controller?.current

        controller = nil
        await gate.open()
        await task?.value
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(hostCalls, 1)
    }

    /// While the viewer is open its own alert shows the failure; the host is not asked a second time.
    func testAFailureInAnOpenViewerShowsInTheViewerAndNotInTheHost() async {
        let controller = EditedPhotoRevertController()
        var hostCalls = 0
        controller.request()
        controller.confirm(perform: { throw Boom() }, onSuccess: {}, onFailureAfterClose: { hostCalls += 1 })
        await controller.current?.value

        XCTAssertEqual(controller.phase, .failed)
        XCTAssertTrue(controller.showsFailure)
        XCTAssertEqual(hostCalls, 0)
    }

    /// A viewer that was only covered comes back and the person starts a new revert: its failure shows in that viewer.
    func testARevertStartedAfterTheViewerCameBackFailsInTheViewer() async {
        let controller = EditedPhotoRevertController()
        var hostCalls = 0
        controller.detach()
        controller.request()
        controller.confirm(perform: { throw Boom() }, onSuccess: {}, onFailureAfterClose: { hostCalls += 1 })
        await controller.current?.value

        XCTAssertEqual(controller.phase, .failed)
        XCTAssertEqual(hostCalls, 0)
    }

    /// Only a failure that the person could learn about reaches the host: a success and a cancellation after the
    /// viewer closed stay silent.
    func testASuccessOrACancellationAfterTheViewerClosedLeavesTheHostSilent() async {
        for outcome in [nil, CancellationError()] as [Error?] {
            let controller = EditedPhotoRevertController()
            let gate = Gate()
            var hostCalls = 0
            controller.request()
            controller.confirm(
                perform: {
                    await gate.wait()
                    if let outcome { throw outcome }
                }, onSuccess: {}, onFailureAfterClose: { hostCalls += 1 })
            let started = await gate.waitUntilEntered()
            XCTAssertTrue(started, "the revert did not start")

            controller.detach()
            await gate.open()
            await controller.current?.value
            for _ in 0..<20 { await Task.yield() }

            XCTAssertEqual(hostCalls, 0, "outcome \(String(describing: outcome)) is silent")
            XCTAssertEqual(controller.phase, .idle)
        }
    }

    // MARK: - Availability

    /// The revert belongs to the own library only: the viewer's mutation there is "Move to Trash". The Trash restores
    /// and a shared album saves to the library, so neither offers the revert.
    func testTheCommandNeedsAProvenOriginalTheOwnLibraryAndAReverter() {
        typealias C = EditedPhotoRevertController
        XCTAssertTrue(C.isAvailable(canShowOriginal: true, mutationAction: .moveToTrash, hasReverter: true))
        XCTAssertFalse(C.isAvailable(canShowOriginal: false, mutationAction: .moveToTrash, hasReverter: true))
        XCTAssertFalse(C.isAvailable(canShowOriginal: true, mutationAction: .restore, hasReverter: true))
        XCTAssertFalse(C.isAvailable(canShowOriginal: true, mutationAction: .saveToLibrary, hasReverter: true))
        XCTAssertFalse(C.isAvailable(canShowOriginal: true, mutationAction: nil, hasReverter: true))
        XCTAssertFalse(C.isAvailable(canShowOriginal: true, mutationAction: .moveToTrash, hasReverter: false))
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private actor SpyReverter: EditedPhotoReverting {
    struct Call {
        let main: PhotoItem
        let original: PhotoItem
    }
    private(set) var calls: [Call] = []
    private let error: (any Error)?

    init(error: (any Error)? = nil) { self.error = error }

    func revertToOriginal(of main: PhotoItem, original: PhotoItem) async throws {
        calls.append(Call(main: main, original: original))
        if let error { throw error }
    }
}

private actor Events {
    private(set) var all: [String] = []
    var count: Int { all.count }
    func add(_ event: String) { all.append(event) }
}
