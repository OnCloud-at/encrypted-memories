import Foundation
import PhotosCore
import ProtonDriveSDK
import SQLiteTestSupport
import Testing
import UploadCore

@testable import ProtonDriveBackend

#if DEBUG
    /// A library load that updates the saved library from the volume events, over stubbed Proton routes. The saved library
    /// holds `p0` to `p4` after the first load; the next load sees one new photo `p5` in the events and in the listing, so
    /// the library that it publishes is the same with or without a listing. What differs is whether a listing ran.
    extension DriveSessionStubSuite {
        @Suite struct TimelineEventDeltaUseTests {
            typealias Fixture = TimelineEventDeltaCheckLoadTests
            typealias Qualification = TimelineEventDeltaQualification
            typealias Cadence = TimelineEventDeltaCadence

            static let allKinds: Set<Qualification.ChangeKind> = [.added, .changed, .removed]

            @Test func aQualifiedAccountUpdatesTheLibraryWithoutAListing() async throws {
                try await Self.run { bridge, store, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    let loaded = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(Self.readsDetailsBeforeListing(since: mark))
                    #expect(loaded.map(\.uid.nodeID).sorted() == (0..<6).map { "p\($0)" })
                    #expect(await Self.listings(governor) == before, "no listing was sent")
                    #expect(await Fixture.detailsRequests(governor) == 1)
                    // The cursor moved with the library, and the count of updates grew.
                    let token = try #require(store.validationToken())
                    #expect(token.hasSuffix("event-2"))
                    #expect(Cadence(stored: store.eventDeltaCadence())?.updates == 1)
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.lastSuccessfulLoad?.sourcePath == .eventDelta)
                    #expect(
                        support?.listedPhotoCount == nil, "the count of the last listing does not describe this load")
                    #expect(try store.load().count == 6)
                }
            }

            @Test(arguments: [false, true])
            func aLocalTrashDuringTheFinalProbeCannotReturnToTheSavedLibrary(hasEarlierUpdate: Bool) async throws {
                try await Self.run(protocols: [HeldRequestGate.self, StubURLProtocol.self]) { bridge, store, _ in
                    let uid = PhotoUID(volumeID: "vol1", nodeID: "p1")
                    StubURLProtocol.route(
                        "POST /drive/v2/volumes/vol1/trash_multiple",
                        json: #"{"Code":1001,"Responses":[{"LinkID":"p1","Response":{"Code":1000}}]}"#)
                    let changed =
                        #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"p1","Type":2,"State":1}}"#
                    let added = #"{"EventType":1,"ContextShareID":"share1","Link":{"LinkID":"p5","Type":2,"State":1}}"#
                    let ended = try await Self.loadHoldingFinalProbe(
                        bridge, events: hasEarlierUpdate ? [changed, added] : nil
                    ) {
                        try await bridge.trash([uid])
                        #expect(store.items(for: [uid]).isEmpty)
                    }
                    #expect(Set(ended.map(\.uid.nodeID)) == ["p0", "p2", "p3", "p4", "p5"])
                    #expect(store.items(for: [uid]).isEmpty)
                    let repository: any PhotosRepository = bridge
                    let cached = try #require(await repository.cachedTimelineSnapshot())
                    #expect(!cached.sections.flatMap(\.items).contains { $0.uid == uid })
                }
            }

            @Test func repeatedLocalTrashDuringFinalProbesCompletesWithAFullListing() async throws {
                try await Self.run(protocols: [HeldRequestGate.self, StubURLProtocol.self]) { bridge, store, governor in
                    let listings = await Self.listings(governor)
                    let finished = AsyncTestSignal()
                    HeldRequestGate.reset()
                    HeldRequestGate.hold { $0.url?.path == "/drive/v2/volumes/vol1/events/event-2" }
                    let load = Task {
                        defer { finished.fire() }
                        return try await Fixture.loadWithNewPhotos(bridge)
                    }
                    defer {
                        load.cancel()
                        HeldRequestGate.reset()
                    }
                    for node in ["p1", "p2"] {
                        try #require(await HeldRequestGate.waitForHoldSignal(until: finished))
                        StubURLProtocol.route(
                            "POST /drive/v2/volumes/vol1/trash_multiple",
                            json: #"{"Code":1001,"Responses":[{"LinkID":"\#(node)","Response":{"Code":1000}}]}"#)
                        try await bridge.trash([PhotoUID(volumeID: "vol1", nodeID: node)])
                        if node == "p2" { HeldRequestGate.hold { _ in false } }
                        HeldRequestGate.release(
                            body: #"{"Code":1000,"EventID":"event-2","More":false,"Refresh":false,"Events":[]}"#)
                    }
                    let items = try await load.value
                    #expect(Set(items.map(\.uid.nodeID)) == ["p0", "p3", "p4", "p5"])
                    #expect(store.validationToken()?.hasSuffix("event-2") == true)
                    #expect(await Self.listings(governor) == listings + 1)
                }
            }

            @Test func anIncompleteEventPageDoesNotValidateTheSavedInventory() async throws {
                try await Self.run { bridge, store, _ in
                    StubbedLibrary.routeEvents(from: 1)
                    let envelope = #"{"Code":1000,"EventID":"event-2"}"#
                    StubURLProtocol.route("GET /drive/volumes/vol1/events/event-1", json: envelope)
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos",
                        json: StubbedLibrary.listingBody(["p0", "p1", "p2", "p3", "p4", "p5"]))
                    let loaded = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(loaded.sections.flatMap(\.items).contains { $0.uid.nodeID == "p5" })
                    #expect(store.validationToken()?.hasSuffix("event-2") != true)
                    let page = try JSONDecoder().decode(VolumeEventPage.self, from: Data(envelope.utf8))
                    #expect(
                        !RemotePhotoRelationshipGroups.replaysFirstPass(
                            resumedBuild: false, since: "event-2", page: page))
                }
            }

            @Test func aShortPageIsReadAgainBeforeTheHistoryIsDiscarded() async throws {
                try await Self.run { bridge, _, _ in
                    let route = "GET /drive/volumes/vol1/events/event-1"
                    let removal =
                        #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"p1","Type":2,"State":2}}"#
                    let good = #"{"Code":1000,"EventID":"event-2","More":0,"Refresh":0,"Events":[]}"#
                    for invalid in [
                        #"{"Code":1000,"EventID":"event-2","Events":[\#(removal)]}"#,
                        #"{"Code":1000}"#,
                        #"{"Code":2000,"EventID":"wrong","More":0,"Refresh":0,"Events":[]}"#,
                        #"{"Code":1000,"EventID":"wrong","More":0,"Refresh":2,"Events":[]}"#,
                        #"{"Code":1000,"EventID":"event-1","More":1,"Refresh":0,"Events":[]}"#,
                        good.replacingOccurrences(of: "event-2", with: "intermediate"),
                        #"{"Code":1000,"EventID":"event-2","More":0,"Refresh":0,"Partial":1,"Events":[\#(removal)]}"#,
                    ] {
                        StubURLProtocol.routeSequence(route, responses: [(200, invalid), (200, good)])
                        let changes = try await bridge.remoteEventChanges(
                            since: "event-1", currentEventToken: "event-2", volumeID: "vol1")
                        #expect(changes?.isWholeRange == true)
                        #expect(changes?.removed.isEmpty == true)
                        #expect(changes?.pages.map(\.eventID) == ["event-2"])
                    }

                    StubURLProtocol.routeSequence(route, responses: [(200, good), (200, good)])
                    let early = try await bridge.remoteEventChanges(
                        since: "event-1", currentEventToken: "event-3", volumeID: "vol1")
                    #expect(early == nil)
                    let short = #"{"Code":1000,"EventID":"event-3"}"#
                    let more = #"{"Code":1000,"EventID":"event-2","More":1,"Refresh":0,"Events":[]}"#
                    StubURLProtocol.routeSequence(route, responses: [(200, short), (200, more)])
                    StubURLProtocol.routeSequence(
                        "GET /drive/volumes/vol1/events/event-2",
                        responses: [(200, short), (200, good.replacingOccurrences(of: "event-2", with: "event-3"))])
                    let twice = try await bridge.remoteEventChanges(
                        since: "event-1", currentEventToken: "event-3", volumeID: "vol1")
                    #expect(twice == nil, "one retry covers the whole range")

                    let reset = #"{"Code":1000,"EventID":"event-2","More":0,"Refresh":1,"Events":[]}"#
                    StubURLProtocol.routeSequence(route, responses: [(200, reset), (200, good)])
                    let lost = try await bridge.remoteEventChanges(
                        since: "event-1", currentEventToken: "event-2", volumeID: "vol1")
                    #expect(lost == nil, "a server reset is final")
                }
            }

            @Test func aCycleInTheEventPagesCannotValidateTheSavedInventory() async throws {
                try await Self.run { bridge, store, _ in
                    StubbedLibrary.routeEvents(from: 1)
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/events/event-1",
                        json: #"{"Code":1000,"EventID":"other","More":1,"Refresh":0,"Events":[]}"#)
                    // Repeating the cycle after the retry still requires a listing.
                    StubURLProtocol.routeSequence(
                        "GET /drive/volumes/vol1/events/other",
                        responses: [
                            (200, #"{"Code":1000,"EventID":"event-1","More":1,"Refresh":0,"Events":[]}"#),
                            (200, #"{"Code":1000,"EventID":"event-1","More":1,"Refresh":0,"Events":[]}"#),
                            (200, #"{"Code":1000,"EventID":"event-2","More":0,"Refresh":0,"Events":[]}"#),
                        ])
                    let loaded = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!loaded.isProven)
                    #expect(store.validationToken()?.hasSuffix("event-1") == true)
                }
            }

            @Test func aTerminalPageCannotReturnToAnEarlierCursor() async throws {
                try await Self.run { bridge, _, _ in
                    for (from, to, more) in [
                        ("event-1", "event-2", 1), ("event-2", "event-3", 1), ("event-3", "event-2", 0),
                    ] {
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/events/\(from)",
                            json: #"{"Code":1000,"EventID":"\#(to)","More":\#(more),"Refresh":0,"Events":[]}"#)
                    }
                    let changes = try await bridge.remoteEventChanges(
                        since: "event-1", currentEventToken: "event-2", volumeID: "vol1")
                    #expect(changes == nil)
                }
            }

            @Test func aLongEventRangeKeepsARemovalOutOfTheSavedLibrary() async throws {
                try await Self.run { bridge, store, _ in
                    StubbedLibrary.routeEvents(from: 101)
                    StubURLProtocol.route(
                        "GET /drive/v2/volumes/vol1/events/event-1",
                        json: #"{"Code":1000,"EventID":"event-102","More":false,"Refresh":false,"Events":[]}"#)
                    for index in 1...101 {
                        let more = index == 101 ? 0 : 1
                        let events =
                            index == 100
                            ? #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"p1","Type":2,"State":2}}"#
                            : ""
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/events/event-\(index)",
                            json:
                                #"{"Code":1000,"EventID":"event-\#(index + 1)","More":\#(more),"Refresh":0,"Events":[\#(events)]}"#
                        )
                    }
                    let clock = TimelineContinuityShowTests.QuietClock()
                    await bridge.setContinuityClockForTesting { clock.now }
                    for seconds in [0, 12, 30] {
                        clock.advance(to: seconds)
                        let snapshot = try await bridge.loadTimelineSnapshot { _ in }
                        if snapshot.isProven { break }
                    }
                    let savedIDs = Set(try store.load().map(\.uid.nodeID))
                    #expect(store.validationToken()?.hasSuffix("event-102") == true)
                    #expect(savedIDs == ["p0", "p2", "p3", "p4"])
                }
            }

            @Test(arguments: [true, false])
            func anActiveEventEndsTheLocalTrashWaitOnlyWithCurrentLinkEvidence(verified: Bool) async throws {
                try await Self.run(librarySize: 1_501) { bridge, store, governor in
                    let uid = PhotoUID(volumeID: "vol1", nodeID: "p1")
                    let saved = store.validationToken()
                    let before = await Self.listings(governor)
                    StubURLProtocol.route(
                        "POST /drive/v2/volumes/vol1/trash_multiple",
                        json: #"{"Code":1001,"Responses":[{"LinkID":"p1","Response":{"Code":1000}}]}"#)
                    try await bridge.trash([uid])
                    StubURLProtocol.route(
                        "POST /drive/photos/volumes/vol1/links",
                        json: verified ? Fixture.details(ids: ["p1"]) : #"{"Code":1000,"Links":[]}"#)
                    let events = [
                        #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"p1","Type":2,"State":2}}"#,
                        #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"p1","Type":2,"State":1}}"#,
                    ]
                    let shown = try await Fixture.loadWithNewPhotos(bridge, events: events)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(shown.contains { $0.uid == uid } == verified)
                    #expect(!store.items(for: [uid]).isEmpty == verified)
                    #expect((store.validationToken() != saved) == verified)
                }
            }

            @Test func aQualifiedAccountMustBeAbleToWriteItsStateBeforeUsingAnUpdate() async throws {
                try await Self.run { bridge, _, governor in
                    let before = await Self.listings(governor)
                    await bridge.failEventDeltaQualificationWrites()
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(await bridge.eventDeltaIsOffInMemory)
                }
            }

            @Test(arguments: [(20, 500, 20), (21, 21, 0), (1, 501, 0)])
            func aLargeFeedKeepsVisibilityWithoutRetainingPages(
                pageCount: Int, eventCount: Int, retained: Int
            ) async throws {
                try await Self.run { bridge, _, _ in
                    for index in 0..<pageCount {
                        let since = index == 0 ? "event-1" : "page-\(index)"
                        let last = index == pageCount - 1
                        let next = last ? "event-2" : "page-\(index + 1)"
                        let more = last ? 0 : 1
                        let events =
                            last
                            ? Array(repeating: #"{"EventType":0,"Link":{"LinkID":"p1"}}"#, count: eventCount).joined(
                                separator: ",")
                            : ""
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/events/\(since)",
                            json:
                                #"{"Code":1000,"EventID":"\#(next)","More":\#(more),"Refresh":0,"Events":[\#(events)]}"#
                        )
                    }
                    let result = try #require(
                        await bridge.remoteEventChanges(
                            since: "event-1", currentEventToken: "event-2", volumeID: "vol1"))
                    #expect(result.removed == ["p1"])
                    #expect(result.pages.count == retained)
                }
            }

            @Test func aMalformedMainPhotoFieldCannotMakeARelatedFileAppearInTheLibrary() async throws {
                let details = Fixture.details(captureTime: 15)
                    .replacingOccurrences(of: #""MainPhotoLinkID":null"#, with: #""MainPhotoLinkID":1"#)
                try await Self.run(details: .body(details)) { bridge, store, _ in
                    StubURLProtocol.route(
                        "POST /drive/shares/share1/links/fetch_metadata", json: #"{"Code":1000,"Links":[]}"#)
                    let loaded = try await Fixture.loadWithNewPhotos(bridge, listing: ["p0", "p1", "p2", "p3", "p4"])
                    #expect(!loaded.contains { $0.uid.nodeID == "p5" })
                    #expect(store.items(for: [.init(volumeID: "vol1", nodeID: "p5")]).isEmpty)
                }
            }

            @Test func newerMediaTypeEvidenceSurvivesAConcurrentUpdate() async throws {
                try await Self.run(protocols: [HeldRequestGate.self, StubURLProtocol.self]) { bridge, store, _ in
                    let uid = PhotoUID(volumeID: "vol1", nodeID: "p1")
                    let ended = try await Self.loadHoldingFinalProbe(bridge) {
                        let evidence = store.recordMediaTypeEvidence([uid: "video/quicktime"])
                        #expect(evidence.succeeded)
                        #expect(store.items(for: [uid]).first?.isVideo == true)
                    }
                    #expect(ended.first { $0.uid == uid }?.isVideo == true)
                    #expect(store.items(for: [uid]).first?.isVideo == true)
                }
            }

            /// A change of the media types or the order during a load voids it, except the details that a photo read
            /// resolved, as the location crawl does all the time: they are saved, with one raised revision, when the
            /// load ends in any way.
            @Test(arguments: [false, true])
            func aChangedProjectionLeavesTheForcedListingUnproven(publishesOrder: Bool) async throws {
                try await StubbedLibrary.withStore { directory, _ in
                    let order = try #require(
                        TimelineOrderMetadataStore(url: directory.appendingPathComponent("order.sqlite")))
                    defer { order.close() }
                    let crawled = PhotoUID(volumeID: "vol1", nodeID: "p4")
                    var revisions = (types: 0, order: 0)
                    try await Fixture.run(
                        details: Fixture.details(captureTime: 15),
                        protocols: [HeldRequestGate.self, StubURLProtocol.self], orderStore: order,
                        afterShutdown: { directory in
                            let store = try #require(
                                TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
                            defer { store.close() }
                            #expect(store.mediaTypeEvidenceRevision() == revisions.types + 1, "after a shutdown")
                            #expect(store.items(for: [crawled]).first?.mediaType == "video/x-shutdown")
                        }
                    ) { bridge, store, _ in
                        let savedToken = try #require(store.validationToken())
                        let saved = try store.load()
                        let uid = try #require(saved.first?.uid)
                        try #require(order.synchronize(saved, classifiedUIDs: Set(saved.map(\.uid))))
                        try #require(order.record([uid: .init()]))
                        StubbedLibrary.routeEvents(from: 1)
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/photos",
                            json: StubbedLibrary.listingBody((0..<6).map { "p\($0)" }))
                        let finished = AsyncTestSignal()
                        HeldRequestGate.reset()
                        HeldRequestGate.hold { $0.url?.path == "/drive/v2/volumes/vol1/events/event-2" }
                        let load = Task {
                            defer { finished.fire() }
                            return try await bridge.loadTimelineSnapshot { _ in }
                        }
                        defer {
                            load.cancel()
                            HeldRequestGate.reset()
                        }
                        for node in ["p1", "p2", "p3"] {
                            try #require(await HeldRequestGate.waitForHoldSignal(until: finished))
                            if node == "p3", publishesOrder {
                                try #require(try order.publishCompletedSeconds())
                            } else {
                                let changed = PhotoUID(volumeID: "vol1", nodeID: node)
                                try #require(store.recordMediaTypeEvidence([changed: "video/quicktime"]).succeeded)
                            }
                            if node == "p3" { HeldRequestGate.hold { _ in false } }
                            HeldRequestGate.release(
                                body: #"{"Code":1000,"EventID":"event-2","More":false,"Refresh":false,"Events":[]}"#)
                        }
                        let snapshot = try await load.value
                        #expect(snapshot.sections.flatMap(\.items).contains { $0.uid.nodeID == "p5" })
                        #expect(!snapshot.isProven)
                        #expect(snapshot.listingStartedAt == nil)
                        #expect(store.validationToken() == savedToken)
                        let classified = PhotoUID(volumeID: "vol1", nodeID: publishesOrder ? "p2" : "p3")
                        #expect(store.items(for: [classified]).first?.isVideo == true)

                        // The crawl resolves a photo at the first event probe of the next load, and again with
                        // `mimeType` at the second one, between the start and the commit of the load. The check that
                        // the load before started probes the events, too, so it must end first.
                        func crawl(first: String, then mimeType: String) async {
                            await bridge.waitForEventDeltaCheck()
                            revisions = (store.mediaTypeEvidenceRevision(), order.revision)
                            let started = AsyncTestSignal()
                            await bridge.afterSDKEventEnumeration {
                                let metadata = PhotoMetadata(
                                    mimeType: started.hasFired ? mimeType : first, durationSeconds: 17)
                                _ = await bridge.recordMetadata(
                                    .init(metadata: metadata, timelineOrder: .init()), for: crawled)
                                started.fire()
                            }
                        }
                        await crawl(first: "image/x-started", then: "video/x-saved")
                        let undisturbed = try await bridge.loadTimelineSnapshot { _ in }
                        #expect(undisturbed.isProven)
                        #expect(store.validationToken()?.hasSuffix("event-2") == true, "the load is saved")
                        #expect(store.mediaTypeEvidenceRevision() == revisions.types + 1)
                        #expect(order.revision == revisions.order + 1)
                        #expect(store.items(for: [crawled]).first?.mediaType == "video/x-saved")
                        #expect(try store.load().first { $0.uid == crawled }?.durationSeconds == 17)

                        await crawl(first: "video/x-failed", then: "video/x-failed")
                        StubbedLibrary.routeEvents(from: 2)
                        StubURLProtocol.route("GET /drive/volumes/vol1/events/event-2", json: #"{"Code":1000}"#)
                        await #expect(throws: (any Error).self) { _ = try await bridge.loadTimelineSnapshot { _ in } }
                        #expect(store.mediaTypeEvidenceRevision() == revisions.types + 1)
                        #expect(store.items(for: [crawled]).first?.mediaType == "video/x-failed")

                        StubbedLibrary.routeEvents(from: 2)
                        await bridge.afterSDKEventEnumeration {}
                        for mimeType in ["video/x-cancelled", "video/x-shutdown"] {
                            await bridge.waitForEventDeltaCheck()
                            revisions.types = store.mediaTypeEvidenceRevision()
                            let ended = AsyncTestSignal()
                            HeldRequestGate.reset()
                            HeldRequestGate.hold { $0.url?.path.hasPrefix("/drive/v2/volumes/vol1/events/") == true }
                            let held = Task {
                                defer { ended.fire() }
                                return try await bridge.loadTimelineSnapshot { _ in }
                            }
                            try #require(await HeldRequestGate.waitForHoldSignal(until: ended))
                            await bridge.photoDetailsResolved(for: crawled, order: nil, mimeType: mimeType)
                            await bridge.photoDetailsResolved(for: crawled, order: .init(), mimeType: nil)
                            #expect(store.mediaTypeEvidenceRevision() == revisions.types, "nothing is saved yet")
                            let answer: @Sendable () -> Void = {
                                HeldRequestGate.hold { _ in false }
                                HeldRequestGate.release(
                                    body: #"{"Code":1000,"EventID":"event-3","More":false,"Refresh":false,"Events":[]}"#
                                )
                            }
                            guard mimeType == "video/x-cancelled" else {
                                // The load ends only after the shutdown has taken it over.
                                let takenOver = AsyncTestSignal()
                                await bridge.setTimelineLoadHooksForTesting(
                                    beforeFinish: { _ in await takenOver.waitIgnoringCancellation() },
                                    beforeCancellation: {
                                        answer()
                                        takenOver.fire()
                                    })
                                await bridge.shutdown()
                                break
                            }
                            held.cancel()
                            await #expect(throws: (any Error).self) { _ = try await held.value }
                            // The caller returns before its load ends: join the load, or run one more after it.
                            answer()
                            _ = try? await bridge.loadTimelineSnapshot { _ in }
                            #expect(store.mediaTypeEvidenceRevision() == revisions.types + 1)
                            #expect(store.items(for: [crawled]).first?.mediaType == mimeType)
                        }
                    }
                }
            }

            @Test func anAccountWithTooFewAgreeingChecksLists() async throws {
                try await Self.run(matches: Qualification.requiredMatches - 1) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                }
            }

            @Test func anAccountWhoseChecksTurnedTheUpdateOffLists() async throws {
                try await Self.run(mismatch: true) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                }
            }

            @Test func anAccountWithoutAStoredStateLists() async throws {
                // A lost state, for example after a recovery of the drive scope, only restarts the qualification.
                try await Self.run(storedState: false) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                }
            }

            @Test func aSessionThatTurnedTheUpdateOffLists() async throws {
                try await Self.run { bridge, _, governor in
                    await bridge.turnEventDeltaOffForTesting()
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                }
            }

            @Test func aLocalRebuildKeepsTheCountOfUpdates() async throws {
                try await Self.run { bridge, store, governor in
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(Cadence(stored: store.eventDeltaCadence())?.updates == 1)
                    // Only the media type of a photo changed: the library is rebuilt from the store, with no listing.
                    store.recordMediaTypeEvidence(
                        [PhotoUID(volumeID: "vol1", nodeID: "p1"): "video/quicktime"], publishRevision: false)
                    #expect(store.publishMediaTypeEvidenceRevision())
                    let before = await Self.listings(governor)
                    let loaded = try await bridge.loadTimelineSnapshot { _ in }.sections.flatMap(\.items)
                    #expect(loaded.first { $0.uid.nodeID == "p1" }?.isVideo == true)
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.lastSuccessfulLoad?.sourcePath == .localStore)
                    #expect(await Self.listings(governor) == before)
                    #expect(Cadence(stored: store.eventDeltaCadence())?.updates == 1, "a rebuild is no listing")

                    // A saved photo of another volume with a known link ID: the saved library is not used.
                    try Self.saveForeignPhoto(in: store)
                    #expect(store.publishMediaTypeEvidenceRevision())
                    await bridge.setSDKTimelineItemsForTesting([
                        PhotoTimelineItem(
                            nodeUid: SDKNodeUid(volumeID: "vol1", nodeID: "p1"), captureTime: 11,
                            activeRevisionUid: SDKRevisionUid(volumeID: "vol1", nodeID: "p1", revisionID: "revision"))
                    ])
                    _ = try await bridge.loadTimelineSnapshot { _ in }
                    let next = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(next?.lastSuccessfulLoad?.sourcePath == .sdkCache)
                }
            }

            @Test func aLivePhotoKeepsItsSavedVideoInAnUpdate() async throws {
                let initial =
                    #"{"Code":1000,"Photos":["#
                    + #"{"LinkID":"p0","CaptureTime":10,"Tags":[3],"RelatedPhotos":[{"LinkID":"v0"}]},"#
                    + #"{"LinkID":"p1","CaptureTime":11,"Tags":[],"RelatedPhotos":[]}]}"#
                let video = #"{"LinkID":"v0","Type":2,"State":1,"MIMEType":"video/quicktime"}"#
                let details =
                    #"{"Code":1000,"Links":[{"Link":{"LinkID":"p0","ParentLinkID":"root","State":1,"Type":2},"#
                    + #""Photo":{"MainPhotoLinkID":null,"CaptureTime":99,"Tags":[3],"RelatedPhotosLinkIDs":["v0"]}}]}"#
                try await Self.run(details: .body(details), initialListing: initial, metadataLinks: video) {
                    bridge, _, governor in
                    let edited = #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"p0","Type":2,"State":1}}"#
                    let before = await Self.listings(governor)
                    let loaded = try await Fixture.loadWithNewPhotos(bridge, events: [edited], listing: ["p0", "p1"])
                    #expect(await Self.listings(governor) == before, "no listing was sent")
                    let live = try #require(loaded.first { $0.uid.nodeID == "p0" })
                    #expect(live.captureTime == Date(timeIntervalSince1970: 99) && live.isLivePhoto)
                    #expect(live.relatedVideoID == "v0", "the saved video holds")
                    #expect(await Self.videoTypeReads(governor) == 0, "the type of the video was not read again")
                }
            }

            @Test func aKindOfChangeThatNoCheckSawLists() async throws {
                try await Self.run(kinds: [.changed, .removed]) { bridge, store, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(Self.readsDetailsBeforeListing(since: mark), "the update was tried first")
                    #expect(
                        await Self.listings(governor) == before + 1, "a new photo was never part of an agreeing check")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "kindNotChecked")
                    // The check compares what the update planned: the links are not read twice.
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Fixture.detailsRequests(governor) == 1)
                    let state = Fixture.qualification(store)
                    #expect(state?.matchedKinds[Qualification.ChangeKind.added.rawValue] == 1)
                }
            }

            @Test func anUncertainChangeShowsOtherPhotosWithoutMovingTheCursor() async throws {
                let partial = #"{"Code":1000,"Links":[],"Partial":true}"#
                let child =
                    #"{"LinkID":"p5","State":1,"FileProperties":{"ActiveRevision":{"Photo":{"MainPhotoLinkID":"p0"}}}}"#
                for replies in [[partial], [#"{"Code":1000,"Links":[\#(child)]}"#, partial]] {
                    try await Self.run(librarySize: 0) { bridge, store, _ in
                        let before = store.validationToken()
                        StubURLProtocol.routeSequence(
                            "POST /drive/shares/share1/links/fetch_metadata", responses: replies.map { (200, $0) })
                        await #expect(throws: UploadError.internalFailure(.linkVisibilityIncomplete)) {
                            _ = try await Fixture.loadWithNewPhotos(bridge, listing: ["p0", "p1", "p2", "p3", "p4"])
                        }
                        #expect(store.validationToken() == before)
                    }
                }
                try await Self.run(librarySize: 0, metadataLinks: #"{"LinkID":"p5","State":99}"#) { bridge, store, _ in
                    let before = store.validationToken()
                    let shown = try await Fixture.loadWithNewPhotos(
                        bridge, count: 2, listing: ["p0", "p1", "p2", "p3", "p4", "p6"])
                    #expect(shown.contains { $0.uid.nodeID == "p6" })
                    #expect(store.validationToken() == before)
                    let complete = try await Fixture.loadWithNewPhotos(bridge, count: 2)
                    #expect(complete.contains { $0.uid.nodeID == "p5" })
                    #expect(store.validationToken()?.hasSuffix("event-2") == true)
                }
            }

            @Test func aSmallLibraryLists() async throws {
                // A listing of up to three pages costs no more requests than the update.
                try await Self.run(librarySize: 0) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "notCheaper")
                }
            }

            @Test func manyEventsList() async throws {
                try await Self.run { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge, count: 151)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                }
            }

            @Test func theLimitOfEventsIsStillUpdated() async throws {
                // 150 events name 150 links: one request of details holds them all.
                let ids = (5..<155).map { "p\($0)" }
                try await Self.run(details: .body(Fixture.details(ids: ids))) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    let loaded = try await Fixture.loadWithNewPhotos(bridge, count: 150)
                    #expect(loaded.count == 155)
                    #expect(Self.readsDetailsBeforeListing(since: mark))
                    #expect(await Self.listings(governor) == before, "no listing was sent")
                    #expect(await Fixture.detailsRequests(governor) == 1)
                }
            }

            @Test func aCheckThatStillRunsLetsTheLoadList() async throws {
                try await Self.run { bridge, _, governor in
                    // The check of the load before is still reading.
                    let release = AsyncTestSignal()
                    defer { release.fire() }
                    await bridge.holdEventDeltaCheckForTesting { await release.wait() }
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "checkRunning")
                }
            }

            /// The saved library was not built with the current rule for the videos of Live Photos, or it holds a photo of
            /// another volume.
            @Test(arguments: [false, true])
            func aLoadThatCannotPrepareTheUpdateSaysWhy(holdsForeignPhoto: Bool) async throws {
                try await Self.run { bridge, store, governor in
                    if holdsForeignPhoto {
                        try Self.saveForeignPhoto(in: store)
                    } else {
                        #expect(store.markRelatedVideosChosen(by: "another rule"))
                    }
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "notPrepared")
                }
            }

            @Test func anUpdateClearsTheReasonOfAnEarlierLoad() async throws {
                let both = Fixture.details(ids: ["p5", "p6"])
                try await Self.run(librarySize: 0, details: .body(both)) { bridge, _, governor in
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(
                        await bridge.librarySyncSupportSnapshot(now: Date())?.eventDeltaLastFallback == "notCheaper")
                    // The check of the first load ended, so it holds nothing back.
                    await bridge.waitForEventDeltaCheck()
                    await bridge.setEventDeltaLibrarySizeFloorForTesting(Cadence.minimumLibrarySize)
                    let before = await Self.listings(governor)
                    let loaded = try await Fixture.loadWithNewPhotos(
                        bridge, from: 2,
                        events: [
                            #"{"EventType":1,"ContextShareID":"share1","Link":{"LinkID":"p6","Type":2,"State":1}}"#
                        ],
                        listing: (0...6).map { "p\($0)" })
                    #expect(loaded.count == 7)
                    #expect(await Self.listings(governor) == before, "the second load updated")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.lastSuccessfulLoad?.sourcePath == .eventDelta)
                    #expect(support?.eventDeltaLastFallback == nil)
                }
            }

            @Test func aClockSetBackBehindTheLastUpdateLists() async throws {
                // The last update saw day 6; the clock now says day 3, so the age of the library proves nothing.
                let day = 24.0 * 3600
                try await Self.run(
                    clockAt: Self.origin.addingTimeInterval(3 * day), seenAt: Self.origin.addingTimeInterval(6 * day)
                ) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "listingDue")
                }
            }

            @Test func aCancelledReadEndsTheLoadWithoutAListing() async throws {
                try await Self.run { bridge, _, governor in
                    // A cancellation that comes as a transport error, not as a `CancellationError`.
                    StubURLProtocol.fail("POST /drive/photos/volumes/vol1/links")
                    let before = await Self.listings(governor)
                    await #expect(throws: CancellationError.self) {
                        _ = try await Fixture.loadWithNewPhotos(bridge)
                    }
                    #expect(await Self.listings(governor) == before, "no listing request started")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback != "readFailed")
                }
            }

            @Test func theTwentyFirstLoadInARowLists() async throws {
                try await Self.run(updates: 20) { bridge, store, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                    #expect(
                        Cadence(stored: store.eventDeltaCadence())?.updates == 0, "a listing starts the count again")
                    #expect(
                        Cadence(stored: store.eventDeltaCadence())?.listedAt == Self.origin.timeIntervalSince1970,
                        "the listing is dated by the clock of the app")
                }
            }

            @Test func aLibraryListedMoreThanSevenDaysAgoLists() async throws {
                let old = Self.origin.addingTimeInterval(-7 * 24 * 3600 - 60)
                try await Self.run(listedAt: old) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                }
            }

            @Test func aLibraryWithoutAKnownListingLists() async throws {
                try await Self.run(cadence: "unreadable") { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                }
            }

            @Test func aFailedDetailsReadListsAndTheLibraryIsTheSame() async throws {
                try await Self.run(details: .refused) { bridge, store, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    let loaded = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(Self.readsDetailsBeforeListing(since: mark), "the update was tried first")
                    #expect(loaded.count == 6)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(Cadence(stored: store.eventDeltaCadence())?.updates == 0)
                }
            }

            @Test func aReasonOfThePlannerListsAndIsReported() async throws {
                // The answer lacks the main photo field, so the role of the link is unknown.
                let unknown =
                    #"{"Code":1000,"Links":[{"Link":{"LinkID":"p5","ParentLinkID":"root","State":1,"Type":2},"#
                    + #""Photo":{"CaptureTime":15,"Tags":[],"RelatedPhotosLinkIDs":[]}}]}"#
                try await Self.run(details: .body(unknown)) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(Self.readsDetailsBeforeListing(since: mark), "the update was tried first")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == TimelineEventDelta.Fallback.roleUnknown.rawValue)
                    // The same events give the same reason, so no check reads the links again.
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Fixture.detailsRequests(governor) == 1)
                }
            }

            @Test func aCountThatCannotBeWrittenListsInsteadOfUpdating() async throws {
                try await Self.run { bridge, store, governor in
                    await bridge.failEventDeltaCadenceWrites()
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    let loaded = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(Self.readsDetailsBeforeListing(since: mark), "the update was tried first")
                    #expect(loaded.count == 6)
                    #expect(await Self.listings(governor) == before + 1)
                    // The listing started the count again.
                    #expect(Cadence(stored: store.eventDeltaCadence())?.updates == 0)
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "countNotSaved")
                    await bridge.waitForEventDeltaCheck()
                    #expect(await Fixture.detailsRequests(governor) == 1, "the check reads nothing again")
                    let state = Fixture.qualification(store)
                    #expect(state?.matches == Qualification.requiredMatches + 1, "the check compared the plan")
                }
            }

            @Test func aRemovedPhotoStaysOutOfTheNextUpdateAndOfALateListing() async throws {
                try await Self.run { bridge, store, governor in
                    let before = await Self.listings(governor)
                    let trashed =
                        #"{"EventType":3,"ContextShareID":"share1","Link":{"LinkID":"p0","Type":2,"State":2}}"#
                    let loaded = try await Fixture.loadWithNewPhotos(bridge, events: [trashed])
                    #expect(loaded.map(\.uid.nodeID).sorted() == ["p1", "p2", "p3", "p4"])
                    #expect(await Self.listings(governor) == before, "the removal needed no listing")
                    let updated = try await Fixture.loadWithNewPhotos(bridge, from: 2)
                    #expect(updated.map(\.uid.nodeID).sorted() == ["p1", "p2", "p3", "p4", "p5"])
                    #expect(await Self.listings(governor) == before, "the wait of the removed photo needs no listing")
                    // An unknown event kind lists the whole library, and this listing still returns the removed photo.
                    let unknown =
                        #"{"EventType":99,"ContextShareID":"share1","Link":{"LinkID":"p5","Type":2,"State":1}}"#
                    let listed = try await Fixture.loadWithNewPhotos(
                        bridge, from: 3, events: [unknown], listing: (0..<6).map { "p\($0)" })
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(listed.map(\.uid.nodeID).sorted() == ["p1", "p2", "p3", "p4", "p5"])
                    #expect(Set(try store.load().map(\.uid.nodeID)) == ["p1", "p2", "p3", "p4", "p5"])
                }
            }

            @Test func anSDKCacheLoadKeepsTheRelatedFilesFromTheFullListing() async throws {
                let initial =
                    #"{"Code":1000,"Photos":[{"LinkID":"p1","CaptureTime":11,"Tags":[],"RelatedPhotos":[{"LinkID":"r1"}]}]}"#
                try await Self.run(initialListing: initial) { bridge, _, _ in
                    let photo = PhotoItem(
                        uid: PhotoUID(volumeID: "vol1", nodeID: "p1"), captureTime: Date(timeIntervalSince1970: 11),
                        mediaType: "image/jpeg")
                    func metadataReads() -> Int {
                        StubURLProtocol.requests().filter {
                            $0.method == "POST" && $0.path == "/drive/shares/share1/links/fetch_metadata"
                        }.count
                    }
                    let before = metadataReads()
                    _ = try? await bridge.editedOriginal(of: photo)
                    let afterFullListing = metadataReads()
                    try #require(afterFullListing == before + 1)
                    await bridge.setSDKTimelineItemsForTesting([
                        PhotoTimelineItem(
                            nodeUid: SDKNodeUid(volumeID: "vol1", nodeID: "p1"), captureTime: 11,
                            activeRevisionUid: SDKRevisionUid(volumeID: "vol1", nodeID: "p1", revisionID: "revision"))
                    ])
                    StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody([]))
                    _ = try await bridge.loadTimelineSnapshot { _ in }
                    let support = await bridge.librarySyncSupportSnapshot(now: Self.origin)
                    try #require(support?.lastSuccessfulLoad?.sourcePath == .sdkCache)
                    _ = try? await bridge.editedOriginal(of: photo)
                    #expect(metadataReads() == afterFullListing + 1)
                }
            }

            @Test func anUpdateForgetsWhatTheLastListingSaidAboutRelatedFiles() async throws {
                let details =
                    #"{"Code":1000,"Links":["#
                    + #"{"Link":{"LinkID":"p1","ParentLinkID":"root","State":1,"Type":2},"#
                    + #""Photo":{"MainPhotoLinkID":null,"CaptureTime":11,"Tags":[],"RelatedPhotosLinkIDs":["r1"]}},"#
                    + #"{"Link":{"LinkID":"r1","ParentLinkID":"root","State":1,"Type":2},"#
                    + #""Photo":{"MainPhotoLinkID":"p1","CaptureTime":11,"Tags":[],"RelatedPhotosLinkIDs":[]}}]}"#
                try await Self.run(details: .body(details)) { bridge, _, governor in
                    let photo = PhotoItem(
                        uid: PhotoUID(volumeID: "vol1", nodeID: "p1"), captureTime: Date(timeIntervalSince1970: 11),
                        mediaType: "image/jpeg")
                    // After the listing, the bridge knows that p1 has no related file, and keeps that answer.
                    #expect(try await bridge.editedOriginal(of: photo) == nil)
                    let created =
                        #"{"EventType":1,"ContextShareID":"share1","Link":{"LinkID":"r1","Type":2,"State":1}}"#
                    let loaded = try await Fixture.loadWithNewPhotos(
                        bridge, events: [created], listing: (0..<5).map { "p\($0)" })
                    #expect(loaded.count == 5)
                    let asked = await Self.editedOriginalReads(governor)
                    _ = try? await bridge.editedOriginal(of: photo)
                    #expect(await Self.editedOriginalReads(governor) == asked + 1, "the new related file is asked for")
                }
            }

            // MARK: Fixture

            enum Details {
                case agrees
                case refused
                case body(String)
            }

            /// The time of the tests: a fixed value that no real clock has reached.
            static let origin = Date(timeIntervalSince1970: 2_000_000_000)

            private static func loadHoldingFinalProbe(
                _ bridge: DriveSDKBridge, events: [String]? = nil,
                whileHeld: () async throws -> Void
            ) async throws -> [PhotoItem] {
                HeldRequestGate.reset()
                HeldRequestGate.hold { $0.url?.path == "/drive/v2/volumes/vol1/events/event-2" }
                let finished = AsyncTestSignal()
                let load = Task {
                    defer { finished.fire() }
                    return try await Fixture.loadWithNewPhotos(bridge, events: events)
                }
                defer {
                    load.cancel()
                    HeldRequestGate.reset()
                }
                try #require(await HeldRequestGate.waitForHoldSignal(until: finished))
                try await whileHeld()
                HeldRequestGate.release(
                    body: #"{"Code":1000,"EventID":"event-2","More":false,"Refresh":false,"Events":[]}"#)
                HeldRequestGate.reset()
                return try await load.value
            }

            /// A library at `p0` to `p4` that was listed in full once, with the state of the checks and of the count of
            /// updates set as given. The default is an account whose checks agreed for every kind of change.
            static func run(
                matches: Int = Qualification.requiredMatches, mismatch: Bool = false,
                kinds: Set<Qualification.ChangeKind> = allKinds, updates: Int = 0, listedAt: Date = origin,
                clockAt: Date = origin, librarySize: Int = Cadence.minimumLibrarySize, seenAt: Date? = nil,
                cadence: String? = nil, details: Details = .agrees, storedState: Bool = true,
                initialListing: String? = nil, metadataLinks: String = "",
                protocols: [AnyClass] = [StubURLProtocol.self],
                _ body: @escaping (DriveSDKBridge, TimelineMetadataStore, ProtonRequestGovernor) async throws -> Void
            ) async throws {
                let route: String?
                switch details {
                case .agrees: route = Fixture.details(captureTime: 15)
                case .refused: route = nil
                case .body(let json): route = json
                }
                try await Fixture.run(
                    details: route, initialListing: initialListing, metadataLinks: metadataLinks, protocols: protocols
                ) {
                    bridge, store, governor in
                    var state = Qualification(appVersion: DriveSDKBridge.eventDeltaAppVersion)
                    for _ in 0..<matches { state.recordMatch(kinds: kinds, hadEvents: true) }
                    if mismatch { state.recordMismatch(kinds: []) }
                    if storedState { #expect(store.setEventDeltaQualification(state.stored ?? "")) }
                    // The clock is a value, and the library counts as large unless a test says otherwise.
                    await bridge.setClockForTesting { clockAt }
                    await bridge.setEventDeltaLibrarySizeFloorForTesting(librarySize)
                    var count = Cadence(listedAt: listedAt)
                    for _ in 0..<updates { count = count.afterUpdate(now: listedAt) }
                    if let seenAt { count = count.afterUpdate(now: seenAt) }
                    #expect(store.setEventDeltaCadence(cadence ?? count.stored ?? ""))
                    try await body(bridge, store, governor)
                }
            }

            /// Replaces the saved `p2` with a photo that has the same link ID in another volume.
            private static func saveForeignPhoto(in store: TimelineMetadataStore) throws {
                let saved = try store.load()
                let foreign = PhotoItem(
                    uid: PhotoUID(volumeID: "vol2", nodeID: "p2"), captureTime: .distantPast, mediaType: "image/jpeg")
                let items = saved.filter { $0.uid.nodeID != "p2" } + [foreign]
                #expect(store.save(items, validationToken: store.validationToken()).succeeded)
                #expect(store.markRelatedVideosChosen(by: LivePhotoMotionLinks.rule))
            }

            /// Whether the requests since `mark` read link details before any listing: a load that tries the update does, a
            /// load that lists only reads them after its listing, for its check.
            static func readsDetailsBeforeListing(since mark: Int) -> Bool {
                let sent = StubURLProtocol.requests().dropFirst(mark)
                let details = sent.firstIndex {
                    $0.method == "POST" && $0.path.hasPrefix("/drive/photos/volumes/vol1/links")
                }
                let listing = sent.firstIndex { $0.method == "GET" && $0.path.hasPrefix("/drive/volumes/vol1/photos") }
                guard let details else { return false }
                return listing.map { details < $0 } ?? true
            }

            /// The reads of the types of related files that the update sent.
            static func videoTypeReads(_ governor: ProtonRequestGovernor) async -> Int {
                await governor.requestSupportSnapshot().counts
                    .filter { $0.cause == "timeline.delta" && $0.endpoint == "/drive/shares/{id}/links/fetch_metadata" }
                    .reduce(0) { $0 + $1.count }
            }

            /// The reads of the related files of a photo for its original.
            static func editedOriginalReads(_ governor: ProtonRequestGovernor) async -> Int {
                await governor.requestSupportSnapshot().counts
                    .filter { $0.cause == "viewer.original" && $0.endpoint == "/drive/photos/volumes/{id}/links" }
                    .reduce(0) { $0 + $1.count }
            }

            /// The listing requests of the library load.
            static func listings(_ governor: ProtonRequestGovernor) async -> Int {
                await governor.requestSupportSnapshot().counts
                    .filter { $0.cause == "timeline.full" && $0.endpoint == "/drive/volumes/{id}/photos" }
                    .reduce(0) { $0 + $1.count }
            }
        }
    }
#endif
