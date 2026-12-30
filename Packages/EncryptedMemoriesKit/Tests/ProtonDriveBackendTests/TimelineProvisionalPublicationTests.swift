import Foundation
import PhotosCore
import ProtonAuth
import SQLiteTestSupport
import Testing

@testable import ProtonDriveBackend
@testable import ProtonDriveSDK

extension DriveSessionStubSuite {
    @Suite struct TimelineProvisionalPublicationTests {
        @Test func theFirstPagePublishesWithoutCompletingOrReplacingTheCache() async throws {
            try await withFixture { bridge, store, old, oldToken in
                let observations = ProvisionalObservations()
                let firstPage = observations.signal { $0.pageCounts.last == 500 }
                let repository: any PhotosRepository = bridge
                let load = Task {
                    do {
                        let result = try await repository.loadTimelineSnapshot { provisional in
                            observations.received(provisional)
                        }
                        observations.finished()
                        return result
                    } catch {
                        observations.failed(String(describing: error))
                        throw error
                    }
                }
                do {
                    try #require(await HeldRequestGate.waitForHold())
                    try #require(await firstPage.wait(limit: AsyncTestSignal.hangLimit))
                    let expected = Set((0..<500).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                    let beforeCompletion = observations.snapshot()
                    #expect(
                        beforeCompletion.pages.last == expected,
                        "The first qualified page must reach its observer before the second page completes")
                    #expect(beforeCompletion.pageCounts.last == expected.count, "No duplicates or estimated photos")
                    #expect(!beforeCompletion.completed, "An unfinished listing is not a complete load")
                    #expect(try store.load() == [old], "The old inventory remains authoritative while listing")
                    #expect(store.validationToken() == oldToken, "A page must not persist or advance the cache token")
                    let requests = StubURLProtocol.requests()
                    #expect(requests.allSatisfy { $0.method == "GET" }, "A provisional page performs no remote write")
                    #expect(!requests.contains { $0.path.contains("/trash") }, "No page-driven trash reconciliation")

                    Self.releaseSecondPage()
                    let completed = try await load.value
                    let finalUIDs = Set(completed.sections.flatMap(\.items).map(\.uid))
                    #expect(finalUIDs == expected.union([PhotoUID(volumeID: "vol1", nodeID: "last")]))
                    #expect(completed.sections.flatMap(\.items).count == 501)
                    #expect(observations.snapshot().completed)
                    #expect(Set(try store.load().map(\.uid)) == finalUIDs)
                    #expect(
                        store.validationToken()
                            == TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-1"))
                } catch {
                    load.cancel()
                    Self.releaseSecondPage()
                    await bridge.shutdown()
                    _ = await load.result
                    throw error
                }
            }
        }

        @Test func cancellingOneObserverEndsItsWaitWhileTheOtherKeepsTheListing() async throws {
            try await withFixture { bridge, store, old, oldToken in
                let firstState = ProvisionalObservations()
                let secondState = ProvisionalObservations()
                let first = observedLoad(bridge, state: firstState)
                defer { first.cancel() }
                try #require(await HeldRequestGate.waitForHold())
                let secondPage = secondState.signal { $0.pageCounts.last == 500 }
                let second = observedLoad(bridge, state: secondState)
                defer { second.cancel() }
                try #require(await secondPage.wait(limit: AsyncTestSignal.hangLimit))
                #expect(firstState.snapshot().pages.last == secondState.snapshot().pages.last)
                #expect(StubURLProtocol.requests().filter { $0.path.contains("/photos?") }.count == 1)
                let firstFailed = firstState.signal { $0.failure != nil }
                first.cancel()
                #expect(
                    await firstFailed.wait(limit: AsyncTestSignal.hangLimit),
                    "Cancellation must end this observer's wait before the other caller releases page two")
                #expect(!secondState.snapshot().completed)
                #expect(HeldRequestGate.isHolding, "The other caller still owns the listing")
                #expect(try store.load() == [old])
                #expect(store.validationToken() == oldToken)
                Self.releaseSecondPage()
                await #expect(throws: CancellationError.self) { try await first.value }
                let completed = try await second.value
                #expect(completed.sections.flatMap(\.items).count == 501)
                #expect(secondState.snapshot().completed)
                #expect(firstState.snapshot().pageCounts == [500], "A cancelled observer gets no later page")
            }
        }

