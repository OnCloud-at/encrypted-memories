import Foundation
import PhotosCore
import ProtonAuth
import SQLiteTestSupport
import Testing

@testable import ProtonDriveBackend

#if DEBUG
    /// The check of the event delta inside a real library load over stubbed Proton routes. The library holds `p0` to `p4`
    /// after the first load; the second load sees new photos `p5`... in the events and in the listing.
    extension DriveSessionStubSuite {
        @Suite struct TimelineEventDeltaCheckLoadTests {
            typealias Qualification = TimelineEventDeltaQualification

            @Test func aListingThatTheDeltaAgreesWithCountsTowardTheDelta() async throws {
                try await Self.run(details: Self.details(captureTime: 15)) { bridge, store, governor in
                    let loaded = try await Self.loadWithNewPhotos(bridge)
                    #expect(loaded.count == 6, "the listing is published as before")
                    await bridge.waitForEventDeltaCheck()
                    let state = try #require(Self.qualification(store))
                    #expect(state.matches == 1 && state.mismatches == 0 && state.matchedKinds == ["added": 1])
                    #expect(await Self.detailsRequests(governor) == 1, "one details batch, sent as the check's cause")
                    #expect(bridge.eventDeltaCheckObservation.priorities == [.background], "at background priority")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaMatches == 1 && support?.eventDeltaMismatches == 0)
                }
            }

            @Test func aDisagreementTurnsTheDeltaOffAndStopsFurtherChecks() async throws {
                // The details name another capture time than the listing.
                try await Self.run(details: Self.details(captureTime: 99)) { bridge, store, governor in
                    let loaded = try await Self.loadWithNewPhotos(bridge)
                    #expect(loaded.count == 6 && loaded.contains { $0.captureTime == Date(timeIntervalSince1970: 15) })
                    await bridge.waitForEventDeltaCheck()
                    let state = try #require(Self.qualification(store))
                    #expect(state.isOff && state.mismatchedKinds == ["added": 1])
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaMismatches == 1 && support?.eventDeltaMismatchedKinds == ["added": 1])

                    _ = try await Self.loadWithNewPhotos(bridge, from: 2)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Self.detailsRequests(governor) == 1, "no further check while it is off")
                    #expect(try #require(Self.qualification(store)).mismatches == 1)
                }
            }

            @Test func aMismatchThatCannotBeWrittenStillTurnsTheDeltaOffForTheSession() async throws {
                try await Self.run(details: Self.details(captureTime: 99)) { bridge, store, governor in
                    var qualified = Qualification(appVersion: DriveSDKBridge.eventDeltaAppVersion)
                    for _ in 0..<3 { qualified.recordMatch(kinds: [.added], hadEvents: true) }
                    #expect(store.setEventDeltaQualification(try #require(qualified.stored)))
                    await bridge.failEventDeltaQualificationResultWrites()
                    _ = try await Self.loadWithNewPhotos(bridge)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await bridge.eventDeltaIsOffInMemory)
                    let persisted = try #require(Self.qualification(store))
                    #expect(persisted.mismatches == 0, "the result write failed")
                    #expect(!persisted.allows([.added]), "a fresh read cannot enable the update")
                    _ = try await Self.loadWithNewPhotos(bridge, from: 2)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Self.detailsRequests(governor) == 1, "no further check")
                }
            }

            @Test func aMismatchThatCouldNotBeWrittenIsWrittenAgainByTheNextLoad() async throws {
                try await Self.run(details: Self.details(captureTime: 99)) { bridge, store, _ in
                    await bridge.failEventDeltaQualificationResultWrites()
                    _ = try await Self.loadWithNewPhotos(bridge)
                    await bridge.waitForEventDeltaCheck()
                    #expect(try #require(Self.qualification(store)).mismatches == 0, "the write failed")
                    await bridge.restoreEventDeltaQualificationWrites()
                    _ = try await Self.loadWithNewPhotos(bridge, from: 2)
                    await bridge.waitForEventDeltaCheck()
                    #expect(try #require(Self.qualification(store)).mismatches == 1, "the next load wrote it")
                }
            }

            @Test func aCheckCannotStartWithoutSavingItsAttempt() async throws {
                try await Self.run(details: Self.details(captureTime: 99)) { bridge, store, governor in
                    var qualified = Qualification(appVersion: DriveSDKBridge.eventDeltaAppVersion)
                    for _ in 0..<3 { qualified.recordMatch(kinds: [.added], hadEvents: true) }
                    #expect(store.setEventDeltaQualification(try #require(qualified.stored)))
                    await bridge.failEventDeltaQualificationWrites()
                    _ = try await Self.loadWithNewPhotos(bridge)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Self.detailsRequests(governor) == 0)
                    #expect(await bridge.eventDeltaIsOffInMemory)

                    await bridge.restoreEventDeltaQualificationWrites()
                    await bridge.setEventDeltaLibrarySizeFloorForTesting(1_501)
                    StubURLProtocol.route("POST /drive/photos/volumes/vol1/links", json: Self.details(ids: ["p6"]))
                    _ = try await Self.loadWithNewPhotos(
                        bridge, from: 2,
                        events: [
                            #"{"EventType":1,"ContextShareID":"share1","Link":{"LinkID":"p6","Type":2,"State":1}}"#
                        ],
                        listing: (0..<7).map { "p\($0)" })
                    #expect(await Self.detailsRequests(governor) == 0)
                    let support = await bridge.librarySyncSupportSnapshot(now: Self.supportTime)
                    #expect(support?.lastSuccessfulLoad?.sourcePath == .authoritative)
                }
            }

            @Test(arguments: [false, true])
            func aFailedQualificationReservationRequiresFreshChecksAfterReopening(sidecarFails: Bool) async throws {
                try await Self.run(
                    details: Self.details(captureTime: 90),
                    afterShutdown: { directory in
                        let store = try #require(
                            TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
                        let (bridge, _) = try await StubbedLibrary.makeBridge(
                            directory: directory, store: store, uid: "delta-check", protocols: [StubURLProtocol.self])
                        await bridge.setEventDeltaLibrarySizeFloorForTesting(1_501)
                        StubURLProtocol.route("POST /drive/photos/volumes/vol1/links", json: Self.details(ids: ["p6"]))
                        do {
                            _ = try await Self.loadWithNewPhotos(
                                bridge, from: 2,
                                events: [
                                    #"{"EventType":1,"ContextShareID":"share1","Link":{"LinkID":"p6","Type":2,"State":1}}"#
                                ],
                                listing: (0..<7).map { "p\($0)" })
                            let support = await bridge.librarySyncSupportSnapshot(now: Self.supportTime)
                            #expect(support?.lastSuccessfulLoad?.sourcePath == .authoritative)
                            await bridge.waitForEventDeltaCheck()
                            #expect(Self.qualification(store)?.allows([]) == false)
                        } catch {
                            await bridge.shutdown()
                            throw error
                        }
                        await bridge.shutdown()
                    },
                    { bridge, store, _ in
                        var qualified = Qualification(appVersion: DriveSDKBridge.eventDeltaAppVersion)
                        for _ in 0..<3 { qualified.recordMatch(kinds: [.added], hadEvents: true) }
                        #expect(store.setEventDeltaQualification(try #require(qualified.stored)))
                        let marker = try #require(
                            Mirror(reflecting: bridge).children.first { $0.label == "qualificationReservationURL" }?
                                .value as? URL)
                        if sidecarFails {
                            try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
                        } else {
                            await bridge.failEventDeltaQualificationWrites()
                        }
                        _ = try await Self.loadWithNewPhotos(bridge)
                        await bridge.waitForEventDeltaCheck()
                        if sidecarFails, FileManager.default.fileExists(atPath: marker.path) {
                            try FileManager.default.removeItem(at: marker)
                        }
                    })
            }

            @Test(arguments: [false, true])
            func anUnusableReservationPathPreservesTheAttemptBudget(directory: Bool) async throws {
                try await Self.run(details: Self.details(captureTime: 15)) { bridge, store, governor in
                    var state = Qualification(appVersion: DriveSDKBridge.eventDeltaAppVersion)
                    for _ in 0..<60 { state.recordAttempt() }
                    #expect(store.setEventDeltaQualification(try #require(state.stored)))
                    let marker = try #require(
                        Mirror(reflecting: bridge).children.first { $0.label == "qualificationReservationURL" }?
                            .value as? URL)
                    if directory {
                        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
                    } else {
                        try Data().write(to: marker)
                    }
                    _ = try await Self.loadWithNewPhotos(bridge)
                    await bridge.waitForEventDeltaCheck()
                    #expect(Self.qualification(store)?.attempts == 60)
                    #expect(await Self.detailsRequests(governor) == 0)
                }
            }

            @Test func aHistoryResetDuringTheCheckPersistsTheNeedForProof() async throws {
                try await Self.run(details: Self.details(captureTime: 15)) { bridge, store, _ in
                    _ = try await Self.loadWithNewPhotos(bridge, historyResetsAfterTheLoad: true)
                    await bridge.waitForEventDeltaCheck()
                    #expect(store.continuityRecoveryState() == .stored("1"))
                    StubURLProtocol.route(
                        "GET /drive/v2/volumes/vol1/events/event-2",
                        json: #"{"Code":1000,"EventID":"event-2","More":false,"Refresh":false,"Events":[]}"#)
                    let baseline = try await bridge.monitorBaseline(
                        for: TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-2"))
                    #expect(try await bridge.libraryChangeToken() != baseline)
                }
            }

            @Test func cancellingACheckFinishesThePersistedAttemptWithoutAMismatch() async throws {
                try await Self.run(
                    details: Self.details(captureTime: 15),
                    afterShutdown: { directory in
                        let store = try #require(
                            TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
                        let state = try #require(Self.qualification(store))
                        #expect(state.attempts == 1)
                        #expect(state.checks == 1)
                        #expect(!state.attemptInProgress)
                        #expect(!state.isOff)
                    },
                    { bridge, store, _ in
                        var input = try Self.checkInput()
                        input.planned = input.listed
                        StubbedLibrary.routeEvents(from: 8)
                        let reached = AsyncTestSignal()
                        let release = AsyncTestSignal()
                        let finished = AsyncTestSignal()
                        defer { release.fire() }
                        await bridge.afterSDKEventEnumeration {
                            await withTaskCancellationHandler {
                                reached.fire()
                                await release.wait()
                            } onCancel: {
                                release.fire()
                            }
                        }
                        try #require(await bridge.startEventDeltaCheckForTesting(input))
                        let wait = Task {
                            await bridge.waitForEventDeltaCheck()
                            finished.fire()
                        }
                        try #require(await reached.wait(until: finished))
                        let pending = try #require(Self.qualification(store))
                        #expect(pending.attemptInProgress)
                        await bridge.shutdown()
                        await wait.value
                    })
            }

            @Test func aStateThatTheStoreCannotSayStartsNoCheck() async throws {
                try await Self.run(details: Self.details(captureTime: 15)) { bridge, store, governor in
                    // A state that cannot be read may hold a switch-off, so no check may overwrite it.
                    #expect(store.setEventDeltaQualification("not a state"))
                    _ = try await Self.loadWithNewPhotos(bridge)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Self.detailsRequests(governor) == 0)
                    #expect(store.eventDeltaQualification() == .stored("not a state"))
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "stateUnreadable")
                }
            }

            @Test func theCountsAreInTheReportAfterARelaunchWithoutACheck() async throws {
                try await Self.run(details: nil) { bridge, store, _ in
                    var state = try #require(
                        Qualification(read: .absent, appVersion: DriveSDKBridge.eventDeltaAppVersion))
                    state.recordAttempt()
                    state.recordAttempt()
                    state.recordAttempt()
                    state.recordMatch(kinds: [.added], hadEvents: true)
                    state.recordMatch(kinds: [.added], hadEvents: true)
                    state.recordFallback(reason: TimelineEventDelta.Fallback.roleUnknown.rawValue)
                    #expect(store.setEventDeltaQualification(state.stored ?? ""))
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaMatches == 2 && support?.eventDeltaMismatches == 0)
                    #expect(support?.eventDeltaChecks == 3 && support?.eventDeltaAttempts == 3)
                    #expect(support?.eventDeltaRoleFieldMissing == true)
                }
            }

            @Test func aFailedDetailsReadLeavesTheLoadAndTheCountsAsTheyAre() async throws {
                try await Self.run(details: nil) { bridge, store, _ in
                    let loaded = try await Self.loadWithNewPhotos(bridge)
                    #expect(loaded.count == 6)
                    await bridge.waitForEventDeltaCheck()
                    let state = try #require(Self.qualification(store))
                    #expect(state.matches == 0 && state.mismatches == 0 && state.checks == 0 && state.attempts == 1)
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "readFailed")
                }
            }

            @Test func aReasonToListCountsAsACheckAndSendsNoProbe() async throws {
                // Details without the main photo field do not say whether the link is a main photo.
                let details =
                    #"{"Code":1000,"Links":[{"Link":{"LinkID":"p5","ParentLinkID":"root","State":1,"Type":2},"#
                    + #""Photo":{"CaptureTime":15,"Tags":[],"RelatedPhotosLinkIDs":[]}}]}"#
                try await Self.run(details: details) { bridge, store, governor in
                    _ = try await Self.loadWithNewPhotos(bridge)
                    await bridge.waitForEventDeltaCheck()
                    let state = try #require(Self.qualification(store))
                    #expect(state.matches == 0 && state.mismatches == 0 && state.checks == 1 && state.roleFieldMissing)
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == TimelineEventDelta.Fallback.roleUnknown.rawValue)
                    #expect(await Self.probeRequests(governor) == 0, "a reason to list needs no probe")
                    _ = try await Self.loadWithNewPhotos(bridge, from: 2)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Self.detailsRequests(governor) == 1, "the checks stopped for this version")
                }
            }

            @Test func aChangeAfterTheListingDiscardsTheCheck() async throws {
                // The details disagree, but a new event after the listing makes the comparison worthless.
                try await Self.run(details: Self.details(captureTime: 99)) { bridge, store, governor in
                    _ = try await Self.loadWithNewPhotos(bridge, cursorMovesAfterTheLoad: true)
                    await bridge.waitForEventDeltaCheck()
                    let state = try #require(Self.qualification(store))
                    #expect(state.matches == 0 && state.mismatches == 0 && state.checks == 0)
                    #expect(state.attempts == 1, "a discarded check counts as an attempt and as nothing else")
                    #expect(await Self.probeRequests(governor) == 1)
                }
            }

            @Test func aCursorThatMovedDuringTheLoadStartsNoCheck() async throws {
                try await Self.run(details: Self.details(captureTime: 15)) { bridge, _, governor in
                    _ = try await Self.loadWithNewPhotos(bridge, cursorMovesDuringTheLoad: true)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Self.detailsRequests(governor) == 0)
                    #expect(await Self.probeRequests(governor) == 0)
                }
            }

            @Test func moreThan150ChangedLinksAreReadInBatchesOf150() async throws {
                let count = 151
                let ids = (5..<(5 + count)).map { "p\($0)" }
                try await Self.run(details: Self.details(ids: ids)) { bridge, store, governor in
                    _ = try await Self.loadWithNewPhotos(bridge, count: count)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Self.detailsRequests(governor) == 2, "150 links and 1 link")
                    #expect(bridge.eventDeltaCheckObservation.priorities == [.background, .background])
                    #expect(try #require(Self.qualification(store)).matches == 1)
                }
            }

            @Test func onlyOneCheckRunsAtATimeAndNoneStartsAfterShutdown() async throws {
                try await Self.run(details: Self.details(captureTime: 15)) { bridge, _, _ in
                    let input = try Self.checkInput()
                    // The details route never answers: the first check stays in flight until the shutdown ends it.
                    StubURLProtocol.hang("POST /drive/photos/volumes/vol1/links")
                    var started: [Bool] = []
                    for _ in 0..<3 { started.append(await bridge.startEventDeltaCheckForTesting(input)) }
                    #expect(started == [true, false, false], "one check at a time")
                    await bridge.shutdown()
                    #expect(await bridge.startEventDeltaCheckForTesting(input) == false, "no check after the shutdown")
                }
            }

            // MARK: Fixture

            static func details(captureTime: Int) -> String {
                details(ids: ["p5"], captureTime: captureTime)
            }

            /// The details of `ids`; the capture time is the one that the listing gives (`StubbedLibrary.listingBody`: 10 plus
            /// the position) unless `captureTime` names one.
            static func details(ids: [String], captureTime: Int? = nil) -> String {
                let links = ids.map { id -> String in
                    let time = captureTime ?? (10 + (Int(id.dropFirst()) ?? 0))
                    return #"{"Link":{"LinkID":"\#(id)","ParentLinkID":"root","State":1,"Type":2},"#
                        + #""Photo":{"MainPhotoLinkID":null,"CaptureTime":\#(time),"Tags":[],"RelatedPhotosLinkIDs":[]}}"#
                }
                return #"{"Code":1000,"Links":[\#(links.joined(separator: ","))]}"#
            }

            static func qualification(_ store: TimelineMetadataStore) -> Qualification? {
                Qualification(read: store.eventDeltaQualification(), appVersion: DriveSDKBridge.eventDeltaAppVersion)
            }

            /// The feed moves from event `from` to the next one with `count` new photos, which the listing shows as `p5`...
            /// With `cursorMovesAfterTheLoad`, the probe after the end of the load sees one more event; with
            /// `cursorMovesDuringTheLoad`, the end of the load sees it.
            static func loadWithNewPhotos(
                _ bridge: DriveSDKBridge, from: Int = 1, count: Int = 1, cursorMovesAfterTheLoad: Bool = false,
                cursorMovesDuringTheLoad: Bool = false, historyResetsAfterTheLoad: Bool = false,
                events: [String]? = nil, listing: [String]? = nil
            ) async throws -> [PhotoItem] {
                let to = from + 1
                let created =
                    (events
                    ?? (0..<count).map {
                        #"{"EventType":1,"ContextShareID":"share1","Link":{"LinkID":"p\#(5 + $0)","Type":2,"State":1}}"#
                    }).joined(separator: ",")
                StubURLProtocol.route(
                    "GET /drive/volumes/vol1/events/event-\(from)",
                    json: #"{"Code":1000,"EventID":"event-\#(to)","More":0,"Refresh":0,"Events":[\#(created)]}"#)
                StubURLProtocol.route(
                    "GET /drive/v2/volumes/vol1/events/event-\(from)",
                    json: #"{"Code":1000,"EventID":"event-\#(to)","More":false,"Refresh":false,"Events":[]}"#)
                // The first answer ends the load; a further one answers the probe of the check.
                let ending = cursorMovesDuringTheLoad ? to + 1 : to
                let after = cursorMovesAfterTheLoad || historyResetsAfterTheLoad ? to + 1 : to
                StubURLProtocol.routeSequence(
                    "GET /drive/v2/volumes/vol1/events/event-\(to)",
                    responses: [
                        (200, #"{"Code":1000,"EventID":"event-\#(ending)","More":false,"Refresh":false,"Events":[]}"#),
                        (
                            200,
                            #"{"Code":1000,"EventID":"event-\#(after)","More":false,"Refresh":\#(historyResetsAfterTheLoad),"Events":[]}"#
                        ),
                    ])
                StubURLProtocol.route(
                    "GET /drive/volumes/vol1/events/event-\(to)",
                    json: #"{"Code":1000,"EventID":"event-\#(to)","More":0,"Refresh":0,"Events":[]}"#)
                StubURLProtocol.route(
                    "GET /drive/volumes/vol1/photos",
                    json: StubbedLibrary.listingBody(listing ?? (0..<(5 + count)).map { "p\($0)" }))
                return try await bridge.loadTimelineSnapshot { _ in }.sections.flatMap(\.items)
            }

            /// A check input for the first new photo, built the way a load builds it.
            static func checkInput() throws -> TimelineEventDeltaCheckInput {
                typealias Model = TimelineEventDeltaTests
                var server = Model.Server()
                for index in 0..<5 { server.links["p\(index)"] = .init(id: "p\(index)", kind: .main, captureTime: 1) }
                var qualification = try #require(
                    Qualification(read: .absent, appVersion: DriveSDKBridge.eventDeltaAppVersion))
                qualification.recordFallback(reason: "burstInvolved")
                let saved = Model.listed(server, evidence: [:])
                let token = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-8")
                return try #require(
                    TimelineEventDeltaCheckInput.prepare(
                        listed: saved, pages: Model.pages([Model.event(1, "p5")]), cachedEventToken: "event-8",
                        startEventToken: Model.cursor, endEventToken: Model.cursor,
                        scope: .init(volumeID: "vol1", photosShareID: "share1", photosRootLinkID: "root"),
                        conditions: .init(), mediaTypeEvidence: [:], mayReadMotions: true, qualification: qualification,
                        storedValidationToken: { token }, motionRuleIsCurrent: { true }, savedItems: { saved }))
            }

            private static let supportTime = Date(timeIntervalSince1970: 2_000_000_000)

            /// `details` answers the Photos link details; nil refuses them.
            static func run(
                details: String?, initialListing: String? = nil, metadataLinks: String = "",
                protocols: [AnyClass] = [StubURLProtocol.self], orderStore: TimelineOrderMetadataStore? = nil,
                afterShutdown: ((URL) async throws -> Void)? = nil,
                _ body: (DriveSDKBridge, TimelineMetadataStore, ProtonRequestGovernor) async throws -> Void
            ) async throws {
                StubURLProtocol.reset()
                try await StubbedLibrary.withStore { directory, store in
                    StubbedLibrary.routeShare()
                    StubbedLibrary.routeEvents(from: 0)
                    StubURLProtocol.route("GET /drive/volumes/vol1/trash", json: #"{"Code":1000,"Trash":[]}"#)
                    StubURLProtocol.route(
                        "POST /drive/shares/share1/links/fetch_metadata",
                        json: #"{"Code":1000,"Links":[\#(metadataLinks)]}"#)
                    StubURLProtocol.route(
                        "POST /drive/photos/volumes/vol1/links", status: details == nil ? 422 : 200,
                        json: details ?? #"{"Code":2501,"Error":"refused"}"#)
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos",
                        json: initialListing ?? StubbedLibrary.listingBody((0..<5).map { "p\($0)" }))
                    let (bridge, governor) = try await StubbedLibrary.makeBridge(
                        directory: directory, store: store, uid: "delta-check", protocols: protocols,
                        orderStore: orderStore)
                    do {
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                        try await body(bridge, store, governor)
                    } catch {
                        await bridge.shutdown()
                        throw error
                    }
                    await bridge.shutdown()
                    try await afterShutdown?(directory)
                }
            }

            /// The Photos link details that the check read, under its own cause.
            static func detailsRequests(_ governor: ProtonRequestGovernor) async -> Int {
                await count(governor, endpoint: "/drive/photos/volumes/{id}/links")
            }

            /// The event probes that the check sent, under its own cause.
            static func probeRequests(_ governor: ProtonRequestGovernor) async -> Int {
                await count(governor, endpoint: "/drive/v2/volumes/{id}/events/{id}")
            }

            private static func count(_ governor: ProtonRequestGovernor, endpoint: String) async -> Int {
                await governor.requestSupportSnapshot().counts
                    .filter { $0.cause == "timeline.delta" && $0.endpoint == endpoint }
                    .reduce(0) { $0 + $1.count }
            }
        }
    }
#endif
