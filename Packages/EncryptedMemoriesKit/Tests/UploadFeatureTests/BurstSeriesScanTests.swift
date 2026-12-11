import Foundation
import Photos
import PhotosCore
import SQLite3
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import UploadCore

/// Scan coverage of a burst series that the default PhotoKit fetch omits completely: a series in
/// which no member is the representative or a user pick returns no asset from
/// `PHAsset.fetchAssets(with:)` while `PHFetchOptions.includeAllBurstAssets` is false (its default),
/// so no member is ever scanned and none of the series' photos reaches the backup queue.
///
/// The fake library below enumerates the way the production `PhotoKitAssetEnumerator` does: which
/// photos the library fetch returns follows the production fetch options
/// (`PhotoKitAssetMapper.scanFetchOptions()`), while the per-series upload plan always plans over
/// every member of the series, like `PhotoKitAssetMapper.burstPlan(withBurstIdentifier:)` does with
/// its own all-burst fetch. With the fix, a series without a representative surfaces through its
/// members: the planner picks one member as the main photo and carries the others as
/// `.burstMember` secondaries; every other member gets a `.burstMainReference` and no queue row of
/// its own.
final class BurstSeriesScanTests: XCTestCase {
    private var directory: URL!
    private var catalog: PhotoLibraryCatalogManifestStore!
    private var queue: UploadBackupSyncQueueManifestStore!
    private var enqueuer: RecordingEnqueuer!