        @Test func aFailedPageKeepsTheCacheAndDoesNotReplayItsProjectionIntoTheNextLoad() async throws {
            try await withFixture { bridge, store, old, oldToken in
                let failedState = ProvisionalObservations()
                let failed = observedLoad(bridge, state: failedState)
                defer { failed.cancel() }
                try #require(await HeldRequestGate.waitForHold())
                let failedPage = failedState.signal { $0.pageCounts.last == 500 }
                try #require(await failedPage.wait(limit: AsyncTestSignal.hangLimit))
                Self.releaseSecondPage(status: 403)
                await #expect(throws: (any Error).self) { try await failed.value }
                #expect(!failedState.snapshot().completed)
                #expect(try store.load() == [old])
                #expect(store.validationToken() == oldToken)
                #expect(!StubURLProtocol.requests().contains { $0.method != "GET" || $0.path.contains("/trash") })

                StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: metadataResponse(prefix: "new"))
                let nextState = ProvisionalObservations()
                let next = observedLoad(bridge, state: nextState)
                defer { next.cancel() }
                try #require(await HeldRequestGate.waitForHold())
                let expected = Set((0..<500).map { PhotoUID(volumeID: "vol1", nodeID: "new-\($0)") })
                let nextPage = nextState.signal { $0.pages.last == expected }
                try #require(await nextPage.wait(limit: AsyncTestSignal.hangLimit))
                #expect(nextState.snapshot().pages.allSatisfy { $0 == expected }, "No projection from the failed load")
                #expect(store.validationToken() == oldToken)
                Self.releaseSecondPage()
                let completed = try await next.value
                #expect(
                    Set(completed.sections.flatMap(\.items).map(\.uid))
                        == expected.union([
                            PhotoUID(volumeID: "vol1", nodeID: "last")
                        ]))
                #expect(StubURLProtocol.requests().filter { $0.path.contains("/photos?") }.count == 2)
            }
        }

        @Test func shutdownJoinsAnObserverBeforeClosingItsStore() async throws {
            try await withFixture { bridge, store, old, oldToken in
                let callback = ProvisionalCallbackHold()
                let state = ProvisionalObservations()
                let closed = ProvisionalObservations()
                let load = Task {
                    try await bridge.loadTimelineSnapshot { page in
                        state.received(page)
                        await withTaskCancellationHandler {
                            await callback.block()
                        } onCancel: {
                            state.cancelled()
                        }
                        state.recordStoreRead((try? store.load()) == [old] && store.validationToken() == oldToken)
                    }
                }
                defer { load.cancel() }
                var shutdown: Task<Void, Never>?
                do {
                    try #require(await callback.waitUntilEntered())
                    let cancelled = state.signal { $0.wasCancelled }
                    shutdown = Task {
                        await bridge.shutdown()
                        closed.finished()
                    }
                    try #require(await cancelled.wait(limit: AsyncTestSignal.hangLimit))
                    #expect(!closed.snapshot().completed, "Shutdown must join the held observer before store closure")
                    await callback.release()
                    await shutdown?.value
                    await #expect(throws: CancellationError.self) { try await load.value }
                    #expect(closed.snapshot().completed)
                    #expect(state.snapshot().storeReadWasSafe == true)
                    #expect(state.snapshot().pageCounts == [500], "Shutdown admits no later provisional page")
                } catch {
                    await callback.release()
                    await shutdown?.value
                    throw error
                }
            }
        }

        #if DEBUG
            @Test func shutdownReleasesInventoryAndRejectsEveryTimelineLoad() async throws {
                try await withFixture { bridge, _, _, _ in
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos", json: metadataResponse(prefix: "small", count: 10))
                    _ = try await bridge.loadTimelineSnapshot()
                    StubbedLibrary.routeEvents(from: 1)
                    StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: metadataResponse())

                    weak var inventory: AnyObject?
                    let state = ProvisionalObservations()
                    let load = observedLoad(bridge, state: state)
                    defer { load.cancel() }
                    try #require(await HeldRequestGate.waitForHold())
                    let firstPage = state.signal { $0.pageCounts.last == 500 }
                    try #require(await firstPage.wait(limit: AsyncTestSignal.hangLimit))
                    inventory = await bridge.timelineProvisionalStateForTesting.inventory
                    try #require(inventory != nil)
                    try #require(await bridge.timelineProvisionalStateForTesting.hasSnapshot)
                    let currentGeneration = try #require(await bridge.timelineProvisionalStateForTesting.generation)
                    try #require(currentGeneration > 1)
                    let staleGeneration = currentGeneration - 1

                    let finishGate = AsyncTestSignal()
                    let shutdownStarted = AsyncTestSignal()
                    defer {
                        finishGate.fire()
                        shutdownStarted.fire()
                    }
                    await bridge.setTimelineLoadHooksForTesting(
                        beforeFinish: { generation in
                            guard generation == currentGeneration else { return }
                            await finishGate.waitIgnoringCancellation()
                        },
                        beforeCancellation: { shutdownStarted.fire() }
                    )
                    let shutdown = Task { await bridge.shutdown() }
                    do {
                        try #require(await shutdownStarted.wait(limit: AsyncTestSignal.hangLimit))
                        #expect(inventory != nil, "The finish hold keeps the canceled listing alive during teardown")
                        #expect(await bridge.timelineProvisionalStateForTesting.hasSnapshot)

                        await bridge.finishTimelineLoadForTesting(generation: staleGeneration)
                        #expect(inventory != nil, "A stale finish must not clear the newer generation during shutdown")
                        #expect(
                            await bridge.timelineProvisionalStateForTesting.hasSnapshot,
                            "A stale finish must not clear the newer snapshot during shutdown")

                        let requestCount = StubURLProtocol.requests().count
                        let projectionBuilds = await bridge.timelineProvisionalProjectionBuilds
                        await expectClosedAdmission(bridge)
                        #expect(StubURLProtocol.requests().count == requestCount)
                        #expect(await bridge.timelineProvisionalProjectionBuilds == projectionBuilds)

                        finishGate.fire()
                        await shutdown.value
                        await bridge.setTimelineLoadHooksForTesting(beforeFinish: nil, beforeCancellation: nil)
                        await #expect(throws: CancellationError.self) { try await load.value }
                        #expect(inventory == nil, "Shutdown releases the canceled listing while the bridge stays alive")
                        #expect(await bridge.timelineProvisionalStateForTesting.hasSnapshot == false)

                        await expectClosedAdmission(bridge)
                        #expect(StubURLProtocol.requests().count == requestCount)
                        #expect(await bridge.timelineProvisionalProjectionBuilds == projectionBuilds)
                        #expect(inventory == nil)
                        #expect(await bridge.timelineProvisionalStateForTesting.hasSnapshot == false)
                    } catch {
                        finishGate.fire()
                        await shutdown.value
                        throw error
                    }
                }
            }
        #endif

        @Test func aSmallLibraryPublishesOnlyItsTenKnownPhotos() async throws {
            try await withFixture { bridge, store, _, _ in
                StubURLProtocol.route(
                    "GET /drive/volumes/vol1/photos", json: metadataResponse(prefix: "small", count: 10))
                let state = ProvisionalObservations()
                let completed = try await observedLoad(bridge, state: state).value
                let expected = Set((0..<10).map { PhotoUID(volumeID: "vol1", nodeID: "small-\($0)") })
                #expect(state.snapshot().pages == [expected])
                #expect(state.snapshot().pageCounts == [10])
                #expect(Set(completed.sections.flatMap(\.items).map(\.uid)) == expected)
                #expect(try store.load().count == 10)
                #expect(!HeldRequestGate.isHolding)
            }
        }

        #if DEBUG
            @Test func anUnobservedListingAccumulatesWithoutBuildingAnyProjection() async throws {
                try await withFixture { bridge, store, old, oldToken in
                    let load = Task { try await bridge.loadTimelineSnapshot() }
                    defer { load.cancel() }
                    try #require(await HeldRequestGate.waitForHold())
                    #expect(
                        await bridge.timelineProvisionalProjectionBuilds == 0,
                        "No observer needs a projection, so the first page builds none")
                    #expect(try store.load() == [old], "An unobserved listing still persists nothing before completion")
                    #expect(store.validationToken() == oldToken)
                    Self.releaseSecondPage()
                    let completed = try await load.value
                    let expected = Set((0..<500).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                        .union([PhotoUID(volumeID: "vol1", nodeID: "last")])
                    #expect(Set(completed.sections.flatMap(\.items).map(\.uid)) == expected)
                    #expect(completed.sections.flatMap(\.items).count == 501)
                    #expect(
                        await bridge.timelineProvisionalProjectionBuilds == 0,
                        "Still no projection after the last page")
                    #expect(Set(try store.load().map(\.uid)) == expected)
                    #expect(
                        store.validationToken()
                            == TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-1"))
                }
            }

            @Test func anObserverCanEndPreviewsWhileTheInventoryCompletes() async throws {
                try await withFixture { bridge, store, _, _ in
                    let demand = ProvisionalTimelineDemand()
                    let observations = ProvisionalObservations()
                    let finished = AsyncTestSignal()
                    let load = Task {
                        defer { finished.fire() }
                        return try await bridge.loadTimelineSnapshot(demand: demand) { observations.received($0) }
                    }
                    defer { load.cancel() }
                    try #require(await HeldRequestGate.waitForHoldSignal(until: finished))
                    #expect(await bridge.timelineProvisionalProjectionBuilds == 1)
                    demand.end()
                    Self.releaseSecondPage()
                    let completed = try await load.value
                    #expect(await bridge.timelineProvisionalProjectionBuilds == 1)
                    #expect(completed.sections.flatMap(\.items).count == 501)
                    #expect(try store.load().count == 501)
                }
            }

            @Test func aLateObserverJoinsAnUnobservedListingWithOneProjectionOfTheAccumulatedInventory() async throws {
                try await withFixture { bridge, store, _, _ in
                    let unobserved = Task { try await bridge.loadTimelineSnapshot() }
                    defer { unobserved.cancel() }
                    try #require(await HeldRequestGate.waitForHold())
                    #expect(await bridge.timelineProvisionalProjectionBuilds == 0, "The listing ran unobserved so far")

                    let lateState = ProvisionalObservations()
                    let expected = Set((0..<500).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                    let latePage = lateState.signal { $0.pages.last == expected }
                    let late = observedLoad(bridge, state: lateState)
                    defer { late.cancel() }
                    try #require(await latePage.wait(limit: AsyncTestSignal.hangLimit))
                    #expect(
                        lateState.snapshot().pageCounts == [500],
                        "The late observer gets the accumulated inventory once")
                    #expect(
                        await bridge.timelineProvisionalProjectionBuilds == 1,
                        "One build serves the late observer; the unobserved pages built none")

                    Self.releaseSecondPage()
                    let completed = try await unobserved.value
                    let lateCompleted = try await late.value
                    #expect(completed.sections.flatMap(\.items).count == 501)
                    #expect(lateCompleted.sections.flatMap(\.items).count == 501)
                    #expect(
                        lateState.snapshot().pages.last
                            == expected.union([PhotoUID(volumeID: "vol1", nodeID: "last")]),
                        "The late observer also receives the later observed page")
                    #expect(await bridge.timelineProvisionalProjectionBuilds == 2, "Only the observed pages build")
                    #expect(try store.load().count == 501)
                }
            }

            @Test func anObserverJoiningAfterPaginationReceivesTheInventoryBeforeLoadFinishes() async throws {
                try await withFixture { bridge, store, old, oldToken in
                    let unobserved = Task { try await bridge.loadTimelineSnapshot() }
                    defer { unobserved.cancel() }
                    try #require(await HeldRequestGate.waitForHold())
                    #expect(await bridge.timelineProvisionalProjectionBuilds == 0)

                    HeldRequestGate.hold { $0.url?.path == "/drive/v2/volumes/vol1/events/event-1" }
                    Self.releaseSecondPage()
                    try #require(await HeldRequestGate.waitForHold())
                    #expect(try store.load() == [old], "The last snapshot stays authoritative before load completion")
                    #expect(store.validationToken() == oldToken)

                    let lateState = ProvisionalObservations()
                    let expected = Set((0..<500).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                        .union([PhotoUID(volumeID: "vol1", nodeID: "last")])
                    let latePage = lateState.signal { $0.pages.last == expected }
                    let late = observedLoad(bridge, state: lateState)
                    defer { late.cancel() }
                    try #require(await latePage.wait(limit: AsyncTestSignal.hangLimit))
                    #expect(
                        lateState.snapshot().pages == [expected], "The complete accumulated inventory is replayed once")
                    #expect(await bridge.timelineProvisionalProjectionBuilds == 1)

                    Self.releaseEndEventProbe()
                    let completed = try await unobserved.value
                    let lateCompleted = try await late.value
                    #expect(completed.sections.flatMap(\.items).count == 501)
                    #expect(lateCompleted.sections.flatMap(\.items).count == 501)
                    #expect(
                        lateState.snapshot().pages == [expected], "No later listing page follows the joined observer")
                    #expect(try store.load().count == 501)
                }
            }

            @Test func anObserverJoiningBeforeTheFirstPageReceivesNothingUntilEntriesArrive() async throws {
                try await withFixture { bridge, _, _, _ in
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos", json: metadataResponse(prefix: "small", count: 10))
                    HeldRequestGate.hold {
                        $0.url?.path == "/drive/volumes/vol1/photos"
                            && $0.url?.query?.contains("PreviousPageLastLinkID=") != true
                    }
                    let unobserved = Task { try await bridge.loadTimelineSnapshot() }
                    defer { unobserved.cancel() }
                    try #require(await HeldRequestGate.waitForHold())

                    let lateState = ProvisionalObservations()
                    let late = observedLoad(bridge, state: lateState)
                    defer { late.cancel() }
                    // Hold nothing else: a load that starts after this one must not wait on the first-page hold.
                    HeldRequestGate.hold { _ in false }
                    HeldRequestGate.release(body: metadataResponse(prefix: "small", count: 10))
                    let completed = try await unobserved.value
                    _ = try await late.value
                    #expect(completed.sections.flatMap(\.items).count == 10)
                    #expect(lateState.snapshot().pageCounts == [10], "An inventory without entries publishes nothing")
                    #expect(
                        await bridge.timelineProvisionalProjectionBuilds == 1,
                        "Only the page that carries entries builds a projection")
                }
            }
        #endif

        @Test func aLateObserverAfterAnEarlierObserverLeftReceivesTheAccumulatedInventory() async throws {
            try await withFixture { bridge, store, old, oldToken in
                let firstState = ProvisionalObservations()
                let first = observedLoad(bridge, state: firstState)
                defer { first.cancel() }
                try #require(await HeldRequestGate.waitForHold())
                let firstPage = firstState.signal { $0.pageCounts.last == 500 }
                try #require(await firstPage.wait(limit: AsyncTestSignal.hangLimit))

                let firstFailed = firstState.signal { $0.failure != nil }
                first.cancel()
                try #require(await firstFailed.wait(limit: AsyncTestSignal.hangLimit))
                await #expect(throws: CancellationError.self) { try await first.value }

                HeldRequestGate.hold { $0.url?.path == "/drive/v2/volumes/vol1/events/event-1" }
                Self.releaseSecondPage()
                try #require(await HeldRequestGate.waitForHold())
                defer { Self.releaseEndEventProbe() }
                #expect(try store.load() == [old], "The unobserved page still persists nothing")
                #expect(store.validationToken() == oldToken)

                let lateState = ProvisionalObservations()
                let latePage = lateState.signal { !$0.pages.isEmpty }
                let late = observedLoad(bridge, state: lateState)
                defer { late.cancel() }
                try #require(await latePage.wait(limit: AsyncTestSignal.hangLimit))
                let expected = Set((0..<500).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                    .union([PhotoUID(volumeID: "vol1", nodeID: "last")])
                #expect(
                    lateState.snapshot().pages == [expected],
                    "A stale snapshot must not hide the inventory accumulated after the first observer left")

                Self.releaseEndEventProbe()
                let completed = try await late.value
                #expect(completed.sections.flatMap(\.items).count == 501)
                #expect(try store.load().count == 501)
            }
        }

        #if DEBUG
            @Test func anExactPageMultipleWithDuplicateIDsPublishesUniqueEntriesOnly() async throws {
                try await withFixture { bridge, store, _, _ in
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos",
                        json: StubbedLibrary.listingBody((0..<500).map { "photo-\($0 % 250)" }))
                    let state = ProvisionalObservations()
                    let load = observedLoad(bridge, state: state)
                    defer { load.cancel() }
                    try #require(await HeldRequestGate.waitForHold())
                    let expected = Set((0..<250).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                    let page = state.signal { $0.pages.last == expected }
                    try #require(await page.wait(limit: AsyncTestSignal.hangLimit))
                    #expect(state.snapshot().pageCounts.allSatisfy { $0 == 250 }, "Duplicate link IDs count once")
                    #expect(await bridge.timelineProvisionalProjectionBuilds == 1)

                    HeldRequestGate.release(status: 200, body: #"{"Code":1000,"Photos":[]}"#)
                    let completed = try await load.value
                    #expect(
                        Set(completed.sections.flatMap(\.items).map(\.uid)) == expected,
                        "Duplicate link IDs still collapse to the 250 distinct photos")
                    #expect(
                        completed.sections.flatMap(\.items).count == 500,
                        "The final inventory keeps every listed entry, unchanged")
                    #expect(state.snapshot().pages.last == expected, "The empty terminal page adds nothing")
                    #expect(
                        await bridge.timelineProvisionalProjectionBuilds == 2,
                        "The terminal page rebuilds once while observed")
                    #expect(Set(try store.load().map(\.uid)) == expected)
                }
            }
        #endif

        @Test func anObserverJoiningAfterPaginationReceivesOnlyThePhotosThatEventsKept() async throws {
            let removed = (0..<250).map { "photo-\($0)" }
            try await withFixture(removed: removed) { bridge, store, _, _ in
                let unobserved = Task { try await bridge.loadTimelineSnapshot() }
                defer { unobserved.cancel() }
                try #require(await HeldRequestGate.waitForHold())

                HeldRequestGate.hold { $0.url?.path == "/drive/v2/volumes/vol1/events/event-1" }
                Self.releaseSecondPage()
                try #require(await HeldRequestGate.waitForHold())
                defer { Self.releaseEndEventProbe() }

                let lateState = ProvisionalObservations()
                let expected = Set((250..<500).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                    .union([PhotoUID(volumeID: "vol1", nodeID: "last")])
                let latePage = lateState.signal { $0.pages.last == expected }
                let late = observedLoad(bridge, state: lateState)
                defer { late.cancel() }
                try #require(
                    await latePage.wait(limit: AsyncTestSignal.hangLimit),
                    "The joined observer receives the listing without the photos that events removed")

                Self.releaseEndEventProbe()
                let completed = try await unobserved.value
                _ = try await late.value
                #expect(Set(completed.sections.flatMap(\.items).map(\.uid)) == expected)
                #expect(try store.load().count == 251)
            }
        }

        @Test func photosRemovedByEventsStayOutOfTheProvisionalPublication() async throws {
            let removed = (0..<250).map { "photo-\($0)" }
            try await withFixture(removed: removed) { bridge, store, _, _ in
                let state = ProvisionalObservations()
                let load = observedLoad(bridge, state: state)
                defer { load.cancel() }
                try #require(await HeldRequestGate.waitForHold())
                let expected = Set((250..<500).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                let page = state.signal { $0.pages.last == expected }
                try #require(await page.wait(limit: AsyncTestSignal.hangLimit))
                #expect(state.snapshot().pageCounts.last == 250, "Removed photos never enter the preview")
                Self.releaseSecondPage()
                let completed = try await load.value
                #expect(
                    Set(completed.sections.flatMap(\.items).map(\.uid))
                        == expected.union([PhotoUID(volumeID: "vol1", nodeID: "last")]))
                #expect(try store.load().count == 251)
            }
        }

        @Test func aLaggingTrashListingStaysOutOfTheProvisionalPublication() async throws {
            let trashed = PhotoUID(volumeID: "vol1", nodeID: "photo-0")
            try await withFixture { bridge, _, _, _ in
                StubURLProtocol.route(
                    "POST /drive/v2/volumes/vol1/trash_multiple",
                    json: #"{"Code":1001,"Responses":[{"LinkID":"photo-0","Response":{"Code":1000}}]}"#)
                StubURLProtocol.route("GET /drive/volumes/vol1/trash", json: #"{"Code":1000,"Trash":[]}"#)
                try await bridge.trash([trashed])

                let state = ProvisionalObservations()
                let load = observedLoad(bridge, state: state)
                defer { load.cancel() }
                try #require(await HeldRequestGate.waitForHold())
                let page = state.signal { !$0.pages.isEmpty }
                try #require(await page.wait(limit: AsyncTestSignal.hangLimit))
                let expected = Set((1..<500).map { PhotoUID(volumeID: "vol1", nodeID: "photo-\($0)") })
                #expect(
                    state.snapshot().pages.last == expected,
                    "The event list is empty; the lagging trash guard must remove the listed photo")

                Self.releaseSecondPage()
                let completed = try await load.value
                let finalUIDs = Set(completed.sections.flatMap(\.items).map(\.uid))
                #expect(finalUIDs == expected.union([PhotoUID(volumeID: "vol1", nodeID: "last")]))
                #expect(!finalUIDs.contains(trashed))
            }
        }

        #if DEBUG
            @Test func removalOfAllListedPhotosRetractsThePublicationForObserversAndLateObservers() async throws {
                let removed = (0..<500).map { "photo-\($0)" }
                try await withFixture(removed: removed) { bridge, store, _, _ in
                    let state = ProvisionalObservations()
                    let load = observedLoad(bridge, state: state)
                    defer { load.cancel() }
                    try #require(await HeldRequestGate.waitForHold())
                    let emptyPage = state.signal { $0.pageCounts.last == 0 }
                    try #require(
                        await emptyPage.wait(limit: AsyncTestSignal.hangLimit),
                        "A page whose filtering left nothing is published as empty, not skipped")
                    #expect(state.snapshot().pages.last == Set<PhotoUID>(), "The current observer sees the retraction")
                    #expect(await bridge.timelineProvisionalProjectionBuilds == 1)

                    let lateState = ProvisionalObservations()
                    let lateEmptyPage = lateState.signal { $0.pageCounts.last == 0 }
                    let late = observedLoad(bridge, state: lateState)
                    defer { late.cancel() }
                    try #require(await lateEmptyPage.wait(limit: AsyncTestSignal.hangLimit))
                    #expect(
                        lateState.snapshot().pages == [Set<PhotoUID>()],
                        "A late observer replays the retracted publication, not a stale one")
                    #expect(
                        await bridge.timelineProvisionalProjectionBuilds == 1,
                        "The replay reuses the stored publication")

                    Self.releaseSecondPage()
                    let completed = try await load.value
                    let lateCompleted = try await late.value
                    #expect(completed.sections.flatMap(\.items).map(\.uid.nodeID) == ["last"])
                    #expect(lateCompleted.sections.flatMap(\.items).map(\.uid.nodeID) == ["last"])
                    #expect(try store.load().map(\.uid.nodeID) == ["last"])
                    #expect(
                        state.snapshot().pageCounts == [0, 1],
                        "The surviving second page publishes after the retraction")
                    #expect(lateState.snapshot().pageCounts == [0, 1], "The late observer also receives the survivor")
                }
            }
        #endif

        @Test func matchingTokensWithEmptyUploadEvidenceRebuildLocally() async throws {
            try await withWarmEvidence([]) { bridge, store, volume, _ in
                let before = StubURLProtocol.requests().count
                StubURLProtocol.route(
                    "GET /drive/volumes/\(volume)/photos", json: metadataResponse(prefix: "unexpected", count: 1))

                let result = try await bridge.loadTimelineSnapshot()

                #expect(result.sections.flatMap(\.items).map(\.uid.nodeID) == ["listed-0"])
                #expect(StubURLProtocol.requests().dropFirst(before).allSatisfy { !$0.path.contains("/photos?") })
                #expect(result.listingStartedAt == nil, "A local rebuild lists nothing, so it proves no absence")
                #expect(try store.load().map(\.uid.nodeID) == ["listed-0"])
            }
        }

        #if DEBUG
            @Test(arguments: ["current", "rebuilt", "missing", "late"])
            func onlyTheAcceptedOrderStoreCanSkipFailedTagReads(order: String) async throws {
                StubURLProtocol.reset()
                try await StubbedLibrary.withStore { directory, store in
                    let uid = PhotoUID(volumeID: "vol1", nodeID: "old")
                    let photo = PhotoItem(
                        uid: uid, captureTime: Date(timeIntervalSince1970: 1), mediaType: "image/jpeg")
                    let token = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-1")
                    try #require(store.save([photo], validationToken: token).succeeded)
                    try #require(store.markRelatedVideosChosen(by: LivePhotoMotionLinks.rule))
                    let sort = try #require(
                        TimelineOrderMetadataStore(url: directory.appendingPathComponent("order.sqlite")))
                    StubbedLibrary.routeShare()
                    StubbedLibrary.routeEvents(from: 0)
                    let (bridge, _) = try await StubbedLibrary.makeBridge(
                        directory: directory, store: store, uid: "page-fixture", protocols: [StubURLProtocol.self],
                        orderStore: order == "missing" ? nil : sort)
                    await bridge.setSDKTimelineItemsForTesting([
                        PhotoTimelineItem(
                            nodeUid: SDKNodeUid(volumeID: "vol1", nodeID: "old"), captureTime: 1,
                            activeRevisionUid: SDKRevisionUid(volumeID: "vol1", nodeID: "old", revisionID: "revision"))
                    ])
                    do {
                        let repository: any PhotosRepository = bridge
                        let first = try #require(await repository.cachedTimelineSnapshot())
                        let validated = try await bridge.launchValidationToken(for: first)
                        let baseline = try await bridge.monitorBaseline(for: validated)
                        let second = try #require(await repository.cachedTimelineSnapshot())
                        if order == "rebuilt" {
                            try #require(sort.rebuild())
                            #expect(try sort.readRevision() == 0)
                        }
                        if order == "late" {
                            // A complete refresh saved its own basis before the launch callback returned.
                            StubURLProtocol.route(
                                "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody([]))
                            _ = try await bridge.loadTimelineSnapshot()
                            try #require(store.validationToken() == token)
                        }
                        let before = StubURLProtocol.requests().count
                        StubURLProtocol.route("GET /drive/volumes/vol1/photos", status: 400, json: #"{"Code":400}"#)
                        await second.didAccept?("vol1", baseline)
                        try #require(store.recordMediaTypeEvidence([uid: "video/quicktime"]).succeeded)
                        let result = try await bridge.loadTimelineSnapshot()
                        let reads = StubURLProtocol.requests().dropFirst(before).filter { $0.path.contains("/photos?") }
                        let local = order == "current" || order == "late"
                        #expect(reads.count == (local ? 0 : 3))
                        #expect(result.sections.flatMap(\.items).map(\.uid) == [uid])
                        if local { #expect(result.sections.first?.items.first?.isVideo == true) }
                    } catch {
                        await bridge.shutdown()
                        throw error
                    }
                    await bridge.shutdown()
                }
            }

            @Test func matchingTokensWithUnlistedUploadEvidenceRequireAnAuthoritativeListing() async throws {
                try await withWarmEvidence(["n"]) { bridge, store, volume, _ in
                    let before = StubURLProtocol.requests().count
                    StubURLProtocol.route(
                        "GET /drive/volumes/\(volume)/photos",
                        json: StubbedLibrary.listingBody(["listed-0", "n"]))
                    let listingStart = Date(timeIntervalSince1970: 1_720_000_000)
                    await bridge.setClockForTesting { listingStart }

                    let result = try await bridge.loadTimelineSnapshot()

                    #expect(Set(result.sections.flatMap(\.items).map(\.uid.nodeID)) == ["listed-0", "n"])
                    #expect(result.listingStartedAt == listingStart, "A complete listing names its start by the clock")
                    #expect(StubURLProtocol.requests().dropFirst(before).contains { $0.path.contains("/photos?") })
                    #expect(Set(try store.load().map(\.uid.nodeID)) == ["listed-0", "n"])
                }
            }
        #endif

        @Test func anUnreadableUploadEvidenceReadListsAndKeepsEvidenceAfterSavingTheCache() async throws {
            try await withWarmEvidence(nil) { bridge, store, volume, fault in
                let before = StubURLProtocol.requests().count
                StubURLProtocol.route(
                    "GET /drive/volumes/\(volume)/photos", json: metadataResponse(prefix: "listed", count: 2))

                let result = try await bridge.loadTimelineSnapshot()

                #expect(Set(result.sections.flatMap(\.items).map(\.uid.nodeID)) == ["listed-0", "listed-1"])
                #expect(StubURLProtocol.requests().dropFirst(before).contains { $0.path.contains("/photos?") })
                #expect(fault?.lowered == true, "The display evidence read must arm the failed bind")
                #expect(fault?.stepped == true, "The cache transaction must restore the limit and run")
                fault?.remove()
                #expect(Set(try store.load().map(\.uid.nodeID)) == ["listed-0", "listed-1"], "The new cache was saved")
                #expect(
                    store.unmaterializedMediaTypeEvidenceNodeIDs(volumeID: volume) == ["n"],
                    "A failed evidence read must not authorize deletion of an upload's evidence")
            }
        }

        /// Warms the real bridge for one cursor, then changes local evidence while keeping that cursor unchanged.
        /// Nil injects a failed unmaterialized read after the complete display read. The next cache transaction
        /// restores the length limit, so the load can save successfully and exercise evidence cleanup.
        private func withWarmEvidence(
            _ evidence: Set<String>?,
            _ body: (DriveSDKBridge, TimelineMetadataStore, String, BindFailureUntilStep?) async throws -> Void
        ) async throws {
            let volume = String(repeating: "v", count: 3_000)
            try await withFixture(volumeID: volume) { bridge, store, _, _ in
                StubURLProtocol.route(
                    "GET /drive/volumes/\(volume)/photos", json: metadataResponse(prefix: "listed", count: 1))
                let first = try await bridge.loadTimelineSnapshot()
                try #require(first.sections.flatMap(\.items).map(\.uid.nodeID) == ["listed-0"])
                let token = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-1")
                try #require(store.validationToken() == token, "Warm the real cache with the matching cursor")
                try #require(store.relatedVideosChosen(by: LivePhotoMotionLinks.rule))
                let before = store.mediaTypeEvidenceRevision()
                let nodes = (evidence ?? ["n"]).union(["listed-0"])
                let types = Dictionary(
                    uniqueKeysWithValues: nodes.map { (PhotoUID(volumeID: volume, nodeID: $0), "image/jpeg") })
                try #require(store.recordMediaTypeEvidence(types).succeeded)
                try #require(store.mediaTypeEvidenceRevision() > before, "Make the local rebuild eligible")
                try #require(store.unmaterializedMediaTypeEvidenceNodeIDs(volumeID: volume) == (evidence ?? ["n"]))
                let fault: BindFailureUntilStep?
                if evidence == nil {
                    fault = try #require(
                        BindFailureUntilStep(
                            onStore: store, statement: "BEGIN IMMEDIATE",
                            after: "SELECT node, mime FROM media_type_evidence WHERE vol=?", limit: 2_048))
                } else {
                    fault = nil
                }
                defer { fault?.remove() }
                try await body(bridge, store, volume, fault)
            }
        }

        private func metadataResponse(prefix: String = "photo", count: Int = 500) -> String {
            StubbedLibrary.listingBody((0..<count).map { "\(prefix)-\($0)" })
        }

        /// Answers the held second Photos page: one more photo, or the failure `status`.
        private static func releaseSecondPage(status: Int = 200) {
            HeldRequestGate.release(
                status: status,
                body: status == 200
                    ? #"{"Code":1000,"Photos":[{"LinkID":"last","CaptureTime":1000,"Tags":[],"RelatedPhotos":[]}]}"#
                    : #"{"Code":\#(status)}"#)
        }

        private static func releaseEndEventProbe() {
            HeldRequestGate.release(
                status: 200,
                body: #"{"Code":1000,"EventID":"event-1","More":false,"Refresh":false,"Events":[]}"#)
        }

        private func expectClosedAdmission(_ bridge: DriveSDKBridge) async {
            let uid = PhotoUID(volumeID: "vol1", nodeID: "photo-0")
            await #expect(throws: CancellationError.self) { try await bridge.loadTimeline() }
            await #expect(throws: CancellationError.self) { try await bridge.loadTimelineSnapshot() }
            await #expect(throws: CancellationError.self) {
                try await bridge.loadTimelineSnapshot { _ in
                    Issue.record("A closed bridge replayed a provisional page")
                }
            }
            await #expect(throws: CancellationError.self) { try await bridge.thumbnail(for: uid) }
            let batch = await bridge.loadThumbnails(for: [uid]) { _, _ in
                Issue.record("A closed bridge delivered a thumbnail")
            }
            #expect(batch == ThumbnailBatchLoadResult(batchError: "cancelled"))
            let priorityBatch = await bridge.loadThumbnails(for: [uid], priority: .visibleNow) { _, _ in
                Issue.record("A closed bridge delivered a priority thumbnail")
            }
            #expect(priorityBatch == ThumbnailBatchLoadResult(batchError: "cancelled"))
        }

        private func observedLoad(
            _ bridge: DriveSDKBridge, state: ProvisionalObservations
        ) -> Task<TimelineLoadSnapshot, any Error> {
            Task {
                do {
                    let result = try await bridge.loadTimelineSnapshot { state.received($0) }
                    state.finished()
                    return result
                } catch {
                    state.failed(String(describing: error))
                    throw error
                }
            }
        }

        private func withFixture(
            volumeID: String = "vol1",
            removed: [String] = [],
            _ body: (DriveSDKBridge, TimelineMetadataStore, PhotoItem, String) async throws -> Void
        ) async throws {
            StubURLProtocol.reset()
            HeldRequestGate.reset()
            HeldRequestGate.hold {
                $0.url?.path == "/drive/volumes/\(volumeID)/photos"
                    && $0.url?.query?.contains("PreviousPageLastLinkID=") == true
            }
            try await StubbedLibrary.withStore { directory, store in
                let old = PhotoItem(
                    uid: PhotoUID(volumeID: volumeID, nodeID: "old"),
                    captureTime: Date(timeIntervalSince1970: 1), mediaType: "image/jpeg")
                let oldToken = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-0")
                #expect(store.save([old], validationToken: oldToken).succeeded)
                StubbedLibrary.routeShare(volumeID: volumeID)
                StubbedLibrary.routeEvents(from: 0, removed: removed, volumeID: volumeID)
                StubURLProtocol.route("GET /drive/volumes/\(volumeID)/photos", json: metadataResponse())
                let (bridge, _) = try await StubbedLibrary.makeBridge(
                    directory: directory, store: store, uid: "page-fixture",
                    protocols: [HeldRequestGate.self, StubURLProtocol.self])
                do {
                    try await body(bridge, store, old, oldToken)
                } catch {
                    Self.releaseSecondPage()
                    await bridge.shutdown()
                    throw error
                }
                Self.releaseSecondPage()
                await bridge.shutdown()
            }
        }
    }
}

