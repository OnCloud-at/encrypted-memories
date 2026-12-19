import Foundation
import PhotosCore
import Testing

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
                    _ = try await Fixture.loadWithNewPhotos(bridge, count: Cadence.maximumEvents + 1)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                }
            }

            @Test func theLimitOfEventsIsStillUpdated() async throws {
                // 150 events name 150 links: one request of details holds them all.
                let ids = (5..<(5 + Cadence.maximumEvents)).map { "p\($0)" }
                try await Self.run(details: .body(Fixture.details(ids: ids))) { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    let loaded = try await Fixture.loadWithNewPhotos(bridge, count: Cadence.maximumEvents)
                    #expect(loaded.count == 5 + Cadence.maximumEvents)
                    #expect(Self.readsDetailsBeforeListing(since: mark))
                    #expect(await Self.listings(governor) == before, "no listing was sent")
                    #expect(await Fixture.detailsRequests(governor) == 1)
                }
            }

            @Test func aCheckThatStillRunsLetsTheLoadList() async throws {
                try await Self.run { bridge, _, governor in
                    // The check of the load before is still reading.
                    await bridge.holdEventDeltaCheckForTesting()
                    let before = await Self.listings(governor)
                    let mark = StubURLProtocol.requests().count
                    _ = try await Fixture.loadWithNewPhotos(bridge)
                    #expect(await Self.listings(governor) == before + 1)
                    #expect(!Self.readsDetailsBeforeListing(since: mark), "the update was not even tried")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.eventDeltaLastFallback == "checkRunning")
                }
            }

            @Test func aLoadThatCannotPrepareTheUpdateSaysWhy() async throws {
                try await Self.run { bridge, store, governor in
                    // The saved library was not built with the current rule for the videos of Live Photos.
                    #expect(store.markRelatedVideosChosen(by: "another rule"))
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
                try await Self.run(updates: Cadence.maximumUpdates) { bridge, store, governor in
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
                let old = Self.origin.addingTimeInterval(-Cadence.maximumAge - 60)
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

            @Test func aRemovalIsUpdatedAndTheNextLoadListsWhileItsWaitLasts() async throws {
                try await Self.run { bridge, _, governor in
                    let before = await Self.listings(governor)
                    let trashed =
                        #"{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"p0","Type":2,"State":2}}"#
                    let loaded = try await Fixture.loadWithNewPhotos(
                        bridge, events: [trashed], listing: ["p1", "p2", "p3", "p4"])
                    #expect(loaded.map(\.uid.nodeID).sorted() == ["p1", "p2", "p3", "p4"])
                    #expect(await Self.listings(governor) == before, "the removal needed no listing")
                    // The photo that left may still show in a listing for a while: the wait is kept, so the next load lists.
                    _ = try await Fixture.loadWithNewPhotos(bridge, from: 2)
                    #expect(await Self.listings(governor) == before + 1)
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