    private let base = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burst-series-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        catalog = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
        queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)))
        let engine = UploadBackupSyncEngine(
            preflight: UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false)),
            queue: queue)
        enqueuer = RecordingEnqueuer(engine: engine)
    }

    override func tearDownWithError() throws {
        queue.close()
        catalog.close()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Fixture

    /// One photo of the fake library, with the PhotoKit burst properties the mapper translates.
    private struct LibPhoto: PhotoKitBurstPhoto {
        var localIdentifier: String
        var burstIdentifier: String?
        var isUserPick: Bool
        var representsBurst: Bool
        var filename: String
        var creationDate: Date
        /// The series that `fetchAssets(withBurstIdentifier:)` returns this photo for when its own
        /// `burstIdentifier` is nil: a photo with burst pick type 0, which Photos shows on its own
        /// (#1625).
        var seriesOfOwnPhoto: String? = nil
        /// A photo without its own burst identifier that Photos still hides as a frame of the collapsed series.
        var hiddenInSeries = false
    }

    /// A photo of series `series` that Photos shows on its own: the series fetch returns it, but its own
    /// `burstIdentifier` is nil.
    private func ownPhoto(
        _ localIdentifier: String, of series: String, filename: String, at offset: Double
    ) -> LibPhoto {
        LibPhoto(
            localIdentifier: localIdentifier, burstIdentifier: nil, isUserPick: false, representsBurst: false,
            filename: filename, creationDate: base.addingTimeInterval(offset), seriesOfOwnPhoto: series)
    }

    /// A series of four photos without a representative and without a user pick (the gap), a
    /// covered series with a representative, and one plain photo.
    private func library() -> [LibPhoto] {
        var photos: [LibPhoto] = []
        for index in 1...4 {
            photos.append(
                LibPhoto(
                    localIdentifier: "omit-\(index)", burstIdentifier: "B-OMIT", isUserPick: false,
                    representsBurst: false, filename: String(format: "IMG_%04d.jpg", index),
                    creationDate: base.addingTimeInterval(Double(index))))
        }
        photos.append(
            LibPhoto(
                localIdentifier: "cov-rep", burstIdentifier: "B-COV", isUserPick: false,
                representsBurst: true, filename: "IMG_1000.jpg", creationDate: base.addingTimeInterval(100)))
        for index in 1...3 {
            photos.append(
                LibPhoto(
                    localIdentifier: "cov-\(index)", burstIdentifier: "B-COV", isUserPick: false,
                    representsBurst: false, filename: String(format: "IMG_%04d.jpg", 1000 + index),
                    creationDate: base.addingTimeInterval(100 + Double(index))))
        }
        photos.append(
            LibPhoto(
                localIdentifier: "plain-1", burstIdentifier: nil, isUserPick: false, representsBurst: false,
                filename: "IMG_2000.jpg", creationDate: base.addingTimeInterval(200)))
        return photos
    }

    private var allIdentifiers: [String] {
        ["omit-1", "omit-2", "omit-3", "omit-4", "cov-rep", "cov-1", "cov-2", "cov-3", "plain-1"]
    }

    private var memberIdentifiers: [String] {
        ["omit-2", "omit-3", "omit-4", "cov-1", "cov-2", "cov-3"]
    }

    /// The same library without the omitted series: only a covered series and a plain photo.
    private func libraryWithoutOmittedSeries() -> [LibPhoto] {
        library().filter { !$0.localIdentifier.hasPrefix("omit-") }
    }

    /// Runs one full library scan with `enumerator`.
    private func fullScan(_ enumerator: FakeBurstLibraryEnumerator) async throws {
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        _ = try await sync.run(engine: enqueuer, identifiers: nil)
    }

    /// The first pass of a fresh store with the current fetch: it records the re-scan marker and
    /// completes the first full scan, so a later targeted pass runs no full scan that would re-read
    /// every main on its own.
    private func firstPass(_ enumerator: FakeBurstLibraryEnumerator) async throws {
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertTrue(catalog.hasBurstSeriesRescanMarker())
    }

    /// A scan that completed before the fetch included all burst assets: the catalog is complete
    /// (`completed_full_scan=1`) but the re-scan trigger marker is absent, exactly like a library
    /// scanned by an earlier build. `run(identifiers:)` does not fire the trigger, only `runPass` does.
    private func completeScanWithEarlierFetch() async throws {
        try await fullScan(FakeBurstLibraryEnumerator(photos: library(), fetchIncludesAllBurstAssets: false))
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertFalse(catalog.hasBurstSeriesRescanMarker())
    }

    private func emptyChanges() -> PhotoLibraryChangeMonitor.ChangeSet {
        PhotoLibraryChangeMonitor.ChangeSet(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: false)
    }

    private func queueRows(for identifiers: [String]) throws -> [UploadBackupQueueRowState] {
        try queue.decisionRows(kind: .photoLibraryAsset, identifiers: Set(identifiers))
    }

    private func burstMemberCount(_ localIdentifier: String) throws -> Int {
        let entry = try XCTUnwrap(catalog.entry(for: localIdentifier))
        return entry.resources.filter { $0.role == PhotoBackupAssetInfo.Resource.Role.burstMember.rawValue }.count
    }

    private func burstMainReference(_ localIdentifier: String) throws -> String? {
        let entry = try XCTUnwrap(catalog.entry(for: localIdentifier))
        return entry.resources
            .filter { $0.role == PhotoBackupAssetInfo.Resource.Role.burstMainReference.rawValue }
            .map(\.originalFilename).first
    }

    /// A full scan reports each page that it wrote to the catalog: a photo whose queue row came before its catalog row
    /// shows during the scan, not only at its end. The library change follows once, at the end.
    func testAFullScanReportsEachWrittenPage() async throws {
        let store = try XCTUnwrap(catalog)
        let pages = CatalogCountReports()
        let libraryChanges = CatalogCountReports()
        let sync = PhotoLibraryCatalogSync(
            store: store, enumerator: FakeBurstLibraryEnumerator(photos: library()), chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer, changes: emptyChanges(), onLibraryChange: { libraryChanges.append(store.count() ?? -1) },
            onCatalogPageWritten: { pages.append(store.count() ?? -1) }, commitChanges: {})

        let counts = pages.values
        XCTAssertGreaterThan(counts.count, 1, "one report per page")
        XCTAssertGreaterThan(counts.first ?? 0, 0, "the first report follows the first page's catalog write")
        XCTAssertEqual(counts, counts.sorted())
        XCTAssertEqual(libraryChanges.values.count, 1, "the excluded list is read once, at the end of the scan")
    }

    private final class CatalogCountReports: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [Int] = []
        var values: [Int] { lock.withLock { counts } }
        func append(_ count: Int) { lock.withLock { counts.append(count) } }
    }

    // MARK: (a) A series without a representative yields one main row with N burstMember secondaries

    func testSeriesWithoutRepresentativeYieldsOneMainRowWithAllMembersAsSecondaries() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await fullScan(enumerator)

        // Exactly one queue row per series main plus one for the plain photo; no member has a row.
        XCTAssertEqual(try queue.count(), 3)
        let rows = try queueRows(for: allIdentifiers)
        XCTAssertEqual(Set(rows.map { $0.source.identifier }), ["omit-1", "cov-rep", "plain-1"])

        // The omitted series' main is its earliest photo; its row carries the three other members
        // as burstMember secondaries (primary + 3 members = 4 resources).
        let mainCandidates = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }
        XCTAssertEqual(mainCandidates.count, 1)
        XCTAssertEqual(mainCandidates.first?.snapshot.resourceCount, 4)
        XCTAssertEqual(try burstMemberCount("omit-1"), 3)
        XCTAssertEqual(try queueRows(for: ["omit-1"]).first?.revision, mainCandidates.first?.snapshot.revision)

        // The covered series is planned exactly as before: representative as main, three members.
        XCTAssertEqual(enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-rep" }.count, 1)
        XCTAssertEqual(try burstMemberCount("cov-rep"), 3)
    }

    // MARK: (b) A series with a representative is unchanged by the wider fetch

    func testCoveredSeriesKeepsItsRowsAndRevisionWhenTheFetchStartsReturningMembers() async throws {
        // Phase 1, an earlier build: the default fetch returns only the representative and the user
        // picks, so the omitted series surfaces no asset at all.
        let earlier = FakeBurstLibraryEnumerator(photos: library(), fetchIncludesAllBurstAssets: false)
        try await fullScan(earlier)
        XCTAssertEqual(try queue.count(), 2)
        let coveredRowBefore = try XCTUnwrap(queueRows(for: ["cov-rep"]).first)
        let coveredEntryBefore = try XCTUnwrap(catalog.entry(for: "cov-rep"))

        // Phase 2, this build: the production fetch options return every member of every series.
        let current = FakeBurstLibraryEnumerator(photos: library())
        try await fullScan(current)

        // The covered series is not re-queued: same queue row, same revision, same catalog entry.
        XCTAssertEqual(try queue.count(), 3, "only the newly visible series gains a row")
        let coveredRowAfter = try XCTUnwrap(queueRows(for: ["cov-rep"]).first)
        XCTAssertEqual(coveredRowAfter.revision, coveredRowBefore.revision)
        XCTAssertEqual(coveredRowAfter.state, coveredRowBefore.state)
        let coveredEntryAfter = try XCTUnwrap(catalog.entry(for: "cov-rep"))
        XCTAssertEqual(coveredEntryAfter.contentFingerprint, coveredEntryBefore.contentFingerprint)
        XCTAssertEqual(coveredEntryAfter.metadataRevision, coveredEntryBefore.metadataRevision)
        XCTAssertEqual(coveredEntryAfter.resources, coveredEntryBefore.resources)
        XCTAssertEqual(
            enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-rep" }.count, 1,
            "the covered main must not be enqueued again by the wider fetch")

        // Its members are now enumerated, but each carries only a burstMainReference.
        for member in ["cov-1", "cov-2", "cov-3"] {
            XCTAssertEqual(try burstMainReference(member), "cov-rep")
            XCTAssertTrue(try queueRows(for: [member]).isEmpty)
        }
    }

    // MARK: (c) A member of a covered series gets no queue row

    func testMemberOfACoveredSeriesGetsNoQueueRowAndNeverUploadsTwice() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await fullScan(enumerator)

        XCTAssertTrue(try queueRows(for: memberIdentifiers).isEmpty, "no member has a queue row")
        XCTAssertTrue(enqueuer.candidates.filter { memberIdentifiers.contains($0.snapshot.source.identifier) }.isEmpty)
        for member in memberIdentifiers {
            XCTAssertEqual(try burstMainReference(member), member.hasPrefix("cov") ? "cov-rep" : "omit-1")
            XCTAssertEqual(try burstMemberCount(member), 0)
        }
        // One row per main, none duplicated.
        XCTAssertEqual(try queue.count(), 3)
        for main in ["omit-1", "cov-rep", "plain-1"] {
            XCTAssertEqual(try queueRows(for: [main]).count, 1)
        }
    }

    // MARK: (d) The change monitor sees a new member of an omitted series

    func testNewMemberOfAnOmittedSeriesIsSeenPlannedAndCarriedByItsMain() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        XCTAssertEqual(try queue.count(), 3)
        let mainRowBefore = try XCTUnwrap(queueRows(for: ["omit-1"]).first)

        // A fifth photo joins the omitted series. Photos reports only the new photo, not the main
        // whose member list it changes (#1624).
        enumerator.add(newOmittedMember())
        let changes = PhotoLibraryChangeMonitor.ChangeSet(
            changedIdentifiers: ["omit-5"], deletedIdentifiers: [], requiresFullRescan: false)
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: changes, commitChanges: {})

        try assertNewMemberIsCarriedByItsMain(previousMainRevision: mainRowBefore.revision)
    }

    // MARK: (d2)-(d5) The targeted scan re-reads the main of a changed series photo (#1624)

    /// (d2) A deleted series photo shrinks its main's member list, although only the deleted photo is
    /// reported: its stored row names the main.
    func testDeletedMemberShrinksItsMainWhenOnlyTheMemberIsReported() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        let mainRowBefore = try XCTUnwrap(queueRows(for: ["omit-1"]).first)
        enqueuer.reset()

        enumerator.remove("omit-4")
        let changes = PhotoLibraryChangeMonitor.ChangeSet(
            changedIdentifiers: [], deletedIdentifiers: ["omit-4"], requiresFullRescan: false)
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: changes, commitChanges: {})

        XCTAssertEqual(try catalog.entry(for: "omit-4")?.isRemoved, true)
        let mainCandidates = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }
        XCTAssertEqual(mainCandidates.count, 1, "the main is re-enqueued once with its shorter member list")
        XCTAssertEqual(mainCandidates.first?.snapshot.resourceCount, 3, "primary + 2 remaining members")
        XCTAssertNotEqual(mainCandidates.first?.snapshot.revision, mainRowBefore.revision)
        XCTAssertEqual(try burstMemberCount("omit-1"), 2)
        XCTAssertEqual(enqueuer.candidates.count, 1, "nothing else is enqueued")
    }

    /// (d3) A change of a series photo whose series keeps its members re-reads the main, which stays
    /// unchanged and enqueues nothing. A photo outside a series reads no other photo.
    func testChangeOfASeriesPhotoInAnUnchangedSeriesEnqueuesNothing() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        let mainRowBefore = try XCTUnwrap(queueRows(for: ["cov-rep"]).first)
        let mainEntryBefore = try XCTUnwrap(catalog.entry(for: "cov-rep"))
        let queueBefore = try queue.count()
        enqueuer.reset()
        enumerator.resetLookups()

        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: ["cov-2"], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})

        XCTAssertEqual(enumerator.lookups, [["cov-2"], ["cov-rep"]], "the main is read once more")
        XCTAssertTrue(enqueuer.candidates.isEmpty, "an unchanged series enqueues nothing")
        XCTAssertEqual(try queue.count(), queueBefore)
        let mainRowAfter = try XCTUnwrap(queueRows(for: ["cov-rep"]).first)
        XCTAssertEqual(mainRowAfter.revision, mainRowBefore.revision)
        XCTAssertEqual(mainRowAfter.state, mainRowBefore.state)
        let mainEntryAfter = try XCTUnwrap(catalog.entry(for: "cov-rep"))
        XCTAssertEqual(mainEntryAfter.metadataRevision, mainEntryBefore.metadataRevision)
        XCTAssertEqual(mainEntryAfter.contentFingerprint, mainEntryBefore.contentFingerprint)

        enumerator.resetLookups()
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: ["plain-1"], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})
        XCTAssertEqual(enumerator.lookups, [["plain-1"]], "a photo outside a series reads no main")
        XCTAssertTrue(enqueuer.candidates.isEmpty)
    }

    /// (d4) A main whose backup ended because Photos no longer had its file is not reopened by a
    /// change of a member that leaves the series as it is.
    func testMemberChangeDoesNotReopenAMainThatEndedWithAMissingSource() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        let mainRow = try XCTUnwrap(queueRows(for: ["cov-rep"]).first)
        XCTAssertTrue(
            queue.updateState(
                source: mainRow.source, revision: mainRow.revision, state: .sourceMissing, attempts: 1,
                lastError: nil, updatedAt: base))
        enqueuer.reset()

        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: ["cov-1"], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})

        XCTAssertEqual(try queueRows(for: ["cov-rep"]).first?.state, .sourceMissing)
        XCTAssertTrue(enqueuer.candidates.isEmpty)
    }

    /// (d5) A main that the library no longer returns when it is read once more is not marked
    /// removed by that read: only its own change or a full scan removes it.
    func testMainMissingFromTheExtraReadIsNotMarkedRemoved() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        let mainRowBefore = try XCTUnwrap(queueRows(for: ["omit-1"]).first)
        enqueuer.reset()

        enumerator.add(newOmittedMember())
        enumerator.hideFromLookup("omit-1")
        let removals = RemovalLog()
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 2,
            onRemoved: { identifiers in removals.record(identifiers) })
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: ["omit-5"], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})

        XCTAssertTrue(enumerator.lookups.contains(["omit-1"]), "the extra read asked for the main")
        XCTAssertEqual(try catalog.entry(for: "omit-1")?.isRemoved, false)
        XCTAssertTrue(removals.identifiers.isEmpty, "no queue work is cancelled for the main")
        XCTAssertEqual(try queueRows(for: ["omit-1"]).first?.revision, mainRowBefore.revision)
        XCTAssertEqual(try burstMainReference("omit-5"), "omit-1")
        XCTAssertTrue(enqueuer.candidates.isEmpty)
    }

    /// (d6) End to end through the change monitor: Photos reports the insert of a series photo only,
    /// and the pass that the monitor's change set drives re-plans the series main.
    func testChangeMonitorInsertOfAMemberOnlyReplansTheMain() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        let mainRowBefore = try XCTUnwrap(queueRows(for: ["omit-1"]).first)

        // The monitor observes the scan fetch, which contains every series photo, so Photos lists the
        // new member among the inserted objects of that fetch.
        XCTAssertTrue(PhotoKitAssetMapper.scanFetchOptions().includeAllBurstAssets)
        let probe = PhotoChangeOperationsProbe()
        probe.reportedChanges = ["omit-5"]
        let monitor = PhotoLibraryChangeMonitor(
            tokenURL: directory.appendingPathComponent("token"), operations: probe.operations)
        let subscription = monitor.subscribe {}
        defer { subscription.cancel() }
        await changeCondition { probe.registeredCount == 1 }
        enumerator.add(newOmittedMember())
        probe.emit()

        // The change set as `prepareChanges` builds it when the persistent history adds nothing.
        let live = monitor.liveChangeSnapshot()
        XCTAssertEqual(live.changedIdentifiers, ["omit-5"])
        let changes = PhotoLibraryChangeMonitor.ChangeSet(
            changedIdentifiers: Array(live.changedIdentifiers), deletedIdentifiers: Array(live.deletedIdentifiers),
            requiresFullRescan: live.requiresFullRescan)
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: changes, commitChanges: {})

        try assertNewMemberIsCarriedByItsMain(previousMainRevision: mainRowBefore.revision)
    }

    /// (d7) A deleted main: Photos reports only the main. Its surviving photos name it in their stored
    /// rows, so they are read once more. This series has no pick and no representative, so the planner
    /// makes the earliest of them the main.
    func testDeletedMainReplansTheSeriesFromItsSurvivingPhotos() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        enqueuer.reset()
        enumerator.resetLookups()

        enumerator.remove("omit-1")
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: [], deletedIdentifiers: ["omit-1"], requiresFullRescan: false),
            commitChanges: {})

        XCTAssertEqual(enumerator.lookups, [["omit-1"], ["omit-2", "omit-3", "omit-4"]])
        XCTAssertEqual(try catalog.entry(for: "omit-1")?.isRemoved, true)
        let newMain = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-2" }
        XCTAssertEqual(newMain.count, 1, "the earliest surviving photo is queued as the new main")
        XCTAssertEqual(newMain.first?.snapshot.resourceCount, 3, "primary + 2 remaining members")
        XCTAssertEqual(try burstMemberCount("omit-2"), 2)
        XCTAssertEqual(try burstMainReference("omit-3"), "omit-2")
        XCTAssertEqual(try burstMainReference("omit-4"), "omit-2")
        XCTAssertEqual(enqueuer.candidates.count, 1, "the members get no queue row of their own")
    }

    /// (d8) A new pick makes a member the main. Photos reports only the picked photo, which is queued as the
    /// new main; its former main and the other photos are read once more and name the new main.
    func testNewPickMakesTheFormerMainAndItsPhotosMembersOfTheNewMain() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        XCTAssertEqual(try burstMemberCount("cov-rep"), 3)
        enqueuer.reset()

        enumerator.pick("cov-2")
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: ["cov-2"], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})

        let newMain = enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-2" }
        XCTAssertEqual(newMain.count, 1)
        XCTAssertEqual(newMain.first?.snapshot.resourceCount, 4, "primary + 3 members")
        XCTAssertEqual(try burstMemberCount("cov-rep"), 0, "the former main loses its member list")
        for photo in ["cov-rep", "cov-1", "cov-3"] {
            XCTAssertEqual(try burstMainReference(photo), "cov-2")
        }
        XCTAssertEqual(enqueuer.candidates.count, 1, "the former main is not queued again")
    }

    /// (d8b) A removed pick makes the picked main a member again. Photos reports only that photo; the
    /// representative becomes the main, and the other photos, which named the former main, name it.
    func testRemovedPickMakesTheFormerMainAndItsPhotosMembersOfTheNewMain() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        enumerator.pick("cov-2")
        try await firstPass(enumerator)
        XCTAssertEqual(try burstMemberCount("cov-2"), 3)
        XCTAssertEqual(try burstMainReference("cov-1"), "cov-2")
        enqueuer.reset()

        enumerator.pick("cov-2", false)
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: ["cov-2"], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})

        let newMain = enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-rep" }
        XCTAssertEqual(newMain.count, 1, "the representative is queued as the main")
        XCTAssertEqual(newMain.first?.snapshot.resourceCount, 4, "primary + 3 members")
        XCTAssertEqual(try burstMemberCount("cov-2"), 0, "the former main loses its member list")
        for photo in ["cov-1", "cov-2", "cov-3"] {
            XCTAssertEqual(try burstMainReference(photo), "cov-rep")
        }
        XCTAssertEqual(enqueuer.candidates.count, 1)
    }

    /// (d7b) The new main of a series whose main was deleted follows the planner: the person's pick
    /// first, then the representative, then the earliest photo. Here the pick is neither of the others.
    func testDeletedMainHandsTheSeriesToTheRemainingPick() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        enumerator.pick("cov-1")
        enumerator.pick("cov-3")
        try await firstPass(enumerator)
        XCTAssertEqual(try burstMemberCount("cov-1"), 3, "the earlier pick is the main")
        enqueuer.reset()

        enumerator.remove("cov-1")
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: [], deletedIdentifiers: ["cov-1"], requiresFullRescan: false),
            commitChanges: {})

        XCTAssertEqual(
            enqueuer.candidates.map(\.snapshot.source.identifier), ["cov-3"],
            "the remaining pick wins over the representative and the earliest photo")
        XCTAssertEqual(try burstMemberCount("cov-3"), 2)
        for photo in ["cov-rep", "cov-2"] {
            XCTAssertEqual(try burstMainReference(photo), "cov-3")
        }
    }

    /// (d9) A deleted photo whose stored row cannot be decoded names no main: the pass still removes it, and
    /// its series keeps the stored plan until a full scan.
    func testDeletedPhotoWithAnUndecodableRowIsRemovedWithoutReplanningItsSeries() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        enqueuer.reset()
        let connection = try storeConnection(catalog as PhotoLibraryCatalogManifestStore)
        let sql = "UPDATE photo_catalog SET resources_json='!' WHERE local_id='omit-4';"
        XCTAssertEqual(connection.withLock { sqlite3_exec(connection.database, sql, nil, nil, nil) }, SQLITE_OK)

        enumerator.remove("omit-4")
        let removals = RemovalLog()
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 2,
            onRemoved: { identifiers in removals.record(identifiers) })
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: [], deletedIdentifiers: ["omit-4"], requiresFullRescan: false),
            commitChanges: {})

        XCTAssertEqual(removals.identifiers, ["omit-4"])
        let presence = catalog.presence(for: ["omit-4"])
        XCTAssertTrue(presence.present.isEmpty && presence.unknown.isEmpty, "the row is marked removed")
        XCTAssertTrue(enqueuer.candidates.isEmpty, "the main stays as stored")
        XCTAssertEqual(try burstMemberCount("omit-1"), 3)
    }

    /// (d10) A stored row that cannot be read stops the pass before anything is marked removed, so the
    /// next pass reads the same change again.
    func testFailedStoredRowReadStopsThePassBeforeTheRemoval() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        enumerator.remove("omit-4")
        let removals = RemovalLog()
        let sync = PhotoLibraryCatalogSync(
            store: TriggerCatalog(inner: catalog, failingEntryReads: ["omit-4"]), enumerator: enumerator,
            chunkSize: 2, onRemoved: { identifiers in removals.record(identifiers) })
        do {
            try await sync.runPass(
                engine: enqueuer,
                changes: .init(changedIdentifiers: [], deletedIdentifiers: ["omit-4"], requiresFullRescan: false),
                commitChanges: { XCTFail("the change must stay owed") })
            XCTFail("a failed read must stop the pass")
        } catch let error as PhotoLibraryCatalogSyncError {
            XCTAssertEqual(error, .localStateUnavailable)
        }
        XCTAssertEqual(try catalog.entry(for: "omit-4")?.isRemoved, false)
        XCTAssertTrue(removals.identifiers.isEmpty)
    }

    /// (d11) An unknown answer for the surviving photos of a deleted main stops the pass before its token
    /// moves; the next pass with the same change re-plans the series.
    func testUnknownSurvivingPhotosStopThePassAndTheNextPassReplans() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await firstPass(enumerator)
        enqueuer.reset()
        enumerator.remove("omit-1")
        let changes = PhotoLibraryChangeMonitor.ChangeSet(
            changedIdentifiers: [], deletedIdentifiers: ["omit-1"], requiresFullRescan: false)
        let failing = PhotoLibraryCatalogSync(
            store: TriggerCatalog(inner: catalog, failsNamingQuery: true), enumerator: enumerator, chunkSize: 2)
        do {
            try await failing.runPass(
                engine: enqueuer, changes: changes, commitChanges: { XCTFail("the change must stay owed") })
            XCTFail("an unknown answer must stop the pass")
        } catch let error as PhotoLibraryCatalogSyncError {
            XCTAssertEqual(error, .localStateUnavailable)
        }
        XCTAssertTrue(enqueuer.candidates.isEmpty)

        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: changes, commitChanges: {})
        XCTAssertEqual(enqueuer.candidates.map(\.snapshot.source.identifier), ["omit-2"])
    }

    private func newOmittedMember() -> LibPhoto {
        LibPhoto(
            localIdentifier: "omit-5", burstIdentifier: "B-OMIT", isUserPick: false,
            representsBurst: false, filename: "IMG_0005.jpg", creationDate: base.addingTimeInterval(5))
    }

    /// The new member is catalogued with no queue row of its own, and the main re-enqueues once more
    /// with it among its secondaries: 4 members + primary = 5 resources.
    private func assertNewMemberIsCarriedByItsMain(
        previousMainRevision: UploadBackupRevision, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let newMember = try XCTUnwrap(catalog.entry(for: "omit-5"), file: file, line: line)
        XCTAssertFalse(
            newMember.isRemoved, "a member the fetch returns must not be marked removed", file: file, line: line)
        XCTAssertEqual(try burstMainReference("omit-5"), "omit-1", file: file, line: line)
        XCTAssertTrue(try queueRows(for: ["omit-5"]).isEmpty, file: file, line: line)
        let mainCandidates = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }
        XCTAssertEqual(mainCandidates.count, 2, "the main is re-enqueued exactly once more", file: file, line: line)
        XCTAssertEqual(mainCandidates.last?.snapshot.resourceCount, 5, file: file, line: line)
        XCTAssertNotEqual(mainCandidates.last?.snapshot.revision, previousMainRevision, file: file, line: line)
        XCTAssertEqual(try burstMemberCount("omit-1"), 4, file: file, line: line)
        XCTAssertEqual(
            try queueRows(for: ["omit-1"]).count, 2, "the new revision joins the earlier one", file: file, line: line)
    }

    // MARK: (e)-(h) The one-time re-scan trigger for a catalog that completed a scan before the fix

    /// (e) A catalog with completed_full_scan=1 and no changed identifiers still owes one full scan
    /// once: the next runPass finds the omitted series and enqueues exactly its main row.
    func testCompletedCatalogWithoutChangesOwesOneFullScanAndFindsTheOmittedSeries() async throws {
        try await completeScanWithEarlierFetch()
        XCTAssertEqual(try queue.count(), 2, "the earlier scan queued only the covered main and the plain photo")
        enqueuer.reset()

        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})

        let rows = try queueRows(for: allIdentifiers)
        XCTAssertEqual(Set(rows.map { $0.source.identifier }), ["omit-1", "cov-rep", "plain-1"])
        let mainCandidates = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }
        XCTAssertEqual(mainCandidates.count, 1, "the owed scan enqueues the omitted series' main exactly once")
        XCTAssertEqual(mainCandidates.first?.snapshot.resourceCount, 4)
        XCTAssertEqual(try burstMemberCount("omit-1"), 3)
        XCTAssertTrue(catalog.hasBurstSeriesRescanMarker(), "the trigger marker is recorded")
        XCTAssertTrue(catalog.hasCompletedFullScan(), "the owed scan completed")
        // The covered series was not re-queued by the wider scan.
        XCTAssertTrue(enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-rep" }.isEmpty)
    }

    /// (f) The pass after the triggered scan runs no second full scan.
    func testSecondPassAfterTheTriggeredScanDoesNotScanAgain() async throws {
        try await completeScanWithEarlierFetch()
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})
        XCTAssertTrue(catalog.hasBurstSeriesRescanMarker())
        let readsAfterFirstPass = enumerator.readCount
        let queueAfterFirstPass = try queue.count()
        XCTAssertGreaterThan(readsAfterFirstPass, 0, "the first pass ran the owed full scan")
        enqueuer.reset()

        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})

        XCTAssertEqual(enumerator.readCount, readsAfterFirstPass, "the second pass must not run another full scan")
        XCTAssertEqual(try queue.count(), queueAfterFirstPass)
        XCTAssertTrue(enqueuer.candidates.isEmpty, "nothing is enqueued again")
    }

    /// (g) A library without an omitted series: the trigger scans once, enqueues nothing, sets the marker.
    func testTriggerOnALibraryWithoutOmittedSeriesScansOnceAndEnqueuesNothing() async throws {
        let photos = libraryWithoutOmittedSeries()
        try await fullScan(FakeBurstLibraryEnumerator(photos: photos, fetchIncludesAllBurstAssets: false))
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertFalse(catalog.hasBurstSeriesRescanMarker())
        let queueAfterEarlierScan = try queue.count()
        enqueuer.reset()

        let enumerator = FakeBurstLibraryEnumerator(photos: photos)
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})

        XCTAssertGreaterThan(enumerator.readCount, 0, "the trigger ran one full scan")
        XCTAssertEqual(try queue.count(), queueAfterEarlierScan, "an unchanged library enqueues nothing")
        XCTAssertTrue(enqueuer.candidates.isEmpty)
        XCTAssertTrue(catalog.hasBurstSeriesRescanMarker())

        let readsAfterFirstPass = enumerator.readCount
        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})
        XCTAssertEqual(enumerator.readCount, readsAfterFirstPass, "the marker prevents a second scan")
    }

    /// (h) A trigger write that fails persists nothing, so the next pass fires the trigger again and
    /// the owed scan still finds the omitted series.
    func testInterruptedTriggerWriteStaysOwedAndFiresAgainOnTheNextPass() async throws {
        try await completeScanWithEarlierFetch()
        let failingStore = TriggerCatalog(inner: catalog, failOwedOnce: true)
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        let sync = PhotoLibraryCatalogSync(store: failingStore, enumerator: enumerator, chunkSize: 2)

        do {
            try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})
            XCTFail("a failed trigger write must stop the pass")
        } catch is PhotoLibraryCatalogSyncError {
            // expected: the trigger could not be persisted
        }
        XCTAssertFalse(catalog.hasBurstSeriesRescanMarker(), "a failed trigger write must persist no marker")
        XCTAssertTrue(catalog.hasCompletedFullScan(), "nothing was owed by the failed write")

        enqueuer.reset()
        let readsBefore = enumerator.readCount
        let retry = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await retry.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})

        XCTAssertGreaterThan(enumerator.readCount, readsBefore, "the re-fired trigger ran the owed full scan")
        XCTAssertEqual(
            enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }.count, 1)
        XCTAssertTrue(catalog.hasBurstSeriesRescanMarker())
        XCTAssertTrue(catalog.hasCompletedFullScan())
    }

    /// (i) An interrupted scan epoch that an earlier build started (old-fetch snapshot + cursor,
    /// completed_full_scan=0, no marker) is discarded by the trigger and rebuilt with the new fetch,
    /// so the omitted series is found.
    func testInterruptedOldEpochIsDiscardedAndRebuiltWithTheNewFetch() async throws {
        let old = FakeBurstLibraryEnumerator(photos: library(), fetchIncludesAllBurstAssets: false)
        old.throwAfter = 1
        let setup = PhotoLibraryCatalogSync(store: catalog, enumerator: old, chunkSize: 2)
        do {
            _ = try await setup.run(engine: enqueuer, identifiers: nil)
            XCTFail("the interrupted scan should have thrown")
        } catch is CancellationError {
            // expected: the metadata pass stopped mid-epoch
        }
        XCTAssertFalse(catalog.hasCompletedFullScan(), "the interrupted epoch is not completed")
        XCTAssertNotNil(try catalog.fullScanProgress(), "the old epoch's snapshot and cursor persist")
        XCTAssertFalse(catalog.hasBurstSeriesRescanMarker())

        enqueuer.reset()
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})

        XCTAssertEqual(
            enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }.count, 1,
            "the rebuilt snapshot with the new fetch finds the omitted series' main")
        XCTAssertEqual(try burstMemberCount("omit-1"), 3)
        XCTAssertTrue(catalog.hasBurstSeriesRescanMarker())
        XCTAssertTrue(catalog.hasCompletedFullScan())
    }

    /// (j) A fresh store (no progress, no completed scan) records only the marker and runs exactly one
    /// first scan.
    func testFreshStoreRecordsOnlyTheMarkerAndRunsOneFirstScan() async throws {
        XCTAssertFalse(catalog.hasCompletedFullScan())
        XCTAssertFalse(catalog.hasBurstSeriesRescanMarker())
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)

        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})

        XCTAssertTrue(catalog.hasBurstSeriesRescanMarker(), "the fresh store consumed the trigger")
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertEqual(enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }.count, 1)
        let readsAfterFirstPass = enumerator.readCount
        XCTAssertGreaterThan(readsAfterFirstPass, 0)

        try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})
        XCTAssertEqual(enumerator.readCount, readsAfterFirstPass, "no second scan on a fresh store")
    }

    /// A conformance that reports the marker absent but does not implement the trigger writers fails
    /// closed: the protocol defaults do not report success and the pass stops instead of skipping the
    /// owed scan.
    func testAConformanceWithoutTheTriggerWritersFailsClosed() async throws {
        try await completeScanWithEarlierFetch()
        let markerAbsent = MarkerAbsentCatalog(inner: catalog)
        XCTAssertFalse(markerAbsent.markBurstSeriesRescanOwed(), "the default writer must not report success")
        XCTAssertFalse(markerAbsent.markBurstSeriesRescanOwedDiscardingProgress())
        XCTAssertFalse(markerAbsent.recordBurstSeriesRescanMarker())

        let sync = PhotoLibraryCatalogSync(
            store: markerAbsent, enumerator: FakeBurstLibraryEnumerator(photos: library()), chunkSize: 2)
        do {
            try await sync.runPass(engine: enqueuer, changes: emptyChanges(), commitChanges: {})
            XCTFail("a store that cannot persist the trigger must stop the pass")
        } catch is PhotoLibraryCatalogSyncError {
            // expected: fail closed
        }
    }

    // MARK: (k) Photos of a series that Photos shows on their own (#1625)

    /// (k1) The series fetch also returns a photo whose own burst identifier is nil (pick type 0). That photo
    /// backs up once, on its own; the main does not carry it as a member.
    func testAPhotoWithoutItsOwnSeriesIdentifierBacksUpOnceOnItsOwn() async throws {
        let photos =
            libraryWithoutOmittedSeries() + [ownPhoto("cov-own", of: "B-COV", filename: "IMG_1099.jpg", at: 102.5)]
        try await fullScan(FakeBurstLibraryEnumerator(photos: photos))

        let main = enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-rep" }
        XCTAssertEqual(main.count, 1)
        XCTAssertEqual(main.first?.snapshot.resourceCount, 4, "primary + the 3 photos of the series")
        XCTAssertEqual(try burstMemberCount("cov-rep"), 3)
        let own = enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-own" }
        XCTAssertEqual(own.count, 1, "the photo backs up on its own")
        XCTAssertEqual(own.first?.snapshot.resourceCount, 1)
        XCTAssertNil(try burstMainReference("cov-own"))
        XCTAssertEqual(try burstMemberCount("cov-own"), 0)
        XCTAssertEqual(
            Set(try queueRows(for: photos.map(\.localIdentifier)).map(\.source.identifier)),
            ["cov-rep", "plain-1", "cov-own"])
    }

    /// (k2) In a series without a pick and without a representative, such a photo can be the earliest photo of
    /// the series fetch. It must not become the main: its own info would stay plain, and the frames that name it
    /// would never be backed up.
    func testAPhotoWithoutItsOwnSeriesIdentifierNeverBecomesTheMainOfTheFrames() async throws {
        let photos = library() + [ownPhoto("omit-own", of: "B-OMIT", filename: "IMG_0000.jpg", at: 0.5)]
        try await fullScan(FakeBurstLibraryEnumerator(photos: photos))

        let main = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }
        XCTAssertEqual(main.count, 1, "the earliest frame of the series is the main")
        XCTAssertEqual(main.first?.snapshot.resourceCount, 4, "primary + the 3 other frames")
        XCTAssertEqual(try burstMemberCount("omit-1"), 3)
        for frame in ["omit-2", "omit-3", "omit-4"] {
            XCTAssertEqual(try burstMainReference(frame), "omit-1")
        }
        let own = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-own" }
        XCTAssertEqual(own.count, 1)
        XCTAssertEqual(own.first?.snapshot.resourceCount, 1)
        XCTAssertNil(try burstMainReference("omit-own"))
    }

    /// (k3) An earlier build planned such a photo as a member. When the series is read again, its main loses
    /// that member and is queued once with a new revision; the photo itself keeps its row and queues nothing.
    func testAMainThatCarriedAPhotoWithoutItsOwnSeriesIdentifierIsQueuedOnceWithoutIt() async throws {
        let photos = library() + [ownPhoto("cov-own", of: "B-COV", filename: "IMG_1099.jpg", at: 102.5)]
        let earlier = FakeBurstLibraryEnumerator(photos: photos, plansEverySeriesFetchPhoto: true)
        try await firstPass(earlier)
        XCTAssertEqual(try burstMemberCount("cov-rep"), 4, "the earlier build carried the photo as a member")
        let mainRowBefore = try XCTUnwrap(queueRows(for: ["cov-rep"]).first)
        let ownRowBefore = try XCTUnwrap(queueRows(for: ["cov-own"]).first)
        enqueuer.reset()

        // A change of a photo of the series reads its main once more (#1624).
        let current = FakeBurstLibraryEnumerator(photos: photos)
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: current, chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: ["cov-2"], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})

        let main = enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-rep" }
        XCTAssertEqual(main.count, 1, "the main is queued once")
        XCTAssertEqual(main.first?.snapshot.resourceCount, 4, "primary + the 3 photos of the series")
        XCTAssertNotEqual(main.first?.snapshot.revision, mainRowBefore.revision)
        XCTAssertEqual(try burstMemberCount("cov-rep"), 3)
        XCTAssertEqual(enqueuer.candidates.count, 1, "nothing else is queued")
        XCTAssertEqual(try queueRows(for: ["cov-own"]).map(\.revision), [ownRowBefore.revision])
    }

    /// (k4) A frame that Photos hides stays a member of its series even when its own burst identifier is nil: only a
    /// photo that Photos shows on its own leaves the series.
    func testAHiddenFrameWithoutItsOwnSeriesIdentifierStaysAMember() async throws {
        var hidden = ownPhoto("cov-hidden", of: "B-COV", filename: "IMG_1098.jpg", at: 102.5)
        hidden.hiddenInSeries = true
        let enumerator = FakeBurstLibraryEnumerator(photos: libraryWithoutOmittedSeries() + [hidden])
        try await fullScan(enumerator)

        let main = enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-rep" }
        XCTAssertEqual(main.first?.snapshot.resourceCount, 5, "primary + the 3 photos + the hidden frame")
        XCTAssertEqual(try burstMemberCount("cov-rep"), 4)
        XCTAssertTrue(enumerator.visibilityReads.allSatisfy { $0 == ["cov-hidden"] })
        XCTAssertFalse(enumerator.visibilityReads.isEmpty, "the photo with another identifier was checked")
        // Known limit, the same on main: the library scan that includes all burst photos also returns the frame, and
        // with a nil own identifier it is a plain photo, so it is also queued on its own and uploads a second copy.
        // The probe before the release must show that hidden frames report their series identifier.
        let own = enqueuer.candidates.filter { $0.snapshot.source.identifier == "cov-hidden" }
        XCTAssertEqual(own.count, 1)
        XCTAssertEqual(own.first?.snapshot.resourceCount, 1)
    }

    /// (k7) A hidden frame without its own identifier stays in its series, but never becomes the main: the scan
    /// routes it as a plain photo, so as the main it would leave every frame that names the series without a backup.
    func testAHiddenFrameWithoutItsOwnSeriesIdentifierNeverBecomesTheMainOfTheFrames() async throws {
        var hidden = ownPhoto("omit-hidden", of: "B-OMIT", filename: "IMG_0000.jpg", at: 0.5)
        hidden.hiddenInSeries = true
        try await fullScan(FakeBurstLibraryEnumerator(photos: library() + [hidden]))

        let main = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }
        XCTAssertEqual(main.count, 1, "the earliest frame that names the series is the main")
        XCTAssertEqual(main.first?.snapshot.resourceCount, 5, "primary + the 3 other frames + the hidden frame")
        XCTAssertEqual(try burstMemberCount("omit-1"), 4)
        for frame in ["omit-2", "omit-3", "omit-4"] {
            XCTAssertEqual(try burstMainReference(frame), "omit-1")
        }
    }

    /// (k5) A series whose photos all name it asks no default fetch which photos Photos shows on their own.
    func testASeriesWhosePhotosAllNameItCostsNoVisibilityFetch() async throws {
        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await fullScan(enumerator)

        XCTAssertEqual(try burstMemberCount("cov-rep"), 3)
        XCTAssertEqual(try burstMemberCount("omit-1"), 3)
        XCTAssertTrue(enumerator.visibilityReads.isEmpty)
    }

    /// (k6) A series of two photos, one of which Photos shows on its own, is no series: an earlier build planned the
    /// main with that photo as its member. When the main is read again, it is queued once as a plain photo.
    func testAMainWhoseOnlyMemberIsShownOnItsOwnStopsBeingASeries() async throws {
        let photos = [
            LibPhoto(
                localIdentifier: "duo-rep", burstIdentifier: "B-DUO", isUserPick: false, representsBurst: true,
                filename: "IMG_3000.jpg", creationDate: base.addingTimeInterval(300)),
            ownPhoto("duo-own", of: "B-DUO", filename: "IMG_3001.jpg", at: 300),
        ]
        try await firstPass(FakeBurstLibraryEnumerator(photos: photos, plansEverySeriesFetchPhoto: true))
        XCTAssertEqual(try burstMemberCount("duo-rep"), 1)
        let mainRowBefore = try XCTUnwrap(queueRows(for: ["duo-rep"]).first)
        enqueuer.reset()

        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: FakeBurstLibraryEnumerator(photos: photos), chunkSize: 2)
        try await sync.runPass(
            engine: enqueuer,
            changes: .init(changedIdentifiers: ["duo-rep"], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})

        let main = enqueuer.candidates.filter { $0.snapshot.source.identifier == "duo-rep" }
        XCTAssertEqual(main.count, 1)
        XCTAssertEqual(main.first?.snapshot.resourceCount, 1, "a plain photo")
        XCTAssertNotEqual(main.first?.snapshot.revision, mainRowBefore.revision)
        XCTAssertEqual(try burstMemberCount("duo-rep"), 0)
        XCTAssertEqual(enqueuer.candidates.count, 1)
    }

    // MARK: Fake library enumerator

    /// Enumerates a fake photo library the way `PhotoKitAssetEnumerator` enumerates PhotoKit: the
    /// library fetch and the by-identifier fetch return what the production fetch options return,
    /// and each yielded asset is projected through its series' upload plan, which always plans
    /// over every member of the series.
    private final class FakeBurstLibraryEnumerator: PhotoLibraryAssetEnumerator, @unchecked Sendable {
        private let lock = NSLock()
        private var photos: [LibPhoto]
        /// What the production library fetch returns, read from the production fetch options unless
        /// a test overrides it to simulate an earlier build.
        private let fetchIncludesAllBurstAssets: Bool
        /// An earlier build planned every photo that the series fetch returns, also one whose own burst
        /// identifier is nil (#1625).
        private let plansEverySeriesFetchPhoto: Bool

        init(photos: [LibPhoto], fetchIncludesAllBurstAssets: Bool? = nil, plansEverySeriesFetchPhoto: Bool = false) {
            self.photos = photos
            self.fetchIncludesAllBurstAssets =
                fetchIncludesAllBurstAssets ?? PhotoKitAssetMapper.scanFetchOptions().includeAllBurstAssets
            self.plansEverySeriesFetchPhoto = plansEverySeriesFetchPhoto
        }

        func add(_ photo: LibPhoto) {
            lock.withLock { photos.append(photo) }
        }

        func remove(_ localIdentifier: String) {
            lock.withLock { photos.removeAll { $0.localIdentifier == localIdentifier } }
        }

        /// The person marks this photo as a favorite of its series, or removes the mark.
        func pick(_ localIdentifier: String, _ isUserPick: Bool = true) {
            lock.withLock {
                for index in photos.indices where photos[index].localIdentifier == localIdentifier {
                    photos[index].isUserPick = isUserPick
                }
            }
        }

        /// Photos that a by-identifier fetch no longer returns while their series still plans over
        /// them: a photo deleted between the plan of a series photo and the read of its main.
        private var hiddenFromLookup: Set<String> = []
        func hideFromLookup(_ localIdentifier: String) {
            lock.withLock { _ = hiddenFromLookup.insert(localIdentifier) }
        }

        /// The identifiers of each by-identifier fetch, in call order.
        var lookups: [[String]] { lock.withLock { _lookups } }
        private var _lookups: [[String]] = []
        func resetLookups() { lock.withLock { _lookups.removeAll() } }

        /// Assets whose metadata `infoChunks` read; the identifier snapshot is not counted.
        var readCount: Int { lock.withLock { _readCount } }
        private var _readCount = 0

        /// When set, `infoChunks` yields at most this many assets and then throws, simulating a scan
        /// interrupted mid-metadata (the identifier snapshot stays persisted with its cursor).
        var throwAfter: Int? {
            get { lock.withLock { _throwAfter } }
            set { lock.withLock { _throwAfter = newValue } }
        }
        private var _throwAfter: Int?

        /// `PHAsset.fetchAssets` with the production options: a series photo is returned when all
        /// burst assets are included, or when it is the representative or a user pick.
        private func fetchReturns(_ photo: LibPhoto) -> Bool {
            fetchIncludesAllBurstAssets || defaultFetchReturns(photo)
        }

        /// PhotoKit's default fetch: every photo outside a series, and of a series only the representative and the
        /// user picks.
        private func defaultFetchReturns(_ photo: LibPhoto) -> Bool {
            guard photo.burstIdentifier != nil else { return !photo.hiddenInSeries }
            return photo.representsBurst || photo.isUserPick
        }

        /// The identifiers of each default fetch that asked which photos Photos shows on their own.
        var visibilityReads: [[String]] { lock.withLock { _visibilityReads } }
        private var _visibilityReads: [[String]] = []

        private func selected(identifiers: [String]?) -> [LibPhoto] {
            lock.withLock {
                if let identifiers {
                    _lookups.append(identifiers)
                    let wanted = Set(identifiers).subtracting(hiddenFromLookup)
                    return photos.filter { wanted.contains($0.localIdentifier) && fetchReturns($0) }
                }
                return photos.filter { fetchReturns($0) }
            }
        }

        func infoChunks(
            identifiers: [String]?, startOffset: Int, chunkSize: Int
        ) -> AsyncThrowingStream<[PhotoBackupAssetInfo], any Error> {
            let all = selected(identifiers: identifiers)
            let selectedAll = Array(all.dropFirst(max(0, startOffset)))
            let (allowed, shouldThrow) = lock.withLock { () -> (Int, Bool) in
                _readCount += min(_throwAfter ?? Int.max, selectedAll.count)
                guard let throwAfter = _throwAfter else { return (selectedAll.count, false) }
                let allowed = min(max(0, throwAfter), selectedAll.count)
                _throwAfter = throwAfter - allowed
                return (allowed, allowed < selectedAll.count)
            }
            let selected = Array(selectedAll.prefix(allowed))
            return AsyncThrowingStream { continuation in
                var index = 0
                while index < selected.count {
                    let upper = min(index + max(1, chunkSize), selected.count)
                    continuation.yield(Array(selected[index..<upper]).map { self.info(for: $0) })
                    index = upper
                }
                if shouldThrow {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                continuation.finish()
            }
        }

        func identifierChunks(chunkSize: Int) -> AsyncThrowingStream<PhotoLibraryIdentifierChunk, any Error> {
            let identifiers = selected(identifiers: nil).map(\.localIdentifier)
            return AsyncThrowingStream { continuation in
                var index = 0
                while index < identifiers.count {
                    let upper = min(index + max(1, chunkSize), identifiers.count)
                    continuation.yield(
                        PhotoLibraryIdentifierChunk(
                            identifiers: Array(identifiers[index..<upper]), totalCount: identifiers.count))
                    index = upper
                }
                continuation.finish()
            }
        }

        /// `PhotoKitAssetMapper.info(for:)`: the asset's own info, projected through its series'
        /// plan, which plans over every member of the series.
        private func info(for photo: LibPhoto) -> PhotoBackupAssetInfo {
            let info = baseInfo(for: photo)
            guard let burstIdentifier = photo.burstIdentifier else { return info }
            let plan = PhotoKitAssetMapper.seriesPlan(
                withBurstIdentifier: burstIdentifier,
                fetchSeries: { identifier in
                    // `fetchAssets(withBurstIdentifier:)` with all burst assets also returns the photos of the
                    // series whose own identifier is nil.
                    lock.withLock {
                        photos.filter { ($0.burstIdentifier ?? $0.seriesOfOwnPhoto) == identifier }
                    }.map { photo in
                        var planned = photo
                        if plansEverySeriesFetchPhoto { planned.burstIdentifier = identifier }
                        return planned
                    }
                },
                shownOnTheirOwn: { identifiers in
                    lock.withLock {
                        _visibilityReads.append(identifiers)
                        return Set(
                            photos.filter { identifiers.contains($0.localIdentifier) && defaultFetchReturns($0) }
                                .map(\.localIdentifier))
                    }
                },
                info: baseInfo(for:))
            guard let plan else { return info }
            return PhotoBurstUploadPlanner.applying(plan, to: info)
        }

        private func baseInfo(for photo: LibPhoto) -> PhotoBackupAssetInfo {
            PhotoBackupAssetInfo(
                localIdentifier: photo.localIdentifier,
                creationDate: photo.creationDate,
                modificationDate: photo.creationDate,
                pixelWidth: 4032, pixelHeight: 3024, durationSeconds: 0,
                isLivePhoto: false, isVideo: false,
                resources: [.init(role: .originalPhoto, originalFilename: photo.filename, mimeType: "image/jpeg")]
            )
        }
    }

    /// Records the identifiers that the scan forwards for queue cancellation.
    private final class RemovalLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        var identifiers: [String] { lock.withLock { values } }
        func record(_ identifiers: [String]) { lock.withLock { values.append(contentsOf: identifiers) } }
    }

    /// Forwards to the real engine and records every candidate the scan enqueues.
    private final class RecordingEnqueuer: UploadBackupCandidateEnqueueing, @unchecked Sendable {
        private let engine: UploadBackupSyncEngine
        private let lock = NSLock()
        private var _candidates: [UploadBackupAssetCandidate] = []
        var candidates: [UploadBackupAssetCandidate] { lock.withLock { _candidates } }

        init(engine: UploadBackupSyncEngine) { self.engine = engine }

        func reset() { lock.withLock { _candidates.removeAll() } }

        func enqueue(_ candidate: UploadBackupAssetCandidate) async throws -> UploadBackupSyncScanResult {
            try await enqueueBatch([candidate])
        }

        func enqueueBatch(_ candidates: [UploadBackupAssetCandidate]) async throws -> UploadBackupSyncScanResult {
            lock.withLock { _candidates.append(contentsOf: candidates) }
            return try await engine.enqueueBatch(candidates)
        }

        func reopenBackedUpRevisions(
            _ reopenings: [UploadBackupReopening], deferringWithoutRemoteProof: Bool
        ) async throws -> [UploadBackupAssetCandidate] {
            try await engine.reopenBackedUpRevisions(
                reopenings, deferringWithoutRemoteProof: deferringWithoutRemoteProof)
        }

        func enqueueChangedMissingSources(_ candidates: [UploadBackupAssetCandidate]) async throws {
            try await engine.enqueueChangedMissingSources(candidates)
        }

        func enqueueMissingSources(_ candidates: [UploadBackupAssetCandidate]) async throws {
            try await engine.enqueueMissingSources(candidates)
        }

        func missingSourceDiscardGeneration() async throws -> Int64 {
            try await engine.missingSourceDiscardGeneration()
        }

        func synchronizeQueueToDisk() async -> Bool {
            await engine.synchronizeQueueToDisk()
        }
    }

    /// Delegates to a real catalog store but fails the first owed-scan write once, simulating a
    /// trigger interrupted before its durable step.
    private final class TriggerCatalog: PhotoLibraryCatalogStore, @unchecked Sendable {
        private let inner: PhotoLibraryCatalogManifestStore
        private let lock = NSLock()
        private var _failOwedOnce: Bool
        /// Rows whose strict read fails as if the database could not answer.
        private let failingEntryReads: Set<String>
        /// The surviving-photo query answers unknown.
        private let failsNamingQuery: Bool
        init(
            inner: PhotoLibraryCatalogManifestStore, failOwedOnce: Bool = false, failingEntryReads: Set<String> = [],
            failsNamingQuery: Bool = false
        ) {
            self.inner = inner
            self._failOwedOnce = failOwedOnce
            self.failingEntryReads = failingEntryReads
            self.failsNamingQuery = failsNamingQuery
        }

        /// Fails the first call to an owed-scan write, whichever comes first.
        private func shouldFail() -> Bool {
            lock.withLock {
                if _failOwedOnce {
                    _failOwedOnce = false
                    return true
                }
                return false
            }
        }

        func isOperational() -> Bool { inner.isOperational() }
        func entry(for localIdentifier: String) throws -> PhotoLibraryCatalogEntry? {
            if failingEntryReads.contains(localIdentifier) { throw SQLiteStoreUnknownReadError() }
            return try inner.entry(for: localIdentifier)
        }
        func presentIdentifiers(namingAnyOf filenames: Set<String>, inResourceRole role: String) -> Set<String>? {
            failsNamingQuery ? nil : inner.presentIdentifiers(namingAnyOf: filenames, inResourceRole: role)
        }
        func presence(for localIdentifiers: [String]) -> PhotoLibraryCatalogPresence {
            inner.presence(for: localIdentifiers)
        }
        func presentEntries(afterLocalIdentifier: String?, limit: Int) -> PhotoLibraryCatalogPage? {
            inner.presentEntries(afterLocalIdentifier: afterLocalIdentifier, limit: limit)
        }
        func classifyBatch(_ entries: [PhotoLibraryCatalogEntry]) -> [PhotoLibraryCatalogChange] {
            inner.classifyBatch(entries)
        }
        func upsertBatch(_ entries: [PhotoLibraryCatalogEntry]) -> Bool { inner.upsertBatch(entries) }
        func markRemoved(_ identifiers: [String], removedAt: Date) -> PhotoLibraryCatalogMutationResult {
            inner.markRemoved(identifiers, removedAt: removedAt)
        }
        func sweepRemoved(notSeenAfter cutoff: Date, removedAt: Date) -> PhotoLibraryCatalogMutationResult {
            inner.sweepRemoved(notSeenAfter: cutoff, removedAt: removedAt)
        }
        func snapshot() -> PhotoLibraryCatalogSnapshot? { inner.snapshot() }
        func count() -> Int? { inner.count() }
        func hasCompletedFullScan() -> Bool { inner.hasCompletedFullScan() }
        func markFullScanOwed() -> Bool { inner.markFullScanOwed() }
        func synchronizeToDisk() -> Bool { inner.synchronizeToDisk() }
        func fullScanProgress() throws -> PhotoLibraryFullScanProgress? { try inner.fullScanProgress() }
        func recordFullScanProgress(_ progress: PhotoLibraryFullScanProgress) -> Bool {
            inner.recordFullScanProgress(progress)
        }
        func completeFullScan() -> Bool { inner.completeFullScan() }
        func clearFullScanResumePoint() -> Bool { inner.clearFullScanResumePoint() }
        func hasReconciledLateRenders() -> Bool { inner.hasReconciledLateRenders() }
        func markLateRendersReconciled() -> Bool { inner.markLateRendersReconciled() }
        func lateRenderSweepResumePoint() -> String? { inner.lateRenderSweepResumePoint() }
        func recordLateRenderSweepResumePoint(_ localIdentifier: String) -> Bool {
            inner.recordLateRenderSweepResumePoint(localIdentifier)
        }
        func reconciledMissingSourceGeneration() -> Int64? { inner.reconciledMissingSourceGeneration() }
        func missingSourceSweepProgress() -> PhotoLibraryMissingSourceSweepProgress? {
            inner.missingSourceSweepProgress()
        }
        func recordMissingSourceSweepProgress(_ progress: PhotoLibraryMissingSourceSweepProgress) -> Bool {
            inner.recordMissingSourceSweepProgress(progress)
        }
        func completeMissingSourceSweep(generation: Int64) -> Bool {
            inner.completeMissingSourceSweep(generation: generation)
        }
        func beginFullScanSnapshot(epochStart: Date) -> Bool { inner.beginFullScanSnapshot(epochStart: epochStart) }
        func appendFullScanSnapshotIdentifiers(_ identifiers: [String]) -> Bool {
            inner.appendFullScanSnapshotIdentifiers(identifiers)
        }
        func finishFullScanSnapshot() -> Bool { inner.finishFullScanSnapshot() }
        func fullScanSnapshotIdentifiers(startingAt position: Int, limit: Int) -> [String]? {
            inner.fullScanSnapshotIdentifiers(startingAt: position, limit: limit)
        }
        func fullScanSnapshotCount() -> Int? { inner.fullScanSnapshotCount() }
        func hasBurstSeriesRescanMarker() -> Bool { inner.hasBurstSeriesRescanMarker() }
        func markBurstSeriesRescanOwed() -> Bool {
            if shouldFail() { return false }
            return inner.markBurstSeriesRescanOwed()
        }
        func markBurstSeriesRescanOwedDiscardingProgress() -> Bool {
            if shouldFail() { return false }
            return inner.markBurstSeriesRescanOwedDiscardingProgress()
        }
        func recordBurstSeriesRescanMarker() -> Bool {
            if shouldFail() { return false }
            return inner.recordBurstSeriesRescanMarker()
        }
    }

    /// Delegates to a real catalog store and reports the trigger marker absent, but implements none of
    /// the trigger writers, so they use the fail-closed protocol extension defaults.
    private final class MarkerAbsentCatalog: PhotoLibraryCatalogStore, @unchecked Sendable {
        private let inner: PhotoLibraryCatalogManifestStore
        init(inner: PhotoLibraryCatalogManifestStore) { self.inner = inner }

        func isOperational() -> Bool { inner.isOperational() }
        func entry(for localIdentifier: String) throws -> PhotoLibraryCatalogEntry? {
            try inner.entry(for: localIdentifier)
        }
        func presence(for localIdentifiers: [String]) -> PhotoLibraryCatalogPresence {
            inner.presence(for: localIdentifiers)
        }
        func presentEntries(afterLocalIdentifier: String?, limit: Int) -> PhotoLibraryCatalogPage? {
            inner.presentEntries(afterLocalIdentifier: afterLocalIdentifier, limit: limit)
        }
        func classifyBatch(_ entries: [PhotoLibraryCatalogEntry]) -> [PhotoLibraryCatalogChange] {
            inner.classifyBatch(entries)
        }
        func upsertBatch(_ entries: [PhotoLibraryCatalogEntry]) -> Bool { inner.upsertBatch(entries) }
        func markRemoved(_ identifiers: [String], removedAt: Date) -> PhotoLibraryCatalogMutationResult {
            inner.markRemoved(identifiers, removedAt: removedAt)
        }
        func sweepRemoved(notSeenAfter cutoff: Date, removedAt: Date) -> PhotoLibraryCatalogMutationResult {
            inner.sweepRemoved(notSeenAfter: cutoff, removedAt: removedAt)
        }
        func snapshot() -> PhotoLibraryCatalogSnapshot? { inner.snapshot() }
        func count() -> Int? { inner.count() }
        func hasCompletedFullScan() -> Bool { inner.hasCompletedFullScan() }
        func markFullScanOwed() -> Bool { inner.markFullScanOwed() }
        func synchronizeToDisk() -> Bool { inner.synchronizeToDisk() }
        func fullScanProgress() throws -> PhotoLibraryFullScanProgress? { try inner.fullScanProgress() }
        func recordFullScanProgress(_ progress: PhotoLibraryFullScanProgress) -> Bool {
            inner.recordFullScanProgress(progress)
        }
        func completeFullScan() -> Bool { inner.completeFullScan() }
        func clearFullScanResumePoint() -> Bool { inner.clearFullScanResumePoint() }
        func hasReconciledLateRenders() -> Bool { inner.hasReconciledLateRenders() }
        func markLateRendersReconciled() -> Bool { inner.markLateRendersReconciled() }
        func lateRenderSweepResumePoint() -> String? { inner.lateRenderSweepResumePoint() }
        func recordLateRenderSweepResumePoint(_ localIdentifier: String) -> Bool {
            inner.recordLateRenderSweepResumePoint(localIdentifier)
        }
        func reconciledMissingSourceGeneration() -> Int64? { inner.reconciledMissingSourceGeneration() }
        func missingSourceSweepProgress() -> PhotoLibraryMissingSourceSweepProgress? {
            inner.missingSourceSweepProgress()
        }
        func recordMissingSourceSweepProgress(_ progress: PhotoLibraryMissingSourceSweepProgress) -> Bool {
            inner.recordMissingSourceSweepProgress(progress)
        }
        func completeMissingSourceSweep(generation: Int64) -> Bool {
            inner.completeMissingSourceSweep(generation: generation)
        }
        func beginFullScanSnapshot(epochStart: Date) -> Bool { inner.beginFullScanSnapshot(epochStart: epochStart) }
        func appendFullScanSnapshotIdentifiers(_ identifiers: [String]) -> Bool {
            inner.appendFullScanSnapshotIdentifiers(identifiers)
        }
        func finishFullScanSnapshot() -> Bool { inner.finishFullScanSnapshot() }
        func fullScanSnapshotIdentifiers(startingAt position: Int, limit: Int) -> [String]? {
            inner.fullScanSnapshotIdentifiers(startingAt: position, limit: limit)
        }
        func fullScanSnapshotCount() -> Int? { inner.fullScanSnapshotCount() }
        func hasBurstSeriesRescanMarker() -> Bool { false }
    }
}
