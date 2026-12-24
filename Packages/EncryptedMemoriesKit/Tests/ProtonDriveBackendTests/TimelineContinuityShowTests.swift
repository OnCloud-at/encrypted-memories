import Foundation
import PhotosCore
import SQLite3
import SQLiteTestSupport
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

            @Test func aRenameBeforeTheFinalProbeResetInvalidatesTheNameAcrossRelaunch() async throws {
                try await StubbedLibrary.withStore { namesDirectory, _ in
                    let names = try #require(
                        PhotoNameStore(directory: namesDirectory, accountUID: "names", keyPassword: ""))
                    let uid = PhotoUID(volumeID: "vol1", nodeID: "p1")
                    try await Self.run(
                        photoNames: names,
                        afterShutdown: { directory in
                            StubbedLibrary.routeEvents(from: 2)
                            StubURLProtocol.route(
                                "GET /drive/volumes/vol1/events/event-1",
                                json: #"{"Code":1000,"EventID":"event-3","More":0,"Refresh":1,"Events":[]}"#)
                            StubURLProtocol.route(
                                "GET /drive/v2/volumes/vol1/events/event-1",
                                json: #"{"Code":1000,"EventID":"event-3","More":false,"Refresh":true,"Events":[]}"#)
                            let reopenedNames = try #require(
                                PhotoNameStore(directory: namesDirectory, accountUID: "names", keyPassword: ""))
                            let store = try #require(
                                TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
                            let (bridge, _) = try await StubbedLibrary.makeBridge(
                                directory: directory, store: store, uid: "continuity-show",
                                protocols: [StubURLProtocol.self],
                                photoNames: reopenedNames)
                            let mark = StubURLProtocol.requests().count
                            let clock = QuietClock()
                            await bridge.setContinuityClockForTesting { clock.now }
                            let shown: TimelineLoadSnapshot
                            do {
                                shown = try await bridge.loadTimelineSnapshot { _ in }
                            } catch {
                                await bridge.shutdown()
                                throw error
                            }
                            let namesAfterRestart = reopenedNames.recordedNodeIDs(volumeID: "vol1")
                            await bridge.shutdown()
                            #expect(!shown.isProven)
                            #expect(namesAfterRestart?.contains(uid.nodeID) == false)
                            #expect(
                                !StubURLProtocol.requests().dropFirst(mark).contains {
                                    $0.path == "/drive/volumes/vol1/events/event-1"
                                })
                        },
                        { bridge, _, _ in
                            try #require(names.record([uid: "old-name"]) == .written)
                            StubbedLibrary.routeEvents(from: 1)
                            StubURLProtocol.route(
                                "GET /drive/volumes/vol1/events/event-1",
                                json:
                                    #"{"Code":1000,"EventID":"event-2","More":0,"Refresh":0,"Events":[{"EventType":2,"ContextShareID":"share1","Link":{"LinkID":"p1","Type":2,"State":1}}]}"#
                            )
                            StubURLProtocol.route(
                                "GET /drive/v2/volumes/vol1/events/event-2",
                                json: #"{"Code":1000,"EventID":"event-3","More":false,"Refresh":true,"Events":[]}"#)
                            await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                                _ = try await bridge.loadTimelineSnapshot { _ in }
                            }
                        })
                }
            }

            @Test func anUnreadableSavedCursorCannotAuthorizeAListing() async throws {
                try await Self.run { bridge, store, _ in
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(["p0"]))
                    let fault = try #require(
                        SQLiteStatementFaults(onStore: store, failures: 1) {
                            $0.contains("SELECT value FROM store_meta WHERE key = 'timeline.validationToken'")
                        })
                    defer { fault.stop() }
                    let mark = Self.listingRequests()
                    await #expect(throws: TimelineMetadataReadError.self) {
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                    }
                    #expect(fault.firedCount == 1)
                    #expect(Self.listingRequests() == mark)
                    #expect(Self.saved(store) == Self.library(5))
                    #expect(store.validationToken() == Self.savedToken)
                }
            }

            @Test func aFailedRecoveryMarkerWriteStillRequiresProofAfterReopening() async throws {
                try await Self.run(
                    afterShutdown: { directory in
                        StubbedLibrary.routeEvents(from: 1)
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(["p0"]))
                        let store = try #require(
                            TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
                        let (bridge, _) = try await StubbedLibrary.makeBridge(
                            directory: directory, store: store, uid: "continuity-show",
                            protocols: [StubURLProtocol.self])
                        let clock = QuietClock()
                        await bridge.setContinuityClockForTesting { clock.now }
                        do {
                            let shown = try await bridge.loadTimelineSnapshot { _ in }
                            #expect(!shown.isProven)
                            #expect(Self.saved(store) == Self.library(5))
                            clock.advance(to: 12)
                            let second = try await bridge.loadTimelineSnapshot { _ in }
                            #expect(!second.isProven)
                            clock.advance(to: 30)
                            let proven = try await bridge.loadTimelineSnapshot { _ in }
                            #expect(proven.isProven)
                            #expect(Self.saved(store) == Self.library(1))
                            #expect(store.continuityRecoveryState() == .absent)
                        } catch {
                            await bridge.shutdown()
                            throw error
                        }
                        await bridge.shutdown()
                    },
                    { bridge, store, _ in
                        let fault = try #require(
                            SQLiteStatementFaults(onStore: store) {
                                $0.contains("INSERT INTO store_meta") && $0.contains("'timeline.continuityPending'")
                            })
                        defer { fault.stop() }
                        _ = try? await bridge.loadTimelineSnapshot { _ in }
                        #expect(fault.firedCount == 1)
                        #expect(Self.saved(store) == Self.library(5))
                    })
            }

            @Test func aCancelledSDKProbeKeepsAnObservedReset() async throws {
                try await Self.run { bridge, store, _ in
                    let reached = AsyncTestSignal()
                    let release = AsyncTestSignal()
                    let finished = AsyncTestSignal()
                    await bridge.afterSDKEventEnumeration {
                        reached.fire()
                        await release.wait()
                    }
                    let probe = Task {
                        defer { finished.fire() }
                        return try await bridge.libraryChangeToken()
                    }
                    defer {
                        probe.cancel()
                        release.fire()
                    }
                    try #require(await reached.wait(until: finished))
                    probe.cancel()
                    release.fire()
                    await #expect(throws: CancellationError.self) { _ = try await probe.value }
                    #expect(store.continuityRecoveryState() == .stored("1"))
                    #expect(store.validationToken() == Self.savedToken)
                }
            }

            @Test func anInterruptedProbeRequiresProofWhenBothRecoveryWritesFail() async throws {
                try await Self.run(
                    afterShutdown: { directory in
                        StubbedLibrary.routeEvents(from: 1)
                        let store = try #require(
                            TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
                        let (bridge, _) = try await StubbedLibrary.makeBridge(
                            directory: directory, store: store, uid: "continuity-show",
                            protocols: [StubURLProtocol.self])
                        let repository: any PhotosRepository = bridge
                        let cached = await repository.cachedTimelineSnapshot()
                        #expect(cached?.validationToken == nil)
                        #expect(cached?.sections.flatMap(\.items).count == 5)
                        await bridge.shutdown()
                    },
                    { bridge, store, _ in
                        let fallback = try #require(
                            Mirror(reflecting: store).children.first {
                                $0.label == "continuityRecoveryFallbackURL"
                            }?.value as? URL)
                        let fault = try #require(
                            SQLiteStatementFaults(onStore: store) {
                                guard $0.contains("INSERT INTO store_meta"), $0.contains("'timeline.continuityPending'")
                                else { return false }
                                // The fallback path becomes unwritable after the bridge checks for a marker.
                                try? FileManager.default.createDirectory(
                                    at: fallback, withIntermediateDirectories: false)
                                return true
                            })
                        defer { fault.stop() }
                        let listings = Self.listingRequests()
                        await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                            _ = try await bridge.loadTimelineSnapshot { _ in }
                        }
                        #expect(fault.firedCount > 0)
                        #expect(Self.listingRequests() == listings)
                        try FileManager.default.removeItem(at: fallback)
                        #expect(store.continuityRecoveryState() == .absent)
                        #expect(store.validationToken() == Self.savedToken)
                    })
            }

            @Test func unprovenListingsKeepRestoredPhotosProtected() async throws {
                try await Self.run { bridge, _, clock in
                    let uid = PhotoUID(volumeID: "vol1", nodeID: "p5")
                    let sources = LibrarySourceCoordinator(
                        remote: ControlledLibrarySourceBackend(), thumbnailLoader: bridge, inventoryStore: nil,
                        didAdmitPrimaryInventory: { items in await bridge.authoritativeLibraryAdmitted(items) })
                    await sources.prepare()
                    bridge.setIdentitiesOutsideInventoryObserver { [weak sources] uids, sequence, isComplete in
                        await sources?.setIdentitiesOutsideInventory(uids, sequence: sequence, isComplete: isComplete)
                    }
                    StubURLProtocol.route(
                        "PUT /drive/v2/volumes/vol1/trash/restore_multiple",
                        json: #"{"Code":1001,"Responses":[{"LinkID":"p5","Response":{"Code":1000}}]}"#)
                    _ = try await bridge.timeline(filter: .trash)
                    try await bridge.restore([uid])
                    let before = await bridge.recentlyDeletedReport()
                    try #require(before.isComplete && before.uids.contains(uid))
                    let first = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!first.isProven && Self.ids(first).contains(uid.nodeID))
                    let items = first.sections.flatMap(\.items)
                    #expect(
                        await sources.replacePrimaryInventory(items.filter { $0.uid != uid }, authority: .authoritative)
                            == .accepted)
                    #expect(await sources.refresh() == .complete)
                    #expect(await sources.replacePrimaryInventory(items, authority: .cached) == .superseded)
                    clock.advance(to: 12)
                    let second = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!second.isProven && Self.ids(second).contains(uid.nodeID))
                    #expect(await bridge.recentlyDeletedReport().uids.contains(uid))
                    let held = await sources.snapshot().thumbnailRetentionScope
                    #expect(held.isAuthoritative && held.authorizationOnlyUIDs.contains(uid))

                    clock.advance(to: 30)
                    let third = try await bridge.loadTimelineSnapshot { _ in }
                    try #require(third.isProven)
                    #expect(await bridge.recentlyDeletedReport().uids.contains(uid))
                    #expect(
                        await sources.replacePrimaryInventory(
                            third.sections.flatMap(\.items), authority: .authoritative)
                            == .accepted)
                    #expect(!(await bridge.recentlyDeletedReport().uids.contains(uid)))
                    let admitted = await sources.snapshot().thumbnailRetentionScope
                    #expect(admitted.isAuthoritative && admitted.uids.contains(uid))
                    #expect(!admitted.authorizationOnlyUIDs.contains(uid))
                    await sources.shutdown()
                }
            }

            @Test(arguments: [false, true], [false, true])
            func anUnreadableLocalRevisionCannotAuthorizeAListing(order: Bool, finalRead: Bool) async throws {
                try await StubbedLibrary.withStore { directory, _ in
                    let orderStore = try #require(
                        TimelineOrderMetadataStore(url: directory.appendingPathComponent("order.sqlite")))
                    try await Self.run(orderStore: orderStore) { bridge, store, _ in
                        var reads = 0
                        let fault = try #require(
                            SQLiteStatementFaults(onStore: order ? orderStore as Any : store as Any, failures: 1) {
                                sql in
                                let matches =
                                    order
                                    ? sql.contains("SELECT value FROM order_revision")
                                    : sql.contains(
                                        "SELECT value FROM store_meta WHERE key = 'mediaTypeEvidence.revision'")
                                guard matches else { return false }
                                reads += 1
                                // Order enrichment also reads its revision once between the two commit fences.
                                return reads == (finalRead ? (order ? 3 : 2) : 1)
                            })
                        defer { fault.stop() }
                        await #expect(throws: TimelineMetadataReadError.self) {
                            _ = try await bridge.loadTimelineSnapshot { _ in }
                        }
                        #expect(fault.firedCount > 0)
                        #expect(Self.saved(store) == Self.library(5))
                    }
                }
            }

            @Test func aWarmReadDuringRecoveryDoesNotRebuildTheOrderCache() async throws {
                try await Self.run(
                    afterShutdown: { directory in
                        let store = try #require(
                            TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
                        let orderStore = try #require(
                            TimelineOrderMetadataStore(url: directory.appendingPathComponent("order.sqlite")))
                        let (bridge, _) = try await StubbedLibrary.makeBridge(
                            directory: directory, store: store, uid: "continuity-show",
                            protocols: [StubURLProtocol.self],
                            orderStore: orderStore)
                        do {
                            let revision = orderStore.rebuildRevision
                            let fault = try #require(
                                SQLiteStatementFaults(onStore: orderStore, failures: 1) {
                                    $0.contains("SELECT vol,node,t,exact,identity FROM photo_order")
                                })
                            defer { if orderStore.rebuildRevision == revision { fault.stop() } }
                            let repository: any PhotosRepository = bridge
                            let cached = try #require(await repository.cachedTimelineSnapshot())
                            #expect(cached.validationToken == nil)
                            #expect(fault.firedCount == 1)
                            #expect(orderStore.rebuildRevision == revision)
                        } catch {
                            await bridge.shutdown()
                            throw error
                        }
                        await bridge.shutdown()
                    },
                    { _, store, _ in
                        #expect(store.markContinuityRecoveryPending())
                    })
            }

            @Test func anUnreadableOrderRevisionDuringEnrichmentCannotAuthorizeAListing() async throws {
                try await StubbedLibrary.withStore { directory, _ in
                    let orderStore = try #require(
                        TimelineOrderMetadataStore(url: directory.appendingPathComponent("order.sqlite")))
                    try await Self.run(orderStore: orderStore) { bridge, store, _ in
                        StubbedLibrary.routeEvents(from: 1)
                        var reads = 0
                        let fault = try #require(
                            SQLiteStatementFaults(onStore: orderStore, failures: 1) {
                                guard $0.contains("SELECT value FROM order_revision") else { return false }
                                reads += 1
                                return reads == 2
                            })
                        defer { fault.stop() }
                        await #expect(throws: TimelineMetadataReadError.self) {
                            _ = try await bridge.loadTimelineSnapshot { _ in }
                        }
                        #expect(fault.firedCount == 1)
                        #expect(store.validationToken() == Self.savedToken)
                    }
                }
            }

            @Test func anUnavailableLibraryStoreCannotAuthorizeAListing() async throws {
                try await Self.run(
                    afterShutdown: { directory in
                        StubbedLibrary.routeEvents(from: 1)
                        let (bridge, _) = try await StubbedLibrary.makeBridge(
                            directory: directory, store: nil, uid: "continuity-show", protocols: [StubURLProtocol.self])
                        do {
                            let shown = try await bridge.loadTimelineSnapshot { _ in }
                            #expect(!shown.isProven)
                            #expect(shown.listingStartedAt == nil)
                        } catch is TimelineContinuityRecoveryPendingError {
                        } catch {
                            await bridge.shutdown()
                            throw error
                        }
                        await bridge.shutdown()
                    },
                    { _, store, _ in
                        #expect(store.markContinuityRecoveryPending())
                    })
            }

            @Test func aSavedRestoreSurvivesAStaleTrashWaitOnReopen() async throws {
                let uid = PhotoUID(volumeID: "vol1", nodeID: "p1")
                try await Self.run(
                    afterShutdown: { directory in
                        let store = try #require(
                            TimelineMetadataStore(url: directory.appendingPathComponent("library.sqlite")))
                        let (bridge, _) = try await StubbedLibrary.makeBridge(
                            directory: directory, store: store, uid: "continuity-show",
                            protocols: [StubURLProtocol.self], seedRecentlyDeleted: true)
                        let repository: any PhotosRepository = bridge
                        for _ in 0..<2 {
                            let cached = await repository.cachedTimelineSnapshot()
                            #expect(cached?.validationToken?.hasSuffix("event-6") == true)
                            #expect(cached?.sections.flatMap(\.items).contains { $0.uid == uid } == true)
                        }
                        #expect(store.items(for: [uid]).count == 1)
                        await bridge.shutdown()
                    },
                    { bridge, store, _ in
                        StubURLProtocol.route(
                            "POST /drive/v2/volumes/vol1/trash_multiple",
                            json: #"{"Code":1001,"Responses":[{"LinkID":"p1","Response":{"Code":1000}}]}"#)
                        let saved = try #require(store.items(for: [uid]).first)
                        try await bridge.trash([uid])
                        #expect(store.items(for: [uid]).isEmpty)
                        // The refresh committed the restored row and new cursor before the wait file was updated.
                        let token = TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-6")
                        #expect(store.save([saved], validationToken: token).succeeded)
                    })
            }

            @Test(arguments: [false, true])
            func anInterruptedProbeStillUsesAvailableRemovalEvents(databaseMarker: Bool) async throws {
                try await Self.run(
                    afterShutdown: { directory in
                        let storeURL = directory.appendingPathComponent("library.sqlite")
                        let store = try #require(TimelineMetadataStore(url: storeURL))
                        if databaseMarker {
                            try #require(store.setContinuityProbePending(true))
                        } else {
                            try Data().write(to: storeURL.appendingPathExtension("continuity-probe"))
                        }
                        StubbedLibrary.routeEvents(from: 1, removed: ["p1"])
                        let (bridge, _) = try await StubbedLibrary.makeBridge(
                            directory: directory, store: store, uid: "continuity-show",
                            protocols: [StubURLProtocol.self])
                        let clock = QuietClock()
                        await bridge.setContinuityClockForTesting { clock.now }
                        do {
                            for seconds in [0, 12, 30] {
                                clock.advance(to: seconds)
                                let shown = try await bridge.loadTimelineSnapshot { _ in }
                                #expect(!Self.ids(shown).contains("p1"))
                                #expect(shown.isProven == (seconds == 30))
                            }
                            #expect(!Self.saved(store).contains("p1"))
                            #expect(store.continuityProbeState() == .absent)
                            #expect(
                                !FileManager.default.fileExists(
                                    atPath: storeURL.appendingPathExtension("continuity-probe").path))
                        } catch {
                            await bridge.shutdown()
                            throw error
                        }
                        await bridge.shutdown()
                    },
                    { _, _, _ in })
            }

            @Test(arguments: ["continuity-probe", "continuity-pending"])
            func recoveryPreservesUnexpectedDirectories(suffix: String) async throws {
                try await Self.run { bridge, store, clock in
                    let storeURL = try #require(
                        Mirror(reflecting: bridge).children.first { $0.label == "probeMarkerURL" }?.value as? URL
                    )
                    .deletingPathExtension()
                    let marker = storeURL.appendingPathExtension(suffix)
                    try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
                    let child = marker.appendingPathComponent("keep")
                    try Data([8]).write(to: child)
                    for seconds in [0, 12, 30] {
                        clock.advance(to: seconds)
                        let shown = try await bridge.loadTimelineSnapshot { _ in }
                        #expect(shown.isProven == (seconds == 30))
                    }
                    #expect(Self.saved(store) == Self.library(6))
                    #expect(try Data(contentsOf: child) == Data([8]))
                }
            }

            @Test func malformedMediaRevisionCanBeReplaced() async throws {
                try await Self.run { bridge, store, _ in
                    let url = try #require(
                        Mirror(reflecting: bridge).children.first { $0.label == "probeMarkerURL" }?.value as? URL
                    )
                    .deletingPathExtension()
                    var handle: OpaquePointer?
                    try #require(sqlite3_open(url.path, &handle) == SQLITE_OK)
                    defer { sqlite3_close(handle) }
                    try #require(
                        sqlite3_exec(
                            handle,
                            """
                            INSERT OR REPLACE INTO store_meta(key,value) VALUES ('mediaTypeEvidence.revision','bad');
                            """, nil, nil, nil) == SQLITE_OK)
                    StubbedLibrary.routeEvents(from: 1)
                    let snapshot = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(snapshot.isProven)
                    #expect(store.publishMediaTypeEvidenceRevision())
                    #expect(try store.readMediaTypeEvidenceRevision() == 1)
                }
            }

            @Test func anOrderReadFailureDuringAnUnprovenListingKeepsTheCache() async throws {
                try await StubbedLibrary.withStore { directory, _ in
                    let orderStore = try #require(
                        TimelineOrderMetadataStore(url: directory.appendingPathComponent("order.sqlite")))
                    try await Self.run(orderStore: orderStore) { bridge, _, _ in
                        let revision = orderStore.rebuildRevision
                        let fault = try #require(
                            SQLiteStatementFaults(onStore: orderStore, failures: 1) {
                                $0.contains("SELECT vol,node,t,exact,identity FROM photo_order")
                            })
                        defer { fault.stop() }
                        let shown = try await bridge.loadTimelineSnapshot { _ in }
                        #expect(!shown.isProven)
                        #expect(fault.firedCount == 1)
                        #expect(orderStore.rebuildRevision == revision)
                    }
                }
            }

            @Test func anUnprovenListingKeepsTheSavedBurstFrames() async throws {
                let tagged = """
                    {"Code":1000,"Photos":[
                        {"LinkID":"p0","CaptureTime":10,"Tags":[7],"RelatedPhotos":[{"LinkID":"p1"}]},
                        {"LinkID":"p1","CaptureTime":11,"Tags":[7],"RelatedPhotos":[]}
                    ]}
                    """
                try await Self.run(initialListing: tagged) { bridge, _, _ in
                    let uid = PhotoUID(volumeID: "vol1", nodeID: "p0")
                    let expected: Set<String> = ["p0", "p1"]
                    let before = try await bridge.burstGroup(containing: uid)
                    try #require(Set(before.map(\.uid.nodeID)) == expected)
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(["p2"]))
                    let shown = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!shown.isProven)
                    let after = try await bridge.burstGroup(containing: uid)
                    #expect(Set(after.map(\.uid.nodeID)) == expected)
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

                    // A person does not wait. That listing is too early to prove anything.
                    await bridge.personAwaitsLibrary()
                    let early = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(early) == Self.library(6) && !early.isProven)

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
                    await bridge.personAwaitsLibrary()
                    let stillEarly = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!stillEarly.isProven)
                    #expect(Self.saved(store) == Self.library(5), "a person's listing saves nothing early")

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

            @Test func aNormalFeedResponseDoesNotEndRecoveryWhileTheListingIsUnproven() async throws {
                try await Self.run { bridge, store, clock in
                    let first = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!first.isProven)
                    #expect(store.continuityRecoveryState() == .stored("1"))
                    clock.advance(to: 12)
                    StubURLProtocol.route(
                        "GET /drive/v2/volumes/vol1/events/event-1",
                        json: #"{"Code":1000,"EventID":"event-5","More":false,"Refresh":false,"Events":[]}"#)
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/events/event-1",
                        json: #"{"Code":1000,"EventID":"event-5","More":0,"Refresh":0,"Events":[]}"#)
                    let repository: any PhotosRepository = bridge
                    let cached = try #require(await repository.cachedTimelineSnapshot())
                    #expect(cached.validationToken == nil)
                    await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                        _ = try await bridge.launchValidationToken(for: cached)
                    }
                    let second = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!second.isProven)
                    #expect(Self.saved(store) == Self.library(5))
                    #expect(store.validationToken() == Self.savedToken)

                    clock.advance(to: 30)
                    let third = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(third.isProven)
                    #expect(Self.saved(store) == Self.library(6))
                    #expect(store.continuityRecoveryState() == .absent)
                }
            }

            /// The answers to the event read after the third listing that do not tell what changed.
            enum UnprovenRange: CaseIterable, Sendable {
                case unknownKind, unknownState, noState, unreadPage, refresh, partial, unreadable

                var json: String {
                    switch self {
                    case .unknownKind: Self.page("event-9", events: [Self.event(4, "p9")])
                    case .unknownState: Self.page("event-9", events: [Self.event(2, "p9", state: 3)])
                    case .noState: Self.page("event-9", events: [Self.event(2, "p9", state: nil)])
                    case .unreadPage: Self.page("unrouted", more: 1)
                    case .refresh: Self.page("event-9", refresh: 1)
                    case .partial: #"{"Code":1000,"EventID":"event-9","Events":[]}"#
                    case .unreadable: #"{"Code":1000}"#
                    }
                }

                static func page(_ cursor: String, more: Int = 0, refresh: Int = 0, events: [String] = []) -> String {
                    let events = events.joined(separator: ",")
                    return
                        #"{"Code":1000,"EventID":"\#(cursor)","More":\#(more),"Refresh":\#(refresh),"Events":[\#(events)]}"#
                }

                static func event(_ kind: Int, _ id: String, state: Int? = 1) -> String {
                    let state = state.map { #","State":\#($0)"# } ?? ""
                    return
                        #"{"EventType":\#(kind),"ContextShareID":"share1","Link":{"LinkID":"\#(id)","Type":2\#(state)}}"#
                }
            }

            @Test(arguments: UnprovenRange.allCases)
            func aRangeWithoutProofShowsNothingAndStartsTheWindowAgain(_ range: UnprovenRange) async throws {
                try await Self.run { bridge, store, clock in
                    for seconds in [0, 12] {
                        clock.advance(to: seconds)
                        let unproven = try await bridge.loadTimelineSnapshot { _ in }
                        #expect(!unproven.isProven)
                    }
                    StubURLProtocol.route("GET /drive/volumes/vol1/events/event-5", json: range.json)
                    clock.advance(to: 30)
                    await #expect(throws: (any Error).self) { _ = try await bridge.loadTimelineSnapshot { _ in } }
                    #expect(Self.saved(store) == Self.library(5))

                    clock.advance(to: 60)
                    let restarted = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!restarted.isProven, "a new window starts")
                    #expect(Self.saved(store) == Self.library(5))
                }
            }

            /// Another device changes the library during every listing. The proof completes, and the next load applies
            /// every change since the first cursor, also those that the saved listing did not show.
            @Test func aProofCompletesWhileAnotherDeviceChangesTheLibrary() async throws {
                typealias Feed = UnprovenRange
                func list(_ ids: [Int]) {
                    let photos = ids.map {
                        #"{"LinkID":"p\#($0)","CaptureTime":\#($0 + 10),"Tags":[],"RelatedPhotos":[]}"#
                    }
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos",
                        json: #"{"Code":1000,"Photos":[\#(photos.joined(separator: ","))]}"#)
                }
                func feed(since cursor: Int, _ events: String...) {
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/events/event-\(cursor)", json: Feed.page("event-9", events: events))
                    StubURLProtocol.route(
                        "GET /drive/v2/volumes/vol1/events/event-\(cursor)",
                        json: #"{"Code":1000,"EventID":"event-9","More":false,"Refresh":false,"Events":[]}"#)
                }
                let new6 = Feed.event(1, "p6")
                let new7 = Feed.event(1, "p7")
                let new8 = Feed.event(1, "p8")
                let trash1 = Feed.event(2, "p1", state: 2)
                let trash2 = Feed.event(2, "p2", state: 2)
                try await Self.run { bridge, store, clock in
                    feed(since: 9)
                    list(Array(0...5))
                    feed(since: 5, new6)
                    let first = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(first) == Self.library(6) && !first.isProven, "shown although the feed moved")

                    // The history since the saved cursor answers again. p8 is known before the third listing, which does
                    // not show it yet, and p1 goes to the trash during that listing.
                    clock.advance(to: 12)
                    list(Array(0...6))
                    feed(since: 1, new6)
                    feed(since: 5, new6, new7)
                    let second = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(second) == Self.library(7) && !second.isProven)
                    #expect(Self.saved(store) == Self.library(5))

                    clock.advance(to: 30)
                    list(Array(0...7))
                    feed(since: 1, new6, new7, new8)
                    feed(since: 5, new6, new7, new8, trash1)
                    let third = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(third.isProven)
                    #expect(third.listingStartedAt == nil, "a listing without p8 proves no absence")
                    #expect(Self.saved(store) == Self.library(8).subtracting(["p1"]), "the listing still returns p1")
                    #expect(
                        store.validationToken()
                            == TimelineInventoryValidationTokenPolicy.persistedToken(remoteEventToken: "event-5"),
                        "saved with the first cursor")

                    // p2 goes to the trash after the third listing, and the listing still returns it.
                    list(Array(0...8))
                    feed(since: 5, new6, new7, new8, trash1, trash2)
                    let next = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(Self.ids(next) == Self.library(9).subtracting(["p1", "p2"]))
                    #expect(Self.saved(store) == Self.library(9).subtracting(["p1", "p2"]))
                    #expect(store.validationToken()?.hasSuffix("event-9") == true)
                }
            }

            /// Another device changes p3, and the third listing leaves it out for a moment. The library has it, so it stays
            /// there, and a listing that shows it again completes the proof.
            @Test func aListingWithoutAKnownPhotoDoesNotRemoveIt() async throws {
                try await Self.run { bridge, store, clock in
                    for seconds in [0, 12] {
                        clock.advance(to: seconds)
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                    }
                    let photos = [0, 1, 2, 4, 5].map {
                        #"{"LinkID":"p\#($0)","CaptureTime":\#($0 + 10),"Tags":[],"RelatedPhotos":[]}"#
                    }
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos",
                        json: #"{"Code":1000,"Photos":[\#(photos.joined(separator: ","))]}"#)
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/events/event-5",
                        json: UnprovenRange.page("event-9", events: [UnprovenRange.event(2, "p3")]))
                    StubURLProtocol.route(
                        "POST /drive/shares/share1/links/fetch_metadata",
                        json: #"{"Code":1000,"Links":[{"LinkID":"p3","State":1}]}"#)
                    clock.advance(to: 30)
                    if let lagging = try? await bridge.loadTimelineSnapshot(onProvisional: { _ in }) {
                        #expect(Self.ids(lagging).contains("p3"))
                    }
                    #expect(Self.saved(store).contains("p3"))

                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(Self.ids(6)))
                    clock.advance(to: 60)
                    let next = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(next.isProven)
                    #expect(Self.saved(store) == Self.library(6))
                }
            }

            @Test func aProofThatDoesNotFinishWaitsLongerAndSendsNothingMeanwhile() async throws {
                typealias Policy = TimelineContinuityRecoveryPolicy
                try await Self.run { bridge, store, clock in
                    let before = Self.listingRequests()
                    for listing in 1...Policy.promptListings {
                        // Each listing differs from the one before.
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(Self.ids(6 + listing)))
                        clock.advance(to: listing * 30)
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                    }
                    #expect(Self.listingRequests() == before + Policy.promptListings)

                    let last = Policy.promptListings * 30
                    let wait = Int(Policy.repeatedListingDelay.components.seconds)
                    clock.advance(to: last + wait - 1)
                    let requests = StubURLProtocol.requests().count
                    await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                        _ = try await bridge.libraryChangeToken()
                    }
                    #expect(StubURLProtocol.requests().count == requests, "the monitor waits without a request")
                    await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                    }
                    #expect(Self.listingRequests() == before + Policy.promptListings)

                    // A person does not wait, and one request allows one listing.
                    await bridge.personAwaitsLibrary()
                    _ = try await bridge.libraryChangeToken()
                    let second = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(!second.isProven)
                    await #expect(throws: TimelineContinuityRecoveryPendingError.self) {
                        _ = try await bridge.libraryChangeToken()
                    }

                    // The listing stays equal from here on, so the proof still completes.
                    clock.advance(to: last + 2 * wait - 1)
                    let third = try await bridge.loadTimelineSnapshot { _ in }
                    #expect(third.isProven)
                    #expect(Self.saved(store) == Self.library(6 + Policy.promptListings))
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
                initialListing: String? = nil, orderStore: TimelineOrderMetadataStore? = nil,
                photoNames: PhotoNameStore? = nil,
                afterShutdown: ((URL) async throws -> Void)? = nil,
                _ body: (DriveSDKBridge, TimelineMetadataStore, QuietClock) async throws -> Void
            ) async throws {
                StubURLProtocol.reset()
                try await StubbedLibrary.withStore { directory, store in
                    StubbedLibrary.routeShare()
                    StubbedLibrary.routeEvents(from: 0)
                    StubURLProtocol.route("GET /drive/volumes/vol1/trash", json: #"{"Code":1000,"Trash":[]}"#)
                    StubURLProtocol.route(
                        "GET /drive/volumes/vol1/photos", json: initialListing ?? StubbedLibrary.listingBody(ids(5)))
                    let (bridge, _) = try await StubbedLibrary.makeBridge(
                        directory: directory, store: store, uid: "continuity-show", protocols: [StubURLProtocol.self],
                        orderStore: orderStore, photoNames: photoNames)
                    let clock = QuietClock()
                    await bridge.setContinuityClockForTesting { clock.now }
                    do {
                        _ = try await bridge.loadTimelineSnapshot { _ in }
                        if initialListing == nil { #expect(saved(store) == library(5)) }
                        #expect(store.validationToken() == savedToken)
                        // The event history behind `event-1` is lost; the feed is at `event-5`. Each read of the latest
                        // cursor names another one, although no event follows any of them.
                        let cursors = 5...8
                        StubURLProtocol.routeSequence(
                            "GET /drive/volumes/vol1/events/latest",
                            responses: cursors.map { (200, #"{"Code":1000,"EventID":"event-\#($0)"}"#) })
                        StubURLProtocol.route(
                            "GET /drive/v2/volumes/vol1/events/event-1",
                            json: #"{"Code":1000,"EventID":"event-5","More":false,"Refresh":true,"Events":[]}"#)
                        for cursor in cursors {
                            StubURLProtocol.route(
                                "GET /drive/v2/volumes/vol1/events/event-\(cursor)",
                                json:
                                    #"{"Code":1000,"EventID":"event-\#(cursor)","More":false,"Refresh":false,"Events":[]}"#
                            )
                            StubURLProtocol.route(
                                "GET /drive/volumes/vol1/events/event-\(cursor)",
                                json: UnprovenRange.page("event-9"))
                        }
                        StubURLProtocol.route(
                            "GET /drive/volumes/vol1/photos", json: StubbedLibrary.listingBody(ids(6)))
                        try await body(bridge, store, clock)
                    } catch {
                        await bridge.shutdown()
                        throw error
                    }
                    await bridge.shutdown()
                    try await afterShutdown?(directory)
                }
            }
        }
    }
#endif
