import Foundation
import Photos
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
    private struct LibPhoto {
        var localIdentifier: String
        var burstIdentifier: String?
        var isUserPick: Bool
        var representsBurst: Bool
        var filename: String
        var creationDate: Date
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
        // The monitor's observed fetch is `PhotoKitAssetMapper.fetchAssets()` by default, so it can
        // report a new series member only when the scan fetch options include all burst assets.
        XCTAssertTrue(
            PhotoKitAssetMapper.scanFetchOptions().includeAllBurstAssets,
            "the observed fetch of the change monitor must contain the series members")

        let enumerator = FakeBurstLibraryEnumerator(photos: library())
        try await fullScan(enumerator)
        XCTAssertEqual(try queue.count(), 3)
        let mainRowBefore = try XCTUnwrap(queueRows(for: ["omit-1"]).first)

        // A fifth photo joins the omitted series. The change monitor reports it (and the series
        // main, whose member list changed) as changed identifiers.
        enumerator.add(
            LibPhoto(
                localIdentifier: "omit-5", burstIdentifier: "B-OMIT", isUserPick: false,
                representsBurst: false, filename: "IMG_0005.jpg",
                creationDate: base.addingTimeInterval(5)))
        let changes = PhotoLibraryChangeMonitor.ChangeSet(
            changedIdentifiers: ["omit-5", "omit-1"], deletedIdentifiers: [], requiresFullRescan: false)
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        try await sync.runPass(engine: enqueuer, changes: changes, commitChanges: {})

        // The new member is seen: catalogued and present, not marked removed, with no row of its own.
        let newMember = try XCTUnwrap(catalog.entry(for: "omit-5"))
        XCTAssertFalse(newMember.isRemoved, "a member the fetch returns must not be marked removed")
        XCTAssertEqual(try burstMainReference("omit-5"), "omit-1")
        XCTAssertTrue(try queueRows(for: ["omit-5"]).isEmpty)

        // The main re-opens with the new member among its secondaries: 4 members + primary = 5.
        let mainCandidates = enqueuer.candidates.filter { $0.snapshot.source.identifier == "omit-1" }
        XCTAssertEqual(mainCandidates.count, 2, "the main is re-enqueued exactly once more")
        XCTAssertEqual(mainCandidates.last?.snapshot.resourceCount, 5)
        XCTAssertNotEqual(mainCandidates.last?.snapshot.revision, mainRowBefore.revision)
        XCTAssertEqual(try burstMemberCount("omit-1"), 4)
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

        init(photos: [LibPhoto], fetchIncludesAllBurstAssets: Bool? = nil) {
            self.photos = photos
            self.fetchIncludesAllBurstAssets =
                fetchIncludesAllBurstAssets ?? PhotoKitAssetMapper.scanFetchOptions().includeAllBurstAssets
        }

        func add(_ photo: LibPhoto) {
            lock.withLock { photos.append(photo) }
        }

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
            guard photo.burstIdentifier != nil else { return true }
            return fetchIncludesAllBurstAssets || photo.representsBurst || photo.isUserPick
        }

        private func selected(identifiers: [String]?) -> [LibPhoto] {
            lock.withLock {
                if let identifiers {
                    let wanted = Set(identifiers)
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
            let members = lock.withLock {
                photos.filter { $0.burstIdentifier == burstIdentifier }
            }.map {
                PhotoBurstAssetDescriptor(
                    info: baseInfo(for: $0), isUserPick: $0.isUserPick, representsBurst: $0.representsBurst)
            }
            guard let plan = PhotoBurstUploadPlanner.plan(for: members) else { return info }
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
        init(inner: PhotoLibraryCatalogManifestStore, failOwedOnce: Bool = false) {
            self.inner = inner
            self._failOwedOnce = failOwedOnce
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
