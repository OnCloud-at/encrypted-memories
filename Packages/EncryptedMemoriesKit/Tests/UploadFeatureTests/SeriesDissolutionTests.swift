import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// The same server supplies original bytes, active roles, copies, favorites and album membership.
final class SeriesDissolutionTests: XCTestCase {
    private var tempDir: URL!
    private var server: FakeSeriesServer!
    private var journalStore: SeriesDissolutionJournalFileStore!
    private var admission: JoinedShutdownGate!

    private let main = PhotoUID(volumeID: "own", nodeID: "m1")
    private var series: [PhotoUID] { ["m1", "m2", "m3", "m4"].map { PhotoUID(volumeID: "own", nodeID: $0) } }
    private func member(_ id: String) -> PhotoUID { PhotoUID(volumeID: "own", nodeID: id) }
    /// The expected node ids of a carry-over target: the series rows that had it plus every standalone copy.
    private func expected(_ sourceNodeIDs: [String], _ copies: [PhotoUID]) -> Set<String> {
        Set(sourceNodeIDs).union(copies.map(\.nodeID))
    }

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("series-dissolution-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        server = FakeSeriesServer(ownVolumeID: "own", seriesNodeIDs: ["m1", "m2", "m3", "m4"])
        journalStore = SeriesDissolutionJournalFileStore(accountDataDirectory: tempDir)
        admission = JoinedShutdownGate()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// A new orchestrator over the same journal directory and server models the next app launch.
    private func makeOrchestrator(store: (any SeriesDissolutionJournalStore)? = nil) -> SeriesDissolutionOrchestrator {
        SeriesDissolutionOrchestrator(
            remote: server,
            albums: server,
            uploader: server,
            duplicateChecker: server,
            journalStore: store ?? journalStore,
            admission: admission,
            tempDirectory: tempDir.appendingPathComponent("work", isDirectory: true),
            currentClientUID: "this-installation"
        )
    }

    @discardableResult
    private func keep(_ ids: String...) async throws -> [PhotoUID] {
        try await makeOrchestrator().saveFavorites(
            seriesMainUID: main, seriesUIDs: series, favoriteUIDs: ids.map(member))
    }

    // MARK: Happy path

    func testFavoritesBecomeStandalonePhotosAndTheWholeSeriesStaysActive() async throws {
        let copies = try await keep("m2", "m4")

        XCTAssertEqual(server.uploads.map(\.name), ["m2.HEIC", "m4.HEIC"], "the copies keep the original filenames")
        XCTAssertEqual(
            server.reservedAtUpload, [true, true],
            "the person started the save, so its copies may use any network")
        XCTAssertFalse(
            server.uploads.contains { $0.networkReservation?.isActive == true },
            "every copy upload releases its reservation")
        for upload in server.uploads {
            XCTAssertNil(upload.mainPhotoUID, "a kept favorite is a standalone photo, not a related photo")
            XCTAssertEqual(upload.tags, [], "a kept favorite carries no bursts tag")
            XCTAssertNotNil(upload.expectedSHA1, "the original bytes are verified on upload")
        }
        XCTAssertEqual(server.uploads.map(\.captureTime), [server.captureTime(of: "m2"), server.captureTime(of: "m4")])
        XCTAssertEqual(server.uploads.first?.additionalMetadata.map(\.name), ["Camera"])
        let active = try await server.activeUIDs(among: series)
        XCTAssertEqual(active, Set(series))
        XCTAssertEqual(Set(copies), server.activeCopyUIDs)
        XCTAssertEqual(try journalStore.pendingJournals(), [], "a finished operation leaves no journal")
    }

    // MARK: Crash safety and idempotence

    func testFailureAfterAPartialUploadLeavesTheSeriesUntouchedAndResumesWithoutDuplicates() async throws {
        server.failUploads(named: "m4.HEIC", times: 1)

        do {
            try await keep("m2", "m4")
            XCTFail("the second favorite fails")
        } catch {}

        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
        let journal = try XCTUnwrap(try journalStore.journal(forSeries: main))
        XCTAssertEqual(journal.phase, .copyingFavorites)
        XCTAssertEqual(journal.confirmedFavoriteCount, 1, "the confirmed copy is durable across the failure")

        // Next launch: nobody confirmed the operation in this session, so the automatic resume leaves it alone.
        try await makeOrchestrator().discardPendingMoves()
        XCTAssertEqual(server.uploads.map(\.name), ["m2.HEIC", "m4.HEIC"])
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
        XCTAssertEqual(try journalStore.journal(forSeries: main), journal)

        // The user's Retry continues the journaled operation.
        try await keep("m2", "m4")

        XCTAssertEqual(
            server.uploads.map(\.name), ["m2.HEIC", "m4.HEIC", "m4.HEIC"],
            "the confirmed favorite must not upload again; only the failed one repeats")
        XCTAssertEqual(server.activeCopyUIDs.count, 2)
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
        XCTAssertEqual(try journalStore.pendingJournals(), [])
    }

    func testCrashBetweenRemoteCommitAndJournalWriteAdoptsTheCommittedCopy() async throws {
        // The upload commits on the server, but the process dies before the journal records it.
        server.commitThenFailUploads(named: "m2.HEIC", times: 1)
        do {
            try await keep("m2")
            XCTFail("the simulated crash surfaces as an error")
        } catch {}
        XCTAssertEqual(try journalStore.journal(forSeries: main)?.confirmedFavoriteCount, 0)

        let copies = try await keep("m2")

        XCTAssertEqual(server.uploads.count, 1, "the retry finds the committed copy and uploads nothing")
        XCTAssertEqual(Set(copies), server.activeCopyUIDs)
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testAnOldTrashChoiceEndsLocallyEvenWhenARestoredSeriesLacksTheSelectedMember() async throws {
        let copy = member("separate")
        server.addRemoteRow(name: "m3.HEIC", contentOf: "m3", state: .active, linkID: copy.nodeID, clientUID: nil)
        server.markTrashed(["m1", "m3"])
        server.restoreFromTrash("m1")
        server.deleteForGood("m3")
        try journalStore.save(
            .init(
                seriesMainUID: main, seriesUIDs: series,
                favorites: [.init(memberUID: member("m3"), copyUID: copy)], phase: .trashingSeries))

        try await makeOrchestrator().discardPendingMoves()

        XCTAssertTrue(server.events.isEmpty)
        XCTAssertTrue(server.reads.isEmpty)
        let active = try await server.activeUIDs(among: [main, copy])
        XCTAssertEqual(active, [main, copy])
        XCTAssertEqual(try journalStore.pendingJournals(), [])
    }

    func testAbandonRemovesACopyingJournalAndKeepsTheConfirmedCopies() async throws {
        server.failUploads(named: "m4.HEIC", times: 1)
        do {
            try await keep("m2", "m4")
            XCTFail("the second favorite fails")
        } catch {}

        // The user answers the failure with Cancel.
        try await makeOrchestrator().abandon(seriesMainUID: main)

        XCTAssertEqual(try journalStore.pendingJournals(), [])
        XCTAssertEqual(server.activeCopyUIDs.count, 1, "the confirmed copy stays as a standalone photo")
        try await makeOrchestrator().discardPendingMoves()
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testOpeningOrSavingDiscardsAnOldMoveAndNeverLocksTheSelection() async throws {
        let saved = SeriesDissolutionJournal(
            seriesMainUID: main, seriesUIDs: series,
            favorites: [.init(memberUID: member("m2"), copyUID: member("lost"))], phase: .trashingSeries)
        try journalStore.save(saved)
        try await makeOrchestrator().discardPendingMoves(for: main)
        XCTAssertNil(try journalStore.journal(forSeries: main))
        XCTAssertTrue(server.events.isEmpty)
        XCTAssertTrue(server.reads.isEmpty)
        try journalStore.save(saved)
        let copies = try await keep("m3")
        XCTAssertEqual(copies, [member("copy-1")])
        XCTAssertEqual(server.uploads.map(\.name), ["m3.HEIC"])
        XCTAssertNil(try journalStore.journal(forSeries: main))
    }

    func testAnOldListingCannotDiscardTheNewSelectionAndAFailedRemovalCanResume() async throws {
        let old = SeriesDissolutionJournal(
            seriesMainUID: main, seriesUIDs: series,
            favorites: [.init(memberUID: member("m2"), copyUID: member("lost"))], phase: .trashingSeries)
        let store = ListedSeries(store: journalStore, listed: old, refusesRemoval: false)
        for phase in [SeriesDissolutionJournal.Phase.copyingFavorites, .trashingSeries] {
            let current = SeriesDissolutionJournal(
                seriesMainUID: main, seriesUIDs: series, favorites: [.init(memberUID: member("m3"))], phase: phase)
            try journalStore.save(current)
            try await makeOrchestrator(store: store).discardPendingMoves()
            XCTAssertEqual(try journalStore.journal(forSeries: main), current)
        }
        try journalStore.save(old)
        let locked = ListedSeries(store: journalStore, listed: old, refusesRemoval: true)
        do {
            try await makeOrchestrator(store: locked).discardPendingMoves()
            XCTFail("the failed local removal must remain pending")
        } catch is CocoaError {}
        XCTAssertEqual(try journalStore.journal(forSeries: main), old)
        try await makeOrchestrator().discardPendingMoves()
        XCTAssertNil(try journalStore.journal(forSeries: main))
        XCTAssertTrue(server.events.isEmpty)
        XCTAssertTrue(server.reads.isEmpty)
    }

    func testActivationAndCancelCannotTakeOverARunningSelection() async throws {
        let running = makeOrchestrator()
        let old = SeriesDissolutionJournal(
            seriesMainUID: main, seriesUIDs: series, favorites: [.init(memberUID: member("m3"))], phase: .trashingSeries
        )
        let store = try XCTUnwrap(journalStore)
        server.onVolumeRead = {
            try store.save(old)
            try await running.discardPendingMoves()
            try await running.discardPendingMoves(for: self.main)
            XCTAssertEqual(try store.journal(forSeries: self.main), old)
            do {
                try await running.abandon(seriesMainUID: self.main)
                XCTFail("abandon cannot remove another live save")
            } catch let error as SeriesDissolutionError { XCTAssertEqual(error, .alreadyRunning) }
        }
        defer { server.onVolumeRead = nil }
        do {
            try await running.saveFavorites(seriesMainUID: main, seriesUIDs: series, favoriteUIDs: [member("m2")])
            XCTFail("the journal changed during the account check")
        } catch let error as SeriesDissolutionError { XCTAssertEqual(error, .invalidSelection) }
        XCTAssertEqual(try store.journal(forSeries: main), old)
        XCTAssertTrue(server.events.isEmpty)
        admission.closeAdmission()
        do {
            try await running.discardPendingMoves()
            XCTFail("a closed account must leave the journal alone")
        } catch is CancellationError {}
        XCTAssertEqual(try store.journal(forSeries: main), old)
    }

    func testAnUnreadableOrMisfiledChoiceSurvivesActivationAndOpening() async throws {
        let old = SeriesDissolutionJournal(
            seriesMainUID: main, seriesUIDs: series, favorites: [.init(memberUID: main)], phase: .trashingSeries)
        try journalStore.save(old)
        let directory = tempDir.appendingPathComponent(SeriesDissolutionJournalFileStore.directoryName)
        let file = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let foreign = SeriesDissolutionJournal(
            seriesMainUID: member("other"), seriesUIDs: series, favorites: old.favorites, phase: old.phase)
        for bytes in [Data([0xFF]), try JSONEncoder().encode(foreign)] {
            try bytes.write(to: file)
            try? await makeOrchestrator().discardPendingMoves()
            do {
                try await makeOrchestrator().discardPendingMoves(for: main)
                XCTFail("the key and the journal must agree")
            } catch {}
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        XCTAssertTrue(server.events.isEmpty)
        XCTAssertTrue(server.reads.isEmpty)
    }

    func testARecordedCopyNeedsACompleteAbsenceBeforeReuploading() async throws {
        let missing = member("missing")
        try journalStore.save(
            .init(
                seriesMainUID: main, seriesUIDs: series, favorites: [.init(memberUID: member("m2"), copyUID: missing)]))
        do {
            try await keep("m2")
            XCTFail("an incomplete answer cannot justify a second upload")
        } catch let error as SeriesDissolutionError { XCTAssertEqual(error, .copyNotConfirmed) }
        XCTAssertTrue(server.events.isEmpty)
        XCTAssertEqual(try journalStore.journal(forSeries: main)?.favorites.first?.copyUID, missing)
        server.completeAbsence = true
        let result = try await keep("m2")
        XCTAssertEqual(result, [member("copy-1")])
        XCTAssertEqual(server.events, [.upload])
    }

    func testACopyThatVanishedIsCopiedAgainBeforeConfirmation() async throws {
        server.failUploads(named: "m3.HEIC", times: 1)
        _ = try? await keep("m2", "m3")
        let confirmed = try XCTUnwrap(try journalStore.journal(forSeries: main)?.favorites.first?.copyUID)
        server.markTrashed([confirmed.nodeID])  // the user deleted the first copy in the meantime

        let copies = try await keep("m2", "m3")

        XCTAssertFalse(copies.contains(confirmed))
        XCTAssertEqual(Set(copies), server.activeCopyUIDs, "both favorites exist as active standalone photos")
        XCTAssertEqual(server.trashListingNodeIDs, [confirmed.nodeID])
    }

    func testTheLastReadRejectsALostCopyAfterAnAlbumWriteAndOnAWriteFreeRetry() async throws {
        server.addAlbum("photos", volumeID: "own", members: ["m1"])
        server.afterAlbum = { [weak server] in server?.markTrashed(["copy-1"]) }
        do {
            try await keep("m2")
            XCTFail("the saved copy disappeared during the album write")
        } catch let error as SeriesDissolutionError { XCTAssertEqual(error, .copyNotConfirmed) }
        XCTAssertEqual(server.albumMembers("photos"), ["m1", "copy-1"])
        XCTAssertEqual(try journalStore.journal(forSeries: main)?.confirmedFavoriteCount, 0)
        server.afterAlbum = nil
        server.restoreFromTrash("copy-1")
        try journalStore.save(
            .init(
                seriesMainUID: main, seriesUIDs: series,
                favorites: [
                    .init(memberUID: member("m2"), copyUID: member("copy-1"), addedAlbumIDs: ["photos"])
                ]))
        let events = server.events
        server.onFavoriteRead = { [weak server] in server?.relate(["copy-1"], toMain: "elsewhere") }
        do {
            try await keep("m2")
            XCTFail("the copy became a hidden frame")
        } catch let error as SeriesDissolutionError { XCTAssertEqual(error, .copyNotConfirmed) }
        XCTAssertEqual(server.events, events)
        XCTAssertEqual(try journalStore.journal(forSeries: main)?.confirmedFavoriteCount, 0)
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testUncertainOrMalformedRolesCannotAuthorizeAnAdoptionOrASecondUpload() async throws {
        server.addRemoteRow(name: "m2.HEIC", contentOf: "m2", state: .active, linkID: "a", clientUID: nil)
        server.addRemoteRow(name: "m2.HEIC", contentOf: "m2", state: .active, linkID: "b", clientUID: nil)
        for parent in ["", "a", "missing-role", "missing-state", "missing-tags"] {
            server.relate(["a"], toMain: parent)
            server.withholdPhotoRole(parent == "missing-role" ? ["a"] : [])
            server.omitPhotoState(parent == "missing-state" ? ["a"] : [])
            if parent == "missing-tags" {
                server.makeStandalone(["a"])
                server.omitTags = true
            }
            do {
                try await keep("m2")
                XCTFail("a missing or malformed role must leave the save unconfirmed")
            } catch let error as SeriesDissolutionError { XCTAssertEqual(error, .copyNotConfirmed) }
            XCTAssertTrue(server.events.isEmpty)
            XCTAssertEqual(try journalStore.journal(forSeries: main)?.confirmedFavoriteCount, 0)
        }
    }

    func testADeletedFrameKeepsTheOtherFavoritesSavableAndCannotBeSavedItself() async throws {
        server.markTrashed(["m3"])
        let copies = try await keep("m2")
        XCTAssertEqual(Set(copies), server.activeCopyUIDs)
        XCTAssertEqual(try journalStore.pendingJournals(), [])
        server.completeAbsence = true
        let saved: [(copy: PhotoUID?, gone: Bool, hidesTime: Bool)] = [
            (nil, false, false), (copies.first, false, false), (copies.first, false, true), (copies.first, true, false),
        ]
        for (copy, gone, hidesTime) in saved {
            server.omitTrashTimes = hidesTime
            if gone { server.deleteForGood("m3") }
            try journalStore.save(
                .init(
                    seriesMainUID: main, seriesUIDs: series,
                    favorites: [.init(memberUID: member("m3"), copyUID: copy)]))
            do {
                try await keep("m3")
                XCTFail("the deleted frame is no longer part of the burst")
            } catch {
                XCTAssertEqual(error as? SeriesDissolutionError, .invalidSelection)
                XCTAssertFalse(SeriesFailurePresentation(error: error).canRetry)
            }
            XCTAssertEqual(server.activeCopyUIDs, Set(copies), "a deleted frame is never uploaded")
        }
    }

    func testAHiddenMatchAndAnotherBurstDoNotMaskAnIndependentFavorite() async throws {
        for id in ["a-frame", "b-burst", "c-photo"] {
            server.addRemoteRow(name: "m2.HEIC", contentOf: "m2", state: .active, linkID: id, clientUID: nil)
        }
        server.relate(["a-frame"], toMain: "elsewhere")
        server.tagAsBurst("b-burst")

        let result = try await keep("m2")

        XCTAssertEqual(result, [member("c-photo")])
        XCTAssertTrue(server.events.isEmpty)
        XCTAssertEqual(try journalStore.pendingJournals(), [])
    }

    func testRetryRejectsDifferentBytesAtTheRecordedFavoriteBeforeAnyCarryOver() async throws {
        let wrong = member("wrong")
        server.addRemoteRow(name: "m2.HEIC", contentOf: "m3", state: .active, linkID: wrong.nodeID, clientUID: nil)
        server.markFavoriteNodeIDs(["m1"])
        server.addAlbum("album", volumeID: "own", members: ["m1"])
        try journalStore.save(
            .init(seriesMainUID: main, seriesUIDs: series, favorites: [.init(memberUID: member("m2"), copyUID: wrong)]))

        let result = try await keep("m2")

        XCTAssertEqual(result, [member("copy-1")])
        XCTAssertEqual(server.favoriteNodeIDs, ["m1", "copy-1"])
        XCTAssertEqual(server.albumMembers("album"), ["m1", "copy-1"])
    }

    func testARetryMayChangeTheSelectionWhileTheSeriesIsUntouched() async throws {
        server.failUploads(named: "m3.HEIC", times: 1)
        _ = try? await keep("m2", "m3")

        let confirmed = try XCTUnwrap(server.activeCopyUIDs.first)
        let copies = try await makeOrchestrator().saveFavorites(
            seriesMainUID: main, seriesUIDs: series, favoriteUIDs: [member("m2"), member("m4")]
        )

        XCTAssertTrue(copies.contains(confirmed))
        XCTAssertEqual(server.activeCopyUIDs, Set(copies))
        XCTAssertEqual(server.uploads.map(\.name), ["m2.HEIC", "m3.HEIC", "m4.HEIC"], "m2 keeps its confirmed copy")
        XCTAssertEqual(copies.count, 2)
    }

    func testARecordedCopyThatJoinedTheVisibleBurstCanNoLongerStandForTheFavorite() async throws {
        let confirmed = member("photo")
        server.addRemoteRow(name: "m2.HEIC", contentOf: "m2", state: .active, linkID: confirmed.nodeID, clientUID: nil)
        try journalStore.save(
            .init(
                seriesMainUID: main, seriesUIDs: series, favorites: [.init(memberUID: member("m2"), copyUID: confirmed)]
            ))
        let copies = try await makeOrchestrator().saveFavorites(
            seriesMainUID: main, seriesUIDs: series + [confirmed], favoriteUIDs: [member("m2")])
        XCTAssertEqual(copies, [member("copy-1")])
        let active = try await server.activeUIDs(among: series + [confirmed] + copies)
        XCTAssertEqual(active, Set(series + [confirmed] + copies))
    }

    // MARK: Favorite tag and album carryover

    func testCopiesKeepTheFavoriteTagAndTheOwnAlbumsOfTheSeries() async throws {
        server.markFavoriteNodeIDs(["m1"])  // the user favorited the series; Proton tags its main photo
        server.addAlbum("album-own", volumeID: "own", members: ["m1"])
        server.addAlbum("album-shared", volumeID: "shared-volume", members: ["m1"])

        let copies = try await keep("m2", "m4")

        XCTAssertEqual(
            server.favoriteNodeIDs, expected(["m1"], copies), "every copy keeps the favorite state")
        XCTAssertEqual(
            server.albumMembers("album-own"), expected(["m1"], copies), "every copy joins the own album")
        XCTAssertEqual(
            server.albumMembers("album-shared"), ["m1"],
            "a shared album lies in a foreign volume; the operation never writes there")
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testAMemberThatIsFavoritedAloneOnlyTagsItsOwnCopy() async throws {
        server.markFavoriteNodeIDs(["m2"])

        let copies = try await keep("m2", "m4")

        let copyOfM2 = try XCTUnwrap(copies.first)
        XCTAssertEqual(server.favoriteNodeIDs, ["m2", copyOfM2.nodeID])
    }

    func testStandaloneCopiesFollowTheirOwnFavoriteTagsAndRelatedCopiesFollowTheMain() async throws {
        server.makeStandalone(["m2", "m3"])
        server.markFavoriteNodeIDs(["m1", "m3"])

        let copies = try await makeOrchestrator().saveFavorites(
            seriesMainUID: main, seriesUIDs: series,
            favoriteUIDs: [member("m2"), member("m3"), member("m4"), main]
        )

        guard copies.count == 4 else { return XCTFail("all four copies must exist") }
        XCTAssertEqual(
            server.favoriteNodeIDs, ["m1", "m3", copies[1].nodeID, copies[2].nodeID, copies[3].nodeID])
        XCTAssertFalse(server.favoriteNodeIDs.contains(copies[0].nodeID), "an unmarked single frame stays unmarked")
        XCTAssertTrue(server.favoriteNodeIDs.contains(copies[1].nodeID), "the marked single frame keeps its tag")
        XCTAssertTrue(server.favoriteNodeIDs.contains(copies[2].nodeID), "a related photo follows the main photo")
        XCTAssertTrue(server.favoriteNodeIDs.contains(copies[3].nodeID), "the selected main photo keeps its tag")
        XCTAssertEqual(server.reads.first, .roles)
        XCTAssertTrue(server.reads.contains(.favorites))
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testAnUnknownRoleKeepsTheMainPhotosFavoriteRule() async throws {
        server.makeStandalone(["m2"])
        server.withholdPhotoRole(["m2"])
        server.markFavoriteNodeIDs(["m1"])

        let copies = try await keep("m2")

        XCTAssertEqual(server.favoriteNodeIDs, expected(["m1"], copies))
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testOldJournalKeepsAConfirmedFavoriteWriteButDoesNotAddAnUnconfirmedOne() async throws {
        server.makeStandalone(["m2", "m3"])
        server.markFavoriteNodeIDs(["m1", "old-copy"])
        server.addRemoteRow(name: "m2.HEIC", contentOf: "m2", state: .active, linkID: "old-copy", clientUID: nil)
        server.addRemoteRow(name: "m3.HEIC", contentOf: "m3", state: .active, linkID: "pending-copy", clientUID: nil)
        let oldJournal = SeriesDissolutionJournal(
            seriesMainUID: main, seriesUIDs: series,
            favorites: [
                .init(memberUID: member("m2"), copyUID: member("old-copy"), favoriteTagAdded: true),
                .init(memberUID: member("m3"), copyUID: member("pending-copy"), favoriteTagAdded: false),
            ])
        try journalStore.save(oldJournal)

        let copies = try await keep("m2", "m3")

        XCTAssertEqual(copies, [member("old-copy"), member("pending-copy")])
        XCTAssertEqual(
            server.favoriteNodeIDs, ["m1", "old-copy"], "the recorded tag stays; the pending tag is skipped")
        XCTAssertFalse(server.events.contains(.favorite), "the retry does not repeat the confirmed write")
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testCopiesJoinCurrentAlbumsInsteadOfCachedMemberships() async throws {
        server.makeStandalone(["m2"])
        server.addAlbum("old", volumeID: "own", members: ["m1", "m2"])
        server.addAlbum("new", volumeID: "own", members: [])
        server.cacheAlbumMemberships()
        server.addAlbum("old", volumeID: "own", members: [])
        server.addAlbum("new", volumeID: "own", members: ["m1", "m2"])

        let copies = try await keep("m2", "m4")

        XCTAssertEqual(server.albumMembers("new"), expected(["m1", "m2"], copies))
        XCTAssertEqual(server.albumMembers("old"), [], "the copies must not join the album the photos left")
        XCTAssertEqual(server.freshAlbumReads, [[member("m2"), main]], "one batched fresh read covers both sources")
        XCTAssertTrue(server.cachedAlbumReads.isEmpty)
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testAFailedFreshAlbumReadKeepsTheJournalForOneBatchedRetry() async throws {
        server.addAlbum("album", volumeID: "own", members: ["m1"])
        server.failNextAlbumRead()

        do {
            _ = try await keep("m2", "m4")
            XCTFail("the failed fresh read must stop the operation")
        } catch {}

        let journal = try XCTUnwrap(journalStore.journal(forSeries: main))
        XCTAssertEqual(journal.phase, .copyingFavorites)
        XCTAssertEqual(journal.confirmedFavoriteCount, 2)
        XCTAssertEqual(server.freshAlbumReads, [[main]])

        let copies = try await keep("m2", "m4")

        XCTAssertEqual(server.freshAlbumReads, [[main], [main]], "each attempt makes one batched fresh read")
        XCTAssertTrue(server.cachedAlbumReads.isEmpty)
        XCTAssertEqual(server.uploads.count, 2, "the retry reuses both confirmed copies")
        XCTAssertEqual(server.albumMembers("album"), expected(["m1"], copies))
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
        XCTAssertNil(try journalStore.journal(forSeries: main))
    }

    func testTheCopyOfAStandaloneMemberJoinsItsOwnAlbumsAndARelatedPhotoFollowsTheMainPhoto() async throws {
        server.makeStandalone(["m2"])
        server.addAlbum("album-of-m2", volumeID: "own", members: ["m2"])
        server.addAlbum("album-of-main", volumeID: "own", members: ["m1"])
        server.addAlbum("album-of-m4", volumeID: "own", members: ["m4"])

        let copies = try await keep("m2", "m4")

        let copyOfM2 = try XCTUnwrap(copies.first)
        let copyOfM4 = try XCTUnwrap(copies.last)
        XCTAssertEqual(
            server.albumMembers("album-of-m2"), ["m2", copyOfM2.nodeID],
            "a standalone member has albums of its own, and its copy keeps them")
        XCTAssertEqual(
            server.albumMembers("album-of-main"), ["m1", copyOfM4.nodeID],
            "a related photo is in the albums of its main photo, and so is its copy")
        XCTAssertEqual(
            server.albumMembers("album-of-m4"), ["m4"], "a related photo joins no album through its own membership")
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testTheCopyOfAStandaloneMemberDoesNotJoinAnAlbumOfTheMainPhoto() async throws {
        server.makeStandalone(["m2", "m3", "m4"])
        server.addAlbum("album-of-main", volumeID: "own", members: ["m1"])

        _ = try await keep("m2")

        XCTAssertEqual(server.albumMembers("album-of-main"), ["m1"], "m2 was never in the album of the main photo")
        XCTAssertFalse(server.events.contains(.albumAdd))
    }

    func testTheCopyOfARelatedPhotoOfASecondMainPhotoJoinsTheAlbumsOfThatMainPhoto() async throws {
        server.makeStandalone(["m3"])
        server.relate(["m4"], toMain: "m3")
        server.addAlbum("album-of-main", volumeID: "own", members: ["m1"])
        server.addAlbum("album-of-m3", volumeID: "own", members: ["m3"])

        let copies = try await keep("m4")

        XCTAssertEqual(server.albumMembers("album-of-m3"), expected(["m3"], copies))
        XCTAssertEqual(server.albumMembers("album-of-main"), ["m1"])
    }

    func testTheCopyOfAMemberWithoutARoleJoinsTheAlbumsOfTheSeriesMainPhoto() async throws {
        server.makeStandalone(["m2"])
        server.withholdPhotoRole(["m2"])
        server.addAlbum("album-of-main", volumeID: "own", members: ["m1"])

        let copies = try await keep("m2")

        XCTAssertEqual(server.albumMembers("album-of-main"), expected(["m1"], copies))
    }

    func testACancellationInsideAnAlbumWriteStopsTheSave() async throws {
        server.addAlbum("album-own", volumeID: "own", members: ["m1"])
        server.failAlbumWriteWithCancellation(to: "album-own")

        do {
            _ = try await keep("m2")
            XCTFail("a cancelled album write is no refused album")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try journalStore.journal(forSeries: main)?.phase, .copyingFavorites)
    }

    func testTheCopyOfTheSeriesMainPhotoJoinsItsAlbums() async throws {
        server.makeStandalone(["m2", "m3", "m4"])
        server.addAlbum("album-of-main", volumeID: "own", members: ["m1"])

        let copies = try await makeOrchestrator().saveFavorites(
            seriesMainUID: main, seriesUIDs: series, favoriteUIDs: [main]
        )

        XCTAssertEqual(server.albumMembers("album-of-main"), expected(["m1"], copies))
    }

    func testTheCopyOfAStandaloneMemberSkipsItsSharedAlbums() async throws {
        server.makeStandalone(["m2"])
        server.addAlbum("album-shared", volumeID: "shared-volume", members: ["m2"])

        _ = try await keep("m2")

        XCTAssertEqual(server.albumMembers("album-shared"), ["m2"], "the operation never writes to a foreign volume")
    }

    func testTheCopyOfARelatedPhotoWhoseMainIsOutsideTheSeriesJoinsTheAlbumsOfThatMainPhoto() async throws {
        // The outside main photo also matches the second favorite. It cannot stand for that favorite.
        server.addRemoteRow(name: "m3.HEIC", contentOf: "m3", state: .active, linkID: "outside", clientUID: nil)
        server.relate(["m2"], toMain: "outside")
        server.addAlbum("album-of-outside", volumeID: "own", members: ["outside"])
        server.addAlbum("album-of-main", volumeID: "own", members: ["m1"])

        let copies = try await keep("m2", "m3")

        XCTAssertEqual(Set(copies), server.activeCopyUIDs)
        XCTAssertEqual(copies.count, 2)
        XCTAssertEqual(server.albumMembers("album-of-outside"), expected(["outside"], [copies[0]]))
        XCTAssertEqual(server.albumMembers("album-of-main"), expected(["m1"], [copies[1]]))
    }

    func testAFailedRoleReadKeepsTheSeries() async throws {
        server.makeStandalone(["m2"])
        server.failNextRoleRead()

        do {
            _ = try await keep("m2")
            XCTFail("without the roles the albums of a copy are unknown")
        } catch {}

        XCTAssertEqual(try journalStore.journal(forSeries: main)?.phase, .copyingFavorites)
    }

    func testAFailedAlbumReadKeepsTheSeries() async throws {
        server.addAlbum("album-of-main", volumeID: "own", members: ["m1"])
        server.failNextAlbumRead()

        do {
            _ = try await keep("m2")
            XCTFail("without the album memberships a copy would lose its albums")
        } catch {}

        XCTAssertEqual(try journalStore.journal(forSeries: main)?.phase, .copyingFavorites)
    }

    func testACancelAfterTheLastAlbumWriteStopsTheSave() async throws {
        server.addAlbum("album-of-main", volumeID: "own", members: ["m1"])
        server.cancelAfterAlbumWrite(to: "album-of-main")

        do {
            _ = try await keep("m2")
            XCTFail("a cancelled operation must not finish")
        } catch {}

        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
        XCTAssertEqual(try journalStore.journal(forSeries: main)?.phase, .copyingFavorites)
    }

    func testAFailedAlbumWriteKeepsTheSeriesAndTheRetryAddsEachCopyOnce() async throws {
        server.addAlbum("album-own", volumeID: "own", members: ["m1"])
        server.failNextAlbumWrite()
        do {
            try await keep("m2")
            XCTFail("the album write failed, so the operation must not finish")
        } catch {}
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
        XCTAssertEqual(try journalStore.journal(forSeries: main)?.phase, .copyingFavorites)

        let copies = try await keep("m2")

        XCTAssertEqual(server.uploads.count, 1, "the confirmed copy is reused instead of uploaded again")
        XCTAssertEqual(server.albumMembers("album-own"), expected(["m1"], copies))
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testAPartialAlbumWriteKeepsTheSeriesAndDoesNotJournalTheBatch() async throws {
        server.addAlbum("album-own", volumeID: "own", members: ["m1"])
        server.failNextAlbumWriteAfterOneAdd()
        do {
            _ = try await keep("m2", "m3")
            XCTFail("a partial album write must stop before trash")
        } catch {}
        let journal = try XCTUnwrap(journalStore.journal(forSeries: main))
        XCTAssertEqual(journal.phase, .copyingFavorites)
        XCTAssertTrue(journal.favorites.allSatisfy { $0.addedAlbumIDs.isEmpty })
        let copies = try await keep("m2", "m3")
        XCTAssertEqual(server.albumMembers("album-own"), expected(["m1"], copies))
        XCTAssertEqual(server.uploads.count, 2, "the retry reuses both confirmed copies")
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testACancelDuringAnAlbumWriteStopsTheSaveAndTheRetryAddsEachAlbumOnce() async throws {
        server.addAlbum("album-a", volumeID: "own", members: ["m1"])
        server.addAlbum("album-b", volumeID: "own", members: ["m1"])
        server.cancelDuringAlbumWrite(to: "album-b")

        do {
            _ = try await keep("m2")
            XCTFail("a cancelled operation must not finish")
        } catch {}
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
        XCTAssertEqual(try journalStore.journal(forSeries: main)?.phase, .copyingFavorites)

        let copies = try await keep("m2")

        XCTAssertEqual(server.albumMembers("album-a"), expected(["m1"], copies))
        XCTAssertEqual(server.albumMembers("album-b"), expected(["m1"], copies))
        XCTAssertEqual(
            server.events.filter { $0 == .albumAdd }.count, 2,
            "the journal keeps the confirmed album from a second add")
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testTheCopyReceivesTheFavoriteAndAlbumsAfterUpload() async throws {
        server.markFavoriteNodeIDs(["m1"])
        server.addAlbum("album-own", volumeID: "own", members: ["m1"])

        _ = try await keep("m2")

        XCTAssertEqual(server.events, [.upload, .favorite, .albumAdd])
    }

    private func savedLargeSeries() throws -> SeriesDissolutionJournal {
        let photos = (1...51).map { member("p\($0)") }
        for photo in photos {
            server.addRemoteRow(
                name: photo.nodeID, contentOf: "m2", state: .active, linkID: photo.nodeID, clientUID: nil)
        }
        let copy = member("m1")
        let saved = SeriesDissolutionJournal(
            seriesMainUID: photos[0], seriesUIDs: photos, favorites: [.init(memberUID: photos[50], copyUID: copy)],
            phase: .trashingSeries)
        try journalStore.save(saved)
        return saved
    }

    func testLegacyPartialMoveKeepsRestoredFramesAndTheLastRemainingSource() async throws {
        let saved = try savedLargeSeries()
        server.markTrashed(saved.seriesUIDs.prefix(50).map(\.nodeID))
        server.restoreFromTrash("p1")
        server.deleteForGood("m1")
        try await makeOrchestrator().discardPendingMoves()
        XCTAssertTrue(server.events.isEmpty)
        XCTAssertTrue(server.reads.isEmpty)
        let active = try await server.activeUIDs(among: saved.seriesUIDs)
        XCTAssertEqual(active, [member("p1"), member("p51")])
        XCTAssertTrue(try journalStore.pendingJournals().isEmpty)
    }

    func testServerMembershipExcludesACandidateUnknownToThePicker() async throws {
        server.addRemoteRow(name: "m2.HEIC", contentOf: "m2", state: .active, linkID: "extra", clientUID: nil)
        server.relate(["extra"], toMain: "m1")
        let copies = try await keep("m2")
        XCTAssertEqual(copies, [member("copy-1")])
        XCTAssertEqual(server.activeRelatedNodeIDs(ofMain: "m1"), ["m2", "m3", "m4", "extra"])
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    // MARK: Refusals

    func testSharedAlbumSeriesIsRefusedBeforeAnyRemoteWrite() async throws {
        let foreign = ["s1", "s2"].map { PhotoUID(volumeID: "shared-volume", nodeID: $0) }
        let orchestrator = makeOrchestrator()

        let canSaveFavorites = await orchestrator.canSaveFavorites(seriesUIDs: foreign)
        XCTAssertFalse(canSaveFavorites)
        do {
            try await orchestrator.saveFavorites(
                seriesMainUID: foreign[0], seriesUIDs: foreign, favoriteUIDs: [foreign[1]])
            XCTFail("a series of a shared album must be refused")
        } catch let error as SeriesDissolutionError {
            XCTAssertEqual(error, .notOwnLibrary)
        }
        XCTAssertTrue(server.uploads.isEmpty)
        XCTAssertEqual(try journalStore.pendingJournals(), [], "a refused operation leaves no journal to resume")
    }

    func testSeriesThatMixesAForeignVolumeIsRefused() async throws {
        let mixed = series + [PhotoUID(volumeID: "shared-volume", nodeID: "s1")]
        let canSaveFavorites = await makeOrchestrator().canSaveFavorites(seriesUIDs: mixed)
        XCTAssertFalse(canSaveFavorites)

        server.makeStandalone(["m2"])
        let foreign = PhotoUID(volumeID: "other", nodeID: "m2")
        try journalStore.save(
            .init(
                seriesMainUID: main, seriesUIDs: [main], favorites: [.init(memberUID: main, copyUID: foreign)],
                phase: .copyingFavorites))
        do {
            try await keep("m1")
            XCTFail("a foreign copy cannot be a favorite in this library")
        } catch let error as SeriesDissolutionError { XCTAssertEqual(error, .notOwnLibrary) }
        server = FakeSeriesServer(ownVolumeID: "", seriesNodeIDs: ["m1"])
        let empty = await makeOrchestrator().canSaveFavorites(seriesUIDs: [PhotoUID(volumeID: "", nodeID: "m1")])
        XCTAssertFalse(empty)
    }

    func testSelectionOutsideTheSeriesOrEmptyIsRefused() async throws {
        for favorites in [[], [member("not-in-series")], [main, main]] {
            do {
                try await makeOrchestrator().saveFavorites(
                    seriesMainUID: main, seriesUIDs: series, favoriteUIDs: favorites)
                XCTFail("invalid selection")
            } catch let error as SeriesDissolutionError {
                XCTAssertEqual(error, .invalidSelection)
            }
        }
    }

    // MARK: Temporary volume read failures

    func testAVolumeReadFailureIsATemporaryFailureNotASharedAlbum() async throws {
        // The volume read fails once, then works again: a retry after the reported failure saves the favorite.
        server.failNextVolumeRead()
        let orchestrator = makeOrchestrator()

        do {
            _ = try await orchestrator.saveFavorites(
                seriesMainUID: main, seriesUIDs: series, favoriteUIDs: [member("m2")])
            XCTFail("the unreadable own volume must fail the operation")
        } catch SeriesDissolutionError.notOwnLibrary {
            XCTFail("a failing volume read is a temporary failure, not proof of a shared album")
        } catch let error as UploadError {
            guard case UploadError.retryableBackend(503, "volume read unavailable") = error else {
                return XCTFail("expected the injected volume read failure, got \(error)")
            }
        }
        XCTAssertTrue(server.uploads.isEmpty, "no photo is copied before the own volume is known")
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
        XCTAssertEqual(
            try journalStore.pendingJournals(), [], "an unreadable own volume leaves no journal behind")

        _ = try await keep("m2")
        XCTAssertEqual(server.uploads.count, 1, "the retry checks the volume again before saving")
        XCTAssertTrue(server.trashListingNodeIDs.isEmpty)
    }

    func testAVolumeReadFailureDoesNotHideSaveFavorites() async throws {
        server.failNextVolumeRead()

        let canSaveFavorites = await makeOrchestrator().canSaveFavorites(seriesUIDs: series)

        XCTAssertTrue(
            canSaveFavorites,
            "an unreadable own volume is no proof of a shared album, so the option stays available")
    }

    func testALastingVolumeReadFailureNeverCopiesAPhoto() async throws {
        server.failNextVolumeRead(times: 100)

        do {
            _ = try await keep("m2")
            XCTFail("a lasting read failure must never report success")
        } catch SeriesDissolutionError.notOwnLibrary {
            XCTFail("a failing volume read is a temporary failure, not proof of a shared album")
        } catch let error as UploadError {
            guard case UploadError.retryableBackend(503, "volume read unavailable") = error else {
                return XCTFail("expected the injected volume read failure, got \(error)")
            }
        }
        XCTAssertTrue(server.uploads.isEmpty)
    }

    func testAClosedSessionStillAnswersCanSaveFavoritesWithFalse() async throws {
        admission.closeAdmission()

        let canSaveFavorites = await makeOrchestrator().canSaveFavorites(seriesUIDs: series)

        XCTAssertFalse(canSaveFavorites, "a closed session must not offer the option")
    }

    func testAnEmptySeriesStaysRefusedAsNotOwnLibrary() async throws {
        let canSaveFavorites = await makeOrchestrator().canSaveFavorites(seriesUIDs: [])
        XCTAssertFalse(canSaveFavorites)

        do {
            _ = try await makeOrchestrator().saveFavorites(
                seriesMainUID: main, seriesUIDs: [], favoriteUIDs: [])
            XCTFail("an empty series must be refused")
        } catch let error as SeriesDissolutionError {
            XCTAssertEqual(error, .notOwnLibrary)
        }
        XCTAssertTrue(server.uploads.isEmpty)
    }

    // MARK: Dedupe collision rule

    func testSeriesMemberRowsNeverCountAsAnExistingCopy() {
        // The favorite's own member row has the same name and content. The standard dedupe would link to it.
        let decision = RelatedPhotoCopyPolicy.decide(
            nameHash: "nh", contentHash: "ch",
            remoteItems: [.init(nameHash: "nh", contentHash: "ch", linkState: .active, linkID: "m2")],
            sourceLinkID: "m2", compoundLinkIDs: ["m1", "m2"], currentClientUID: "me")
        XCTAssertEqual(decision, .upload(replacingDraft: false))
    }

    func testTheMembersOwnRowIsIgnoredEvenWhenTheMembershipIsStale() async throws {
        server.makeStandalone(["m2"])
        let copier = RelatedPhotoCopier(
            uploader: server, duplicateChecker: server, provider: server, tempDirectory: tempDir,
            currentClientUID: "this-installation")
        let copy = try await copier.makeStandaloneCopy(
            sourceUID: member("m2"), source: try await server.source(for: member("m2")), uploadName: "m2.HEIC",
            extraMetadata: [], sourceLinkID: "m2", compoundLinkIDs: [], onProgress: { _ in })
        XCTAssertNotEqual(copy, member("m2"))
        XCTAssertEqual(server.uploads.count, 1)
    }

    func testActiveStandalonePhotoWithTheSameNameAndContentIsAdopted() {
        let decision = RelatedPhotoCopyPolicy.decide(
            nameHash: "nh", contentHash: "ch",
            remoteItems: [
                .init(nameHash: "nh", contentHash: "ch", linkState: .active, linkID: "m2"),
                .init(nameHash: "nh", contentHash: "ch", linkState: .active, linkID: "standalone"),
            ],
            sourceLinkID: "m2", compoundLinkIDs: ["m1", "m2"], currentClientUID: "me")
        XCTAssertEqual(decision, .adopt(remoteLinkID: "standalone"))
    }

    func testOwnDraftIsReplacedAndAForeignDraftBlocks() {
        func decide(clientUID: String?) -> RelatedPhotoCopyPolicy.Decision {
            RelatedPhotoCopyPolicy.decide(
                nameHash: "nh", contentHash: "ch",
                remoteItems: [
                    .init(nameHash: "nh", contentHash: nil, linkState: .draft, linkID: "d", clientUID: clientUID)
                ],
                sourceLinkID: "m1", compoundLinkIDs: ["m1"], currentClientUID: "me")
        }
        XCTAssertEqual(decide(clientUID: "me"), .upload(replacingDraft: true))
        XCTAssertEqual(decide(clientUID: "other-device"), .blockedByForeignDraft)
        XCTAssertEqual(decide(clientUID: nil), .blockedByForeignDraft)
    }

    func testTrashedOrDifferentContentNeverSuppressesTheCopy() {
        let decision = RelatedPhotoCopyPolicy.decide(
            nameHash: "nh", contentHash: "ch",
            remoteItems: [
                .init(nameHash: "nh", contentHash: "ch", linkState: .trashed, linkID: "old"),
                .init(nameHash: "nh", contentHash: "ch", linkState: nil, linkID: "deleted"),
                .init(nameHash: "nh", contentHash: "other", linkState: .active, linkID: "same-name"),
                .init(nameHash: "unrelated", contentHash: "ch", linkState: .active, linkID: "other-name"),
            ],
            sourceLinkID: "m2", compoundLinkIDs: [], currentClientUID: "me")
        XCTAssertEqual(
            decision, .upload(replacingDraft: false),
            "the user keeps this favorite now; an older deletion of an identical file must not remove it")
    }

    func testForeignDraftStopsTheOperationAndKeepsItResumable() async throws {
        server.addRemoteRow(name: "m2.HEIC", contentOf: nil, state: .draft, linkID: "foreign", clientUID: "other")
        do {
            try await keep("m2")
            XCTFail("a foreign draft blocks the name")
        } catch let error as SeriesDissolutionError {
            XCTAssertEqual(error, .blockedByForeignDraft("m2.HEIC"))
        }
        XCTAssertTrue(server.uploads.isEmpty)
        XCTAssertNotNil(try journalStore.journal(forSeries: main))
    }

    /// F14: the blocked-name error names the person's filename, not the corrected upload name. Proton's name
    /// correction trims surrounding whitespace for the upload name, but the message must still show the name
    /// the person's file has, or it shows a different name than any listing does.
    func testAForeignDraftErrorNamesThePersonsFilenameNotTheCorrectedUploadName() async throws {
        server.renameNode("m2", to: "  m2.HEIC  ")
        server.addRemoteRow(name: "m2.HEIC", contentOf: nil, state: .draft, linkID: "foreign", clientUID: "other")
        do {
            try await keep("m2")
            XCTFail("a foreign draft blocks the name")
        } catch let error as SeriesDissolutionError {
            XCTAssertEqual(error, .blockedByForeignDraft("  m2.HEIC  "))
        }
        XCTAssertTrue(server.uploads.isEmpty)
        XCTAssertNotNil(try journalStore.journal(forSeries: main))
    }

    // MARK: Journal store

    func testJournalRoundTripsAndKeepsSeriesApart() throws {
        let other = PhotoUID(volumeID: "own", nodeID: "x1")
        var journal = SeriesDissolutionJournal(
            seriesMainUID: main, seriesUIDs: series, favorites: [.init(memberUID: member("m2"))])
        try journalStore.save(journal)
        try journalStore.save(
            SeriesDissolutionJournal(seriesMainUID: other, seriesUIDs: [other], favorites: [.init(memberUID: other)]))

        journal.favorites[0].copyUID = member("copy")
        journal.phase = .trashingSeries
        try journalStore.save(journal)

        XCTAssertEqual(try journalStore.journal(forSeries: main), journal)
        XCTAssertEqual(try journalStore.pendingJournals().count, 2)
        try journalStore.remove(forSeries: main)
        XCTAssertNil(try journalStore.journal(forSeries: main))
        XCTAssertEqual(try journalStore.pendingJournals().map(\.seriesMainUID), [other])
    }
}

private struct ListedSeries: SeriesDissolutionJournalStore {
    let store: SeriesDissolutionJournalFileStore
    let listed: SeriesDissolutionJournal
    let refusesRemoval: Bool

    func pendingJournals() throws -> [SeriesDissolutionJournal] { [listed] }
    func journal(forSeries mainUID: PhotoUID) throws -> SeriesDissolutionJournal? {
        try store.journal(forSeries: mainUID)
    }
    func save(_ journal: SeriesDissolutionJournal) throws { try store.save(journal) }
    func remove(forSeries mainUID: PhotoUID) throws {
        if refusesRemoval { throw CocoaError(.fileWriteNoPermission) }
        try store.remove(forSeries: mainUID)
    }
}

// MARK: - Fake Proton

/// In-memory burst, duplicate and album operations, including interruptions at the remote boundary.
private final class FakeSeriesServer: SeriesDissolutionRemote, SeriesAlbumCarryOver, PhotoUploading,
    UploadDuplicateChecking, @unchecked Sendable
{
    enum Event: Equatable { case upload, favorite, albumAdd }
    enum Read: Equatable { case roles, favorites }

    private struct Node {
        var name: String
        var bytes: Data
        var state: RemotePhotoDuplicate.LinkState
        var clientUID: String?
        var isCopy: Bool
        /// The main photo of a related photo; nil for a main or a standalone photo.
        var mainNodeID: String?
    }

    let capabilities = UploadBackendCapabilities.sdkUploader
    private let lock = NSLock()
    private let ownVolumeID: String
    private var nodes: [String: Node] = [:]
    private var uploadFailures: [String: Int] = [:]
    private var commitThenFail: [String: Int] = [:]
    private var albumFailures = 0
    private var partialAlbumFailures = 0
    private var albumCancels = Set<String>()
    private var albumCancellationErrors = Set<String>()
    private var cancelsAfterAlbumWrite = Set<String>()
    private var roleReadFailures = 0
    private var albumReadFailures = 0
    private var volumeReadFailures = 0
    private var _uploads: [PhotoUploadRequest] = []
    private var _events: [Event] = []
    private var _reads: [Read] = []
    private var _favorites = Set<String>()
    /// Album memberships of this fake Proton, keyed by album node id, plus the volume the album lives in.
    private var _albums: [String: (volumeID: String, members: Set<String>)] = [:]
    private var cachedAlbums: [String: (volumeID: String, members: Set<String>)]?
    private var _freshAlbumReads: [[PhotoUID]] = []
    private var _cachedAlbumReads: [[PhotoUID]] = []
    /// Links whose state answer carries no Photo role data.
    private var _withheldRoles = Set<String>()
    /// Links whose answer carries no State at all: the role data still names a main photo, but the server did
    /// not report the state, so `RemoteLinkVisibility.isActive` keeps its client default (true).
    private var _omittedStates = Set<String>()
    var onVolumeRead: (() async throws -> Void)?
    var completeAbsence = false
    var omitTrashTimes = false
    var afterAlbum: (() -> Void)?
    var onFavoriteRead: (() -> Void)?
    var omitTags = false
    private var bursts = Set<String>()
    func tagAsBurst(_ id: String) { lock.withLock { _ = bursts.insert(id) } }

    private let seriesMainNodeID: String?

    /// The first node is the main photo of the series; the others are its related photos.
    init(ownVolumeID: String, seriesNodeIDs: [String]) {
        self.ownVolumeID = ownVolumeID
        seriesMainNodeID = seriesNodeIDs.first
        for id in seriesNodeIDs {
            nodes[id] = Node(
                name: "\(id).HEIC", bytes: Data("bytes-of-\(id)".utf8), state: .active, isCopy: false,
                mainNodeID: id == seriesMainNodeID ? nil : seriesMainNodeID)
        }
    }

    var uploads: [PhotoUploadRequest] { lock.withLock { _uploads } }
    var events: [Event] { lock.withLock { _events } }
    var reads: [Read] { lock.withLock { _reads } }
    var freshAlbumReads: [[PhotoUID]] { lock.withLock { _freshAlbumReads } }
    var cachedAlbumReads: [[PhotoUID]] { lock.withLock { _cachedAlbumReads } }
    var activeCopyUIDs: Set<PhotoUID> {
        lock.withLock {
            Set(nodes.filter { $0.value.isCopy && $0.value.state == .active }.map { uid($0.key) })
        }
    }

    /// What Recently Deleted lists: trashed photos without a main photo. A series shows once, as its main photo.
    var trashListingNodeIDs: Set<String> {
        lock.withLock { Set(nodes.filter { $0.value.state == .trashed && $0.value.mainNodeID == nil }.map(\.key)) }
    }

    /// The related photos that the series of `mainNodeID` shows: none while its main photo is not active.
    func activeRelatedNodeIDs(ofMain mainNodeID: String) -> Set<String> {
        lock.withLock {
            guard nodes[mainNodeID]?.state == .active else { return [] }
            return Set(nodes.filter { $0.value.mainNodeID == mainNodeID && $0.value.state == .active }.map(\.key))
        }
    }

    /// A series that the viewer groups by capture time: its burst photos are standalone photos without a main photo.
    func makeStandalone(_ ids: [String]) { lock.withLock { for id in ids { nodes[id]?.mainNodeID = nil } } }
    /// Makes the nodes related photos of `mainNodeID`, for example a second main photo of a chained series.
    func relate(_ ids: [String], toMain mainNodeID: String) {
        lock.withLock { for id in ids { nodes[id]?.mainNodeID = mainNodeID } }
    }
    /// Renames a node, as a person's filename with surrounding whitespace: Proton's name correction trims
    /// that for the upload name, so the node name and the upload name differ.
    func renameNode(_ id: String, to name: String) {
        lock.withLock { nodes[id]?.name = name }
    }

    /// The state answer of these links carries no Photo role data.
    func withholdPhotoRole(_ ids: [String]) { lock.withLock { _withheldRoles = Set(ids) } }
    /// The state answer of these links carries no State: the role data still names a main photo.
    func omitPhotoState(_ ids: [String]) { lock.withLock { _omittedStates = Set(ids) } }
    /// The person deleted the photo for good; the server no longer knows it.
    func deleteForGood(_ id: String) { lock.withLock { nodes[id] = nil } }

    /// The person restores a photo from Recently Deleted. Only the restored node changes its state.
    func restoreFromTrash(_ id: String) { lock.withLock { nodes[id]?.state = .active } }

    func captureTime(of id: String) -> Date {
        Date(timeIntervalSince1970: 1_700_000_000 + Double(id.unicodeScalars.last?.value ?? 0))
    }

    var favoriteNodeIDs: Set<String> { lock.withLock { _favorites } }
    func albumMembers(_ albumID: String) -> Set<String> { lock.withLock { _albums[albumID]?.members ?? [] } }

    func markFavoriteNodeIDs(_ ids: [String]) { lock.withLock { _favorites.formUnion(ids) } }
    func addAlbum(_ albumID: String, volumeID: String, members: [String]) {
        lock.withLock { _albums[albumID] = (volumeID, Set(members)) }
    }
    func cacheAlbumMemberships() { lock.withLock { cachedAlbums = _albums } }
    func failNextAlbumWrite() { lock.withLock { albumFailures = 1 } }
    func failNextAlbumWriteAfterOneAdd() { lock.withLock { partialAlbumFailures = 1 } }
    /// The next write to the album cancels the task that sends it, as a sign-out or a closed screen does. The network
    /// layer reports that cancel as `URLError.cancelled`.
    func cancelDuringAlbumWrite(to albumID: String) { lock.withLock { _ = albumCancels.insert(albumID) } }
    /// The next write to the album ends with `CancellationError` while the task that sends it stays running, as a
    /// cancel inside the SDK does.
    func failAlbumWriteWithCancellation(to albumID: String) {
        lock.withLock { _ = albumCancellationErrors.insert(albumID) }
    }
    /// The next write to the album succeeds, and then the task that sent it is cancelled.
    func cancelAfterAlbumWrite(to albumID: String) { lock.withLock { _ = cancelsAfterAlbumWrite.insert(albumID) } }
    func failNextRoleRead() { lock.withLock { roleReadFailures = 1 } }
    func failNextAlbumRead() { lock.withLock { albumReadFailures = 1 } }
    /// Makes the next `times` reads of the own photos volume fail with a temporary backend error.
    func failNextVolumeRead(times: Int = 1) { lock.withLock { volumeReadFailures = times } }

    func failUploads(named name: String, times: Int) { lock.withLock { uploadFailures[name] = times } }
    func commitThenFailUploads(named name: String, times: Int) { lock.withLock { commitThenFail[name] = times } }
    func markTrashed(_ ids: [String]) { lock.withLock { for id in ids { nodes[id]?.state = .trashed } } }

    func addRemoteRow(
        name: String, contentOf id: String?, state: RemotePhotoDuplicate.LinkState, linkID: String, clientUID: String?
    ) {
        lock.withLock {
            nodes[linkID] = Node(
                name: name, bytes: id.flatMap { nodes[$0]?.bytes } ?? Data(), state: state, clientUID: clientUID,
                isCopy: false)
        }
    }

    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: ownVolumeID, nodeID: id) }

    // SeriesDissolutionRemote

    func ownPhotosVolumeID() async throws -> String {
        try await onVolumeRead?()
        try lock.withLock {
            if volumeReadFailures > 0 {
                volumeReadFailures -= 1
                throw UploadError.retryableBackend(code: 503, message: "volume read unavailable")
            }
        }
        return ownVolumeID
    }

    func source(for member: PhotoUID) async throws -> SeriesMemberSource {
        let node = try lock.withLock { try XCTUnwrap(nodes[member.nodeID]) }
        return SeriesMemberSource(
            filename: node.name,
            mediaType: "image/heic",
            captureTime: captureTime(of: member.nodeID),
            modificationDate: captureTime(of: member.nodeID),
            additionalMetadata: [.init(name: "Camera", utf8JsonValue: Data("{}".utf8))]
        )
    }

    func writeOriginal(
        for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let node = try lock.withLock { try XCTUnwrap(nodes[uid.nodeID]) }
        try node.bytes.write(to: destination)
        onProgress(1)
    }

    func activeUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID> {
        lock.withLock { Set(uids.filter { nodes[$0.nodeID]?.state == .active }) }
    }

    func memberRoles(of uids: [PhotoUID]) async throws -> [PhotoUID: RemoteLinkVisibility] {
        try lock.withLock {
            _reads.append(.roles)
            if roleReadFailures > 0 {
                roleReadFailures -= 1
                throw UploadError.retryableBackend(code: 503, message: "role read unavailable")
            }
        }
        let links = try await linkVisibility(of: uids.map(\.nodeID))
        return Dictionary(uniqueKeysWithValues: uids.compactMap { uid in links[uid.nodeID].map { (uid, $0) } })
    }

    func favoriteUIDs(among uids: [PhotoUID]) async throws -> Set<PhotoUID> {
        onFavoriteRead?()
        return lock.withLock {
            _reads.append(.favorites)
            return Set(uids.filter { _favorites.contains($0.nodeID) })
        }
    }

    func markFavorite(_ uids: [PhotoUID]) async throws {
        lock.withLock {
            _events.append(.favorite)
            _favorites.formUnion(uids.map(\.nodeID))
        }
    }

    // SeriesAlbumCarryOver

    func albums(containing uid: PhotoUID) async throws -> [SeriesAlbumReference] {
        try await albums(containing: [uid])[uid] ?? []
    }

    func albums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        try lock.withLock {
            _cachedAlbumReads.append(uids)
            return try albumMemberships(uids, in: cachedAlbums ?? _albums)
        }
    }

    func currentAlbums(containing uids: [PhotoUID]) async throws -> [PhotoUID: [SeriesAlbumReference]] {
        try lock.withLock {
            _freshAlbumReads.append(uids)
            return try albumMemberships(uids, in: _albums)
        }
    }

    private func albumMemberships(
        _ uids: [PhotoUID], in albums: [String: (volumeID: String, members: Set<String>)]
    ) throws -> [PhotoUID: [SeriesAlbumReference]] {
        if albumReadFailures > 0 {
            albumReadFailures -= 1
            throw UploadError.retryableBackend(code: 503, message: "album read unavailable")
        }
        return Dictionary(
            uids.map { uid in
                let matches = albums.filter { $0.value.members.contains(uid.nodeID) }
                    .map { SeriesAlbumReference(volumeID: $0.value.volumeID, albumID: $0.key) }
                    .sorted { $0.albumID < $1.albumID }
                return (uid, matches)
            }, uniquingKeysWith: { first, _ in first })
    }

    func addPhotos(_ uids: [PhotoUID], toOwnAlbum albumID: String) async throws {
        try lock.withLock {
            if partialAlbumFailures > 0 {
                partialAlbumFailures -= 1
                if let first = uids.first { _albums[albumID]?.members.insert(first.nodeID) }
                throw UploadError.retryableBackend(code: 429, message: "partial album write")
            }
            if albumCancels.remove(albumID) != nil {
                withUnsafeCurrentTask { $0?.cancel() }
                throw URLError(.cancelled)
            }
            if albumCancellationErrors.remove(albumID) != nil { throw CancellationError() }
            if albumFailures > 0 {
                albumFailures -= 1
                throw UploadError.retryableBackend(code: 503, message: "album write unavailable")
            }
            _events.append(.albumAdd)
            _albums[albumID]?.members.formUnion(uids.map(\.nodeID))
            if cancelsAfterAlbumWrite.remove(albumID) != nil { withUnsafeCurrentTask { $0?.cancel() } }
        }
        afterAlbum?()
    }

    // PhotoUploading

    let admission = UploadNetworkAdmission()
    private var _reservedAtUpload: [Bool] = []
    /// For each upload: it started with an active reservation of `admission` that may use expensive networks.
    var reservedAtUpload: [Bool] { lock.withLock { _reservedAtUpload } }

    func reserveNetwork(allowsExpensiveNetwork: Bool) async throws -> UploadNetworkReservation {
        try await admission.reserve(allowsExpensiveNetwork: allowsExpensiveNetwork)
    }

    func upload(
        _ request: PhotoUploadRequest, onProgress: @Sendable @escaping (UploadProgress) -> Void
    ) async throws -> PhotoUID {
        let bytes = try Data(contentsOf: request.fileURL)
        let reserved =
            request.networkReservation.map { $0.isActive && admission.issued($0) && $0.allowsExpensiveNetwork }
            ?? false
        return try lock.withLock {
            _reservedAtUpload.append(reserved)
            _uploads.append(request)
            if let left = uploadFailures[request.name], left > 0 {
                uploadFailures[request.name] = left - 1
                throw UploadError.retryableBackend(code: 503, message: "upload failed")
            }
            let id = "copy-\(_uploads.count)"
            nodes[id] = Node(name: request.name, bytes: bytes, state: .active, isCopy: true)
            _events.append(.upload)
            if let left = commitThenFail[request.name], left > 0 {
                commitThenFail[request.name] = left - 1
                throw CancellationError()
            }
            return uid(id)
        }
    }

    func cancel(token: UUID) async {}

    // UploadDuplicateChecking

    func nameHash(forCorrectedName name: String) async throws -> String { "nh(\(name))" }
    func contentHash(forSHA1Hex sha1Hex: String) async throws -> String { "ch(\(sha1Hex))" }
    func hashKeyEpoch() async throws -> String { "epoch" }
    func relatedPhotoLinkIDs(ofMainLinkID mainLinkID: String) async throws -> Set<String> {
        lock.withLock { Set(nodes.filter { $0.value.mainNodeID == mainLinkID }.map(\.key)) }
    }

    /// The state and main photo of each link that the server knows, as `links/fetch_metadata` reports them.
    func linkVisibility(of linkIDs: [String]) async throws -> [String: RemoteLinkVisibility] {
        lock.withLock {
            var visibility: [String: RemoteLinkVisibility] = [:]
            for id in linkIDs {
                guard let node = nodes[id] else { continue }
                let withheld = _withheldRoles.contains(id)
                // An answer without State keeps the role data: `isActive` falls back to its client default.
                let stateless = _omittedStates.contains(id)
                visibility[id] = RemoteLinkVisibility(
                    isActive: stateless || node.state == .active,
                    mainPhotoLinkID: withheld ? nil : node.mainNodeID,
                    hasExplicitState: !stateless,
                    trashTime: node.state == .trashed && !omitTrashTimes ? 42 : nil,
                    hasExplicitPhotoState: !withheld && !stateless)
            }
            return visibility
        }
    }

    func linkStateSnapshot(of linkIDs: [String]) async throws -> UploadLinkStateSnapshot {
        .init(states: [:], complete: completeAbsence)
    }

    func reviewTags(ofMainLinks linkIDs: [String]) async throws -> [String: Set<Int>]? {
        guard !omitTags else { return nil }
        return lock.withLock {
            Dictionary(
                uniqueKeysWithValues: linkIDs.map { ($0, bursts.contains($0) ? [PhotoTag.bursts.rawValue] : []) })
        }
    }

    func compound(ofMainLink linkID: String) async throws -> UploadRemoteCompound? {
        readCompound(linkID, library: false)
    }

    func libraryCompounds(of mains: [String]) async throws -> [String: UploadCompoundSnapshot] {
        mains.reduce(into: [:]) { result, link in
            let compound = readCompound(link, library: true)
            result[link] = (compound, Set(compound?.related.map(\.linkID) ?? []))
        }
    }

    /// Like the service: a trashed related file makes the answer unusable, except for a photo of the library.
    private func readCompound(_ linkID: String, library: Bool) -> UploadRemoteCompound? {
        lock.withLock {
            func file(_ id: String, _ node: Node) -> UploadRemoteCompound.File {
                .init(
                    linkID: id, contentHash: "ch(\(UploadContentSHA1.hexString(digest: Self.sha1(node.bytes))))",
                    nameHash: "nh(\(node.name))", mimeType: "image/heic")
            }
            guard let main = nodes[linkID], main.mainNodeID == nil, main.state == .active else { return nil }
            let all = nodes.filter { $0.value.mainNodeID == linkID }
            let children = all.filter { $0.value.state == .active }
            guard library || children.count == all.count else { return nil }
            return UploadRemoteCompound(
                main: file(linkID, main), related: children.map { file($0.key, $0.value) },
                tags: bursts.contains(linkID) ? [PhotoTag.bursts.rawValue] : [], externalIdentifier: nil,
                captureDate: nil, modificationDate: nil)
        }
    }

    func findDuplicates(nameHashes: [String]) async throws -> [RemotePhotoDuplicate] {
        lock.withLock {
            nodes.sorted { $0.key < $1.key }.compactMap { id, node in
                guard nameHashes.contains("nh(\(node.name))") else { return nil }
                let sha1 = UploadContentSHA1.hexString(digest: Self.sha1(node.bytes))
                return RemotePhotoDuplicate(
                    nameHash: "nh(\(node.name))",
                    contentHash: node.state == .draft ? nil : "ch(\(sha1))",
                    linkState: node.state,
                    linkID: id,
                    clientUID: node.clientUID
                )
            }
        }
    }

    private static func sha1(_ data: Data) -> Data {
        let accumulator = UploadSHA1Accumulator()
        accumulator.update(data)
        return accumulator.finalizeDigest()
    }
}
