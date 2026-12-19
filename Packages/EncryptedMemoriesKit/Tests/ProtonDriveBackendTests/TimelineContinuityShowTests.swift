import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

#if DEBUG
    /// A library load after the event history behind the saved cursor was lost, over stubbed Proton routes. The saved
    /// library holds `p0` to `p4` at `event-1`. The history is lost, the feed is at `event-5`, and the listing shows
    /// `p0` to `p5`. The quiet window runs on a clock that the test moves.
    extension DriveSessionStubSuite {
        @Suite struct TimelineContinuityShowTests {
            final class QuietClock: @unchecked Sendable {
                private let lock = NSLock()
                // test-rule-exception: an instant of the coordinator clock needs one reading; only offsets follow
                private let origin = ContinuousClock.now
                private var seconds = 0
                func advance(to seconds: Int) { lock.withLock { self.seconds = seconds } }
                // test-rule-exception: adds an offset to the instant that the test chose; no real time passes
                var now: ContinuousClock.Instant { lock.withLock { origin.advanced(by: .seconds(seconds)) } }
            }

            @Test func theFirstListingIsShownAtOnceAndNothingIsSaved() async throws {
                try await Self.run { bridge, store, clock in
                    let shown = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(shown) == Self.library(6), "the listing is shown at once")
                    #expect(shown.listingStartedAt == nil, "an unproven listing proves no absence")
                    // Nothing was written, and the monitor is not told that the library is current.
                    #expect(Self.saved(store) == Self.library(5))
                    #expect(store.validationToken() == Self.savedToken)
                    #expect(shown.validationToken?.contains("event-") == false)
                    #expect(shown.monitorBaseline(afterPublishing: true).contains("event-") == false)
                    #expect(!shown.isProven, "the library admits it like the saved library")
                    // A reader of the report can tell this load from one that saved its library.
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.lastFailedLoad?.errorKind == .continuityPending)
                    #expect(support?.lastSuccessfulLoad?.sourcePath != .continuity)
                    _ = clock
                }
            }

            @Test func theListingsAtTwelveAndThirtySecondsAreShownAndOnlyTheThirdIsSaved() async throws {
                try await Self.run { bridge, store, clock in
                    let first = try await bridge.loadTimelineSnapshot { _ in }
                    let listings = Self.listingRequests()

                    clock.advance(to: 5)
                    await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                    }
                    #expect(Self.listingRequests() == listings, "an early retry lists nothing")

                    clock.advance(to: 12)
                    let second = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(second) == Self.library(6))
                    #expect(
                        second.sections.flatMap(\.items) == first.sections.flatMap(\.items),
                        "the grid does not change between the listings")
                    #expect(second.listingStartedAt == nil && !second.isProven)
                    #expect(Self.saved(store) == Self.library(5), "two listings are not a proof")
                    #expect(store.validationToken() == Self.savedToken)

                    clock.advance(to: 29)
                    await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                    }

                    clock.advance(to: 30)
                    let third = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(third) == Self.library(6))
                    #expect(
                        third.sections.flatMap(\.items) == first.sections.flatMap(\.items),
                        "the proven listing shows what the first one showed")
                    #expect(third.listingStartedAt != nil && third.isProven, "the proven listing is a complete listing")
                    let support = await bridge.librarySyncSupportSnapshot(now: Date())
                    #expect(support?.lastSuccessfulLoad?.sourcePath == .continuity)
                    #expect(Self.saved(store) == Self.library(6))
                    #expect(
                        store.validationToken()
                            == TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-5"))
                    #expect(third.validationToken?.hasPrefix("event-5") == true)
                }
            }

            @Test func aListingThatDiffersIsShownAndStartsTheWindowAgain() async throws {
                try await Self.run { bridge, store, clock in
                    _ = try await bridge.loadTimelineSnapshot { _ in }
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(Self.ids(7)))
                    clock.advance(to: 12)
                    let changed = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(changed) == Self.library(7), "the corrected library is shown")
                    #expect(Self.saved(store) == Self.library(5))

                    clock.advance(to: 30)
                    let again = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(again) == Self.library(7))
                    #expect(
                        Self.saved(store) == Self.library(5), "30 seconds after the first listing no longer prove it")

                    clock.advance(to: 42)
                    _ = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.saved(store) == Self.library(7), "30 seconds after the changed listing prove it")
                }
            }

            @Test func aCursorThatMovedDuringTheListingShowsNothing() async throws {
                try await Self.run { bridge, store, _ in
                    StubURLProtocol.routeSequence(
                        "GET /drive/v2/volumes/vol1/events/event-5",
                        responses: [
                            (200, #"{"Code":1000,"EventID":"event-6","More":false,"Refresh":false,"Events":[]}"#)
                        ])
                    await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                    }
                    #expect(Self.saved(store) == Self.library(5))
                }
            }

            @Test func anUnprovenListingDoesNotEndTheWaitForATrashedPhoto() async throws {
                try await Self.run { bridge, _, clock in
                    let trashed = PhotoUID(volumeID: "vol1", nodeID: "p4")
                    StubURLProtocol.route(
                        "POST /drive/v2/volumes/vol1/trash_multiple",
                        json: #"{"Code":1001,"Responses":[{"LinkID":"p4","Response":{"Code":1000}}]}"#)
                    try await bridge.trash([trashed])
                    #expect(await Self.waits(bridge) == 1)
                    // The listing no longer returns the photo, which would end the wait if the listing were proven.
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos",
                        json: StubbedLibrary.listingBody(["p0", "p1", "p2", "p3", "p5"]))
                    _ = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(await Self.waits(bridge) == 1, "an unproven listing ends no wait")
                    clock.advance(to: 12)
                    _ = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(await Self.waits(bridge) == 1)
                    clock.advance(to: 30)
                    _ = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(await Self.waits(bridge) == 0, "the proven listing ends it")
                }
            }

            static func waits(_ bridge: DriveSDKBridge) async -> Int? {
                await bridge.librarySyncSupportSnapshot(now: Date())?.photosTrashedHereAwaitingLibrary
            }

            // MARK: Fixture

            static let savedToken = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-1")

            static func ids(_ count: Int) -> [String] { (0..<count).map { "p\($0)" } }

            static func library(_ count: Int) -> Set<String> { Set(ids(count)) }

            static func ids(_ snapshot: TimelineLoadSnapshot) -> Set<String> {
                Set(snapshot.sections.flatMap(\.items).map(\.uid.nodeID))
            }

            static func saved(_ store: TimelineMetadataStore) -> Set<String> {
                Set(((try? store.load()) ?? []).map(\.uid.nodeID))
            }

            static func listingRequests() -> Int {
                StubURLProtocol.requests().filter {
                    $0.method == "GET" && $0.path.hasPrefix("/drive/volumes/vol1/photos")
                }
                .count
            }

            static func run(
                _ body: (DriveSDKBridge, TimelineMetadataStore, QuietClock) async throws -> Void
            ) async throws {
                StubURLProtocol.reset()
                try await StubbedLibrary.withStore { directory, store in
                    StubbedLibrary.routeShare()
                    StubbedLibrary.routeEvents(from: 0)
                    StubURLProtocol.route("GET /drive/volumes/vol1/trash", json: #"{"Code":1000,"Trash":[]}"#)
                    StubURLProtocol.route("GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(ids(5)))
                    let (bridge, _) = try await StubbedLibrary.makeBridge(
                        directory: directory, store: store, uid: "continuity-show", protocols: [StubURLProtocol.self])
                    let clock = QuietClock()
                    await bridge.setContinuityClockForTesting { clock.now }
                    do {
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                        #expect(saved(store) == library(5))
                        #expect(store.validationToken() == savedToken)
                        // The event history behind `event-1` is lost; the feed is at `event-5`.
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/events/latest", json: #"{"Code":1000,"EventID":"event-5"}"#)
                        StubURLProtocol.route(
                            "GET /drive/v2/volumes/vol1/events/event-1",
                            json: #"{"Code":1000,"EventID":"event-5","More":false,"Refresh":true,"Events":[]}"#)
                        StubURLProtocol.route(
                            "GET /drive/v2/volumes/vol1/events/event-5",
                            json: #"{"Code":1000,"EventID":"event-5","More":false,"Refresh":false,"Events":[]}"#)
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(ids(6)))
                        try await body(bridge, store, clock)
                    } catch {
                        await bridge.shutdown()
                        throw error
                    }
                    await bridge.shutdown()
                }
            }
        }
    }
#endif