private final class ProvisionalObservations: @unchecked Sendable {
    struct Snapshot: Sendable {
        var pages: [Set<PhotoUID>] = []
        var pageCounts: [Int] = []
        var completed = false
        var failure: String?
        var storeReadWasSafe: Bool?
        var wasCancelled = false
    }
    private struct StateWaiter {
        let predicate: @Sendable (Snapshot) -> Bool
        let signal: AsyncTestSignal
    }
    private let lock = NSLock()
    private var value = Snapshot()
    private var stateWaiters: [StateWaiter] = []

    /// Returns a signal that fires when the observed state satisfies `predicate`.
    func signal(where predicate: @escaping @Sendable (Snapshot) -> Bool) -> AsyncTestSignal {
        let signal = AsyncTestSignal()
        let fireNow = lock.withLock { () -> Bool in
            guard !predicate(value) else { return true }
            stateWaiters.append(StateWaiter(predicate: predicate, signal: signal))
            return false
        }
        if fireNow { signal.fire() }
        return signal
    }

    private func update(_ mutation: (inout Snapshot) -> Void) {
        let signals = lock.withLock { () -> [AsyncTestSignal] in
            mutation(&value)
            var remaining: [StateWaiter] = []
            var signals: [AsyncTestSignal] = []
            for waiter in stateWaiters {
                if waiter.predicate(value) { signals.append(waiter.signal) } else { remaining.append(waiter) }
            }
            stateWaiters = remaining
            return signals
        }
        signals.forEach { $0.fire() }
    }

    func received(_ page: ProvisionalTimelineSnapshot) {
        update {
            let items = page.sections.flatMap(\.items)
            $0.pages.append(Set(items.map(\.uid)))
            $0.pageCounts.append(items.count)
        }
    }

    func finished() { update { $0.completed = true } }
    func failed(_ error: String) { update { $0.failure = error } }
    func recordStoreRead(_ safe: Bool) { update { $0.storeReadWasSafe = safe } }
    func cancelled() { update { $0.wasCancelled = true } }
    func snapshot() -> Snapshot { lock.withLock { value } }
}

private actor ProvisionalCallbackHold {
    private let enteredSignal = AsyncTestSignal()
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func block() async {
        enteredSignal.fire()
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilEntered() async -> Bool {
        await enteredSignal.wait(limit: AsyncTestSignal.hangLimit)
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
