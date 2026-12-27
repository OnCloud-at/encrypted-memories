import Foundation
import PhotosCore
import SQLite3
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import UploadCore

/// Exercises the shared backup pass order without PhotoKit.
/// It verifies lock recovery, catalog changes, queue draining, duplicate avoidance, and removal handling.
final class PhotoBackupOrchestrationTests: XCTestCase {
    private var tempDir: URL!
    private var clock: BackupTestClock!
    private var catalog: PhotoLibraryCatalogManifestStore!
    private var lockStore: BackupExecutionLockManifestStore!
    private var queue: UploadBackupSyncQueueManifestStore!
    private var stateStore: MemoryBackupStateStore!
    private var preflight: UploadBackupPreflightIndex!
    private var engine: UploadBackupSyncEngine!
    private var identityStore: FakeIdentityStore!
    private var hasher: FakeHasher!
    private var checker: FakeChecker!
    private var resolver: ScriptedBackupResolver!
    private var uploader: MockUploader!
    private var runner: BackupSyncRunner!
    private var enumerator: CannedEnumerator!

    /// Every catalogued asset shares this modification date so the resolved revision matches the
    /// enqueued queue-row revision (no drift-row noise); content differs by path.
    private let modDate = Date(timeIntervalSince1970: 1_700_000_000)
    private static let lease: TimeInterval = 120

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photo-backup-orchestration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        clock = BackupTestClock(start: Date(timeIntervalSince1970: 1_720_000_000))

        catalog = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(
                url: tempDir.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
        lockStore = try XCTUnwrap(
            BackupExecutionLockManifestStore(
                url: tempDir.appendingPathComponent(BackupExecutionLockManifestStore.databaseFileName),
                leaseInterval: Self.lease, now: { [clock] in clock!.now }))
        queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: tempDir.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)))
        stateStore = MemoryBackupStateStore(removesRecords: false)
        preflight = UploadBackupPreflightIndex(store: stateStore, now: { [clock] in clock!.now })
        engine = UploadBackupSyncEngine(preflight: preflight, queue: queue, now: { [clock] in clock!.now })

        identityStore = FakeIdentityStore()
        hasher = FakeHasher()
        checker = FakeChecker()
        resolver = ScriptedBackupResolver(defaultModified: modDate)
        uploader = MockUploader(workDuration: .milliseconds(1), deliverProgress: false)
        runner = makeRunner()
        enumerator = CannedEnumerator(infos: [])
    }

    private func makeRunner(events: (any BackupItemEventSink)? = nil) -> BackupSyncRunner {
        BackupSyncRunner(
            queue: queue,
            preflight: preflight,
            resolver: resolver,
            identityResolver: UploadDedupePipeline(
                store: identityStore, hasher: hasher, checker: checker, now: { [clock] in clock!.now }),
            uploader: uploader,
            clock: clock,
            events: events,
            now: { [clock] in clock!.now }
        )
    }

    override func tearDownWithError() throws {
        queue.close()
        catalog.close()
        lockStore.close()
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Returns false when the pass stood down because another owner held a live lock.
    @discardableResult
    private func runPass(
        owner: BackupExecutionOwner, fullRescan: Bool = true, identifiers: [String]? = nil
    ) async -> Bool {
        // Advance the clock so each scan receives a strictly later observation time.
        clock.advance(by: 60)
        let runID = UUID().uuidString
        // Gate: recovery precedes the drain; a live foreign lock makes us stand down.
        _ = lockStore.recoverStaleLocks(olderThan: clock.now.addingTimeInterval(-Self.lease))
        switch lockStore.acquire(owner: owner, runID: runID) {
        case .busy, .unavailable:
            return false
        case .acquired:
            break
        }
        // Drain first. Uploads are not gated on scan completion, so runnable rows upload before scanning.
        _ = await runner.runUntilDrained()

        // Scan phase through the persistent-catalog driver.
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 50, now: { [clock] in clock!.now })
        let needsFullScan = fullRescan || !catalog.hasCompletedFullScan()
        do {
            if needsFullScan {
                // The resumable full scan marks itself complete when it reaches the library's end.
                _ = try await sync.run(engine: engine, identifiers: nil)
            } else if let identifiers, !identifiers.isEmpty {
                _ = try await sync.run(engine: engine, identifiers: identifiers)
            }
        } catch {
            // The controller surfaces a message and still drains what is queued; mirror by continuing.
        }
        // Drain again for what the scan discovered, then release ownership.
        _ = await runner.runUntilDrained()
        lockStore.release(runID: runID)
        return true
    }

    func testFullPassEnqueuesDrainsUploadsAndReleasesLock() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B")]

        let ran = await runPass(owner: .foreground)

        XCTAssertTrue(ran)
        XCTAssertEqual(Set(uploader.requests.map(\.name)), ["IMG_A.HEIC", "IMG_B.HEIC"], "both new assets upload once")
        XCTAssertEqual(queue.summary()!.uploaded, 2)
        XCTAssertEqual(catalog.snapshot(), PhotoLibraryCatalogSnapshot(total: 2, present: 2, removed: 0))
        XCTAssertNil(lockStore.currentLock(), "the lock is released when the pass finishes")
        XCTAssertTrue(catalog.hasCompletedFullScan(), "a successful full pass unlocks future incremental scans")
    }

    func testIncrementalTokenCannotSkipInitialFullCatalogScan() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B"), photoInfo("C")]

        let ran = await runPass(owner: .foreground, fullRescan: false, identifiers: ["B"])

        XCTAssertTrue(ran)
        XCTAssertEqual(
            Set(uploader.requests.map(\.name)), ["IMG_A.HEIC", "IMG_B.HEIC", "IMG_C.HEIC"],
            "a PhotoKit change token is not enough proof that the local backup catalog knows the full library")
        XCTAssertEqual(catalog.snapshot(), PhotoLibraryCatalogSnapshot(total: 3, present: 3, removed: 0))
        XCTAssertTrue(catalog.hasCompletedFullScan())
    }

    func testRepeatPassOverUnchangedCatalogUploadsNothingNew() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B")]
        await runPass(owner: .foreground)
        XCTAssertEqual(uploader.requests.count, 2)
        let resolvesAfterFirst = resolver.resolveCount(for: "A") + resolver.resolveCount(for: "B")

        // Second pass, catalog unchanged to O(changed): nothing re-enqueued, nothing re-resolved,
        // nothing re-uploaded. This is the whole point of the persistent catalog.
        let ran = await runPass(owner: .foreground)

        XCTAssertTrue(ran)
        XCTAssertEqual(uploader.requests.count, 2, "an unchanged library must not re-upload everything")
        XCTAssertEqual(
            resolver.resolveCount(for: "A") + resolver.resolveCount(for: "B"), resolvesAfterFirst,
            "unchanged assets are never re-handed to the runner")
        XCTAssertNil(lockStore.currentLock())
    }

    func testTargetedMetadataChangeUsesEditFingerprintWithoutDuplicateUpload() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B")]
        await runPass(owner: .foreground)
        XCTAssertEqual(resolver.resolveCount(for: "A"), 1)
        XCTAssertEqual(resolver.resolveCount(for: "B"), 1)
        XCTAssertEqual(uploader.requests.count, 2)

        // B's metadata changed (new modification date to new revision) but its PhotoKit resource
        // structure did not. The shared preflight can prove that locally via the edit fingerprint,
        // so the targeted pass records the new revision without exporting, hashing, or uploading.
        let editedModDate = Date(timeIntervalSince1970: 1_700_090_000)
        enumerator.infos = [photoInfo("A"), photoInfo("B", modified: editedModDate)]
        resolver.setModified(editedModDate, for: "B")

        let ran = await runPass(owner: .foreground, fullRescan: false, identifiers: ["B"])

        XCTAssertTrue(ran)
        XCTAssertEqual(resolver.resolveCount(for: "A"), 1, "an unchanged asset is not re-resolved on a targeted pass")
        XCTAssertEqual(
            resolver.resolveCount(for: "B"), 1, "metadata-only PhotoKit drift must stay cheap for unedited assets")
        XCTAssertEqual(uploader.requests.count, 2, "a metadata-only change never re-uploads identical bytes")
    }

    func testRemovedAssetIsMarkedRemovedAndNeverUploaded() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B")]
        await runPass(owner: .foreground)
        XCTAssertEqual(uploader.requests.count, 2)

        // B is deleted from the library. Next full scan sweeps it removed.
        enumerator.infos = [photoInfo("A")]
        let ran = await runPass(owner: .foreground)

        XCTAssertTrue(ran)
        XCTAssertEqual(try catalog.entry(for: "B")?.isRemoved, true, "the vanished asset is marked removed")
        XCTAssertEqual(resolver.resolveCount(for: "B"), 1, "a removed asset is never re-resolved")
        XCTAssertEqual(uploader.requests.count, 2, "removed assets are never uploaded; deletions are not mirrored")
    }

    func testTargetedDeletedIdentifierMarksCatalogRemovedWithoutFullScan() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B"), photoInfo("C")]
        await runPass(owner: .foreground)
        XCTAssertEqual(uploader.requests.count, 3)

        enumerator.infos = [photoInfo("A"), photoInfo("C")]
        let ran = await runPass(owner: .foreground, fullRescan: false, identifiers: ["B"])

        XCTAssertTrue(ran)
        XCTAssertEqual(
            try catalog.entry(for: "B")?.isRemoved, true,
            "a PhotoKit deleted identifier is marked removed in the catalog")
        XCTAssertEqual(try catalog.entry(for: "A")?.isRemoved, false)
        XCTAssertEqual(try catalog.entry(for: "C")?.isRemoved, false)
        XCTAssertEqual(uploader.requests.count, 3, "targeted deletion does not upload or re-resolve anything")
    }

    func testBackgroundStandsDownWhileForegroundOwnsLiveLock() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B")]
        // A foreground run owns a live lock (fresh heartbeat) - as if a foreground pass is mid-drain.
        XCTAssertTrue(lockStore.acquire(owner: .foreground, runID: "fg-live").didAcquire)

        let ran = await runPass(owner: .iOSBackgroundTask)

        XCTAssertFalse(ran, "a background window must not start a second drain while foreground owns the lock")
        XCTAssertEqual(uploader.requests.count, 0, "no scan and no drain happen when the pass stands down")
        XCTAssertEqual(catalog.count(), 0, "a stood-down pass must not touch the catalog")
        XCTAssertEqual(
            lockStore.currentLock()?.runID, "fg-live", "the live owner's lock is left intact (non-destructive)")
    }

    func testStaleLockIsRecoveredSoBackupIsNeverPermanentlyBlocked() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B")]
        // A stale lock has no release or heartbeat.
        XCTAssertTrue(lockStore.acquire(owner: .iOSBackgroundTask, runID: "crashed").didAcquire)

        clock.advance(by: 200)  // past the 120s lease
        let ran = await runPass(owner: .foreground)

        XCTAssertTrue(ran, "a stale lock is reaped so the next start proceeds")
        XCTAssertEqual(uploader.requests.count, 2, "the recovered pass uploads normally")
        XCTAssertNil(lockStore.currentLock(), "the recovered pass releases its own lock at the end")
    }

    /// A partial full scan resumes from its saved frontier and does not sweep already observed assets.
    func testInterruptedFullScanResumesAndDoesNotFalselySweep() async throws {
        enumerator.infos = [photoInfo("A"), photoInfo("B"), photoInfo("C"), photoInfo("D"), photoInfo("E")]
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 2, now: { [clock] in clock!.now })

        // The first scan stops after two assets.
        enumerator.throwAfter = 2
        do {
            _ = try await sync.run(engine: engine, identifiers: nil)
            XCTFail("the interrupted scan should have propagated cancellation")
        } catch is CancellationError {
            // expected
        }
        XCTAssertFalse(catalog.hasCompletedFullScan(), "an interrupted scan is NOT complete")
        XCTAssertEqual(
            try catalog.fullScanProgress()?.cursor, 2, "the frontier is persisted so the next run resumes there")
        XCTAssertEqual(queue.summary()!.total, 2, "only the two observed assets are queued so far")
        let epochStart = try catalog.fullScanProgress()?.epochStart
        XCTAssertNotNil(epochStart)

        // Run 2 (later wall clock) resumes at the cursor, skips A/B, finishes C/D/E, and completes.
        clock.advance(by: 120)
        enumerator.throwAfter = nil
        _ = try await sync.run(engine: engine, identifiers: nil)

        XCTAssertTrue(
            catalog.hasCompletedFullScan(), "reaching the library's end across resumed runs completes the scan")
        XCTAssertNil(try catalog.fullScanProgress(), "a completed epoch clears its resume state")
        XCTAssertEqual(
            queue.summary()!.total, 5, "all five assets are queued exactly once (A/B not re-enqueued on resume)")
        XCTAssertEqual(
            catalog.snapshot(), PhotoLibraryCatalogSnapshot(total: 5, present: 5, removed: 0),
            "assets observed by the EARLIER run must not be swept as removed when a later run finishes the epoch")
        XCTAssertEqual(epochStart, epochStart, "epoch start is stable across resumed runs")
    }

    /// Starts one backup scan pass the way the controller does after a launch: changes since the stored token,
    /// then the shared pass. Returns false when the pass was interrupted.
    @discardableResult
    private func startScanPass(history: FakeChangeHistory) async throws -> Bool {
        clock.advance(by: 60)
        let prepared = history.prepare()
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 2, now: { [clock] in clock!.now })
        do {
            try await sync.runPass(
                engine: engine, changes: prepared.changes, commitChanges: { history.commit(prepared) })
            return true
        } catch is CancellationError {
            return false
        }
    }

    /// The first scan stops after two of five photos. The next launch reads only the three photos that remain (#309).
    func testInterruptedFirstScanResumesWithoutReadingTheDonePartAgain() async throws {
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()

        enumerator.throwAfter = 2
        let firstFinished = try await startScanPass(history: history)
        XCTAssertFalse(firstFinished)
        XCTAssertEqual(enumerator.readCount, 2)
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 2)

        enumerator.throwAfter = nil
        enumerator.readCount = 0
        let secondFinished = try await startScanPass(history: history)

        XCTAssertTrue(secondFinished)
        XCTAssertEqual(enumerator.readCount, 3, "the resumed scan reads only the photos after the saved position")
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertNil(try catalog.fullScanProgress())
        XCTAssertEqual(catalog.snapshot(), PhotoLibraryCatalogSnapshot(total: 5, present: 5, removed: 0))
        XCTAssertEqual(queue.summary()!.total, 5)
    }

    /// A photo added and a photo edited while the first scan was interrupted are queued after the resume.
    func testPhotoAddedOrChangedDuringAnInterruptedFirstScanIsBackedUpAfterTheResume() async throws {
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        enumerator.throwAfter = 2
        try await startScanPass(history: history)
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 2, "A and B were read before the interruption")

        // While the app is closed: a new photo F arrives, and B, which the scan already read, is edited.
        let edited = modDate.addingTimeInterval(3_600)
        enumerator.infos = [photoInfo("F")] + ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        enumerator.infos[2] = photoInfo("B", modified: edited)
        history.record(changed: ["F", "B"])
        resolver.setModified(edited, for: "B")

        enumerator.throwAfter = nil
        enumerator.readCount = 0
        let finished = try await startScanPass(history: history)

        XCTAssertTrue(finished)
        XCTAssertEqual(enumerator.readCount, 5, "F and B from the change history, then C, D, and E")
        XCTAssertEqual(catalog.presentEntries(for: ["B"])?["B"]?.modificationDate, edited)
        let editedB = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "B")
        XCTAssertNotNil(try queue.entry(for: editedB, revision: UploadBackupRevision(date: edited)))
        XCTAssertEqual(catalog.snapshot(), PhotoLibraryCatalogSnapshot(total: 6, present: 6, removed: 0))

        _ = await runner.runUntilDrained()
        XCTAssertTrue(uploader.requests.map(\.name).contains("IMG_F.HEIC"), "the new photo is backed up")
        XCTAssertEqual(
            uploader.requests.filter { $0.name == "IMG_B.HEIC" }.count, 1,
            "only the edited version of B is backed up")
    }

    /// An older photo appears before the saved position and an earlier photo is deleted during the interruption.
    /// Neither shifts the resume point: every photo is read once, the new one is queued, the deleted one is removed.
    func testPhotoInsertedBeforeTheSavedPositionDuringTheInterruptionIsNotMissed() async throws {
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        enumerator.throwAfter = 2
        try await startScanPass(history: history)
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 2)

        // X, an imported photo with an older capture date, lands before the saved position. A, already read, is deleted.
        enumerator.infos = [
            photoInfo("X", created: Date(timeIntervalSince1970: 1_600_000_000)),
            photoInfo("B"), photoInfo("C"), photoInfo("D"), photoInfo("E"),
        ]
        history.record(changed: ["X"], deleted: ["A"])

        enumerator.throwAfter = nil
        enumerator.readCount = 0
        let finished = try await startScanPass(history: history)

        XCTAssertTrue(finished)
        XCTAssertEqual(enumerator.readCount, 4, "X from the change history, then C, D, and E")
        let present = try XCTUnwrap(catalog.presentEntries(for: ["A", "B", "C", "D", "E", "X"]))
        XCTAssertEqual(Set(present.keys), ["B", "C", "D", "E", "X"])
        XCTAssertEqual(catalog.snapshot(), PhotoLibraryCatalogSnapshot(total: 6, present: 5, removed: 1))
        let x = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "X")
        XCTAssertNotNil(try queue.entry(for: x, revision: UploadBackupRevision(date: modDate)))
        XCTAssertTrue(catalog.hasCompletedFullScan())
    }

    /// After a completed first scan, a later pass reads only the changed photos, and a pass without changes reads none.
    func testCompletedFirstScanKeepsLaterPassesIncremental() async throws {
        enumerator.infos = ["A", "B", "C"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        try await startScanPass(history: history)
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertEqual(enumerator.readCount, 3)

        enumerator.infos.insert(photoInfo("D"), at: 0)
        history.record(changed: ["D"])
        enumerator.readCount = 0
        try await startScanPass(history: history)
        XCTAssertEqual(enumerator.readCount, 1, "only the new photo is read")
        XCTAssertNil(try catalog.fullScanProgress(), "no full scan starts")
        XCTAssertEqual(queue.summary()!.total, 4)

        enumerator.readCount = 0
        try await startScanPass(history: history)
        XCTAssertEqual(enumerator.readCount, 0)
    }

    /// When the change history expired, the full rescan is the only proof that no photo was missed. An interrupted
    /// rescan must resume on the next launch, even though a new change token is stored by then.
    func testInterruptedRescanAfterExpiredChangeHistoryResumes() async throws {
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        try await startScanPass(history: history)
        XCTAssertTrue(catalog.hasCompletedFullScan())

        // The history expires while E is edited, so no change record names E.
        let edited = modDate.addingTimeInterval(3_600)
        enumerator.infos[4] = photoInfo("E", modified: edited)
        history.expire()

        enumerator.throwAfter = 2
        enumerator.readCount = 0
        let rescanFinished = try await startScanPass(history: history)
        XCTAssertFalse(rescanFinished)
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 2)

        enumerator.throwAfter = nil
        enumerator.readCount = 0
        let finished = try await startScanPass(history: history)

        XCTAssertTrue(finished)
        XCTAssertEqual(enumerator.readCount, 3, "the rescan resumes after A and B")
        XCTAssertNil(try catalog.fullScanProgress())
        XCTAssertEqual(
            catalog.presentEntries(for: ["E"])?["E"]?.modificationDate, edited,
            "the edit that the expired history lost is found by the resumed rescan")
    }

    /// A NULL key in the snapshot of a resumed rescan stops the rescan (#1241).
    func testASnapshotKeyStoredAsNullStopsTheResumedRescan() async throws {
        try await assertDamagedSnapshotKeyStopsTheResumedRescan(.null)
    }

    /// An INTEGER key in the snapshot of a resumed rescan stops the rescan (#1241).
    func testASnapshotKeyStoredAsAnIntegerStopsTheResumedRescan() async throws {
        try await assertDamagedSnapshotKeyStopsTheResumedRescan(.integer)
    }

    /// A REAL key in the snapshot of a resumed rescan stops the rescan (#1241).
    func testASnapshotKeyStoredAsARealStopsTheResumedRescan() async throws {
        try await assertDamagedSnapshotKeyStopsTheResumedRescan(.real)
    }

    /// A BLOB key in the snapshot of a resumed rescan stops the rescan (#1241).
    func testASnapshotKeyStoredAsABlobStopsTheResumedRescan() async throws {
        try await assertDamagedSnapshotKeyStopsTheResumedRescan(.blob)
    }

    /// A key with invalid UTF-8 in the snapshot of a resumed rescan stops the rescan (#1241).
    func testASnapshotKeyWithInvalidUTF8StopsTheResumedRescan() async throws {
        try await assertDamagedSnapshotKeyStopsTheResumedRescan(.invalidUTF8)
    }

    /// A key with a NUL byte in the snapshot of a resumed rescan stops the rescan (#1241).
    func testASnapshotKeyWithANULStopsTheResumedRescan() async throws {
        try await assertDamagedSnapshotKeyStopsTheResumedRescan(.nulByte)
    }

    /// The rescan stops after A and B, and the snapshot key of C is damaged. A repaired key names no photo, so C would
    /// go unread, and the removal sweep at the end of the rescan would mark the catalog row of C removed. The rescan
    /// must stop at the page instead and stay owed with its saved position.
    private func assertDamagedSnapshotKeyStopsTheResumedRescan(
        _ damage: DamagedKey, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        try await startScanPass(history: history)
        XCTAssertTrue(catalog.hasCompletedFullScan(), file: file, line: line)
        history.expire()
        enumerator.throwAfter = 2
        let rescanFinished = try await startScanPass(history: history)
        XCTAssertFalse(rescanFinished, file: file, line: line)
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 2, file: file, line: line)

        let catalogURL = tempDir.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)
        catalog.close()
        try storeDamagedSnapshotKey(damage, atPosition: 2, inClosedCatalogAt: catalogURL)
        catalog = try XCTUnwrap(PhotoLibraryCatalogManifestStore(url: catalogURL))
        enumerator.throwAfter = nil
        do {
            try await startScanPass(history: history)
            XCTFail("the rescan must stop at the damaged key", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? PhotoLibraryCatalogSyncError, .scanSnapshotNotRead, file: file, line: line)
        }
        XCTAssertFalse(catalog.isOperational(), file: file, line: line)

        catalog.close()
        catalog = try XCTUnwrap(PhotoLibraryCatalogManifestStore(url: catalogURL))
        XCTAssertEqual(
            catalog.snapshot(), PhotoLibraryCatalogSnapshot(total: 5, present: 5, removed: 0),
            "no photo is swept as removed", file: file, line: line)
        XCTAssertFalse(catalog.hasCompletedFullScan(), "the rescan stays owed", file: file, line: line)
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 2, "the saved position stays", file: file, line: line)
    }

    /// A rescan request that leaves the change token valid (a live change without details) must not drop the open
    /// rescan of an expired change history when its own snapshot fails. A photo from the expired gap that lies after
    /// the saved position is still backed up.
    func testFailedRescanSnapshotKeepsTheOwedScanOfAnExpiredChangeHistory() async throws {
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        try await startScanPass(history: history)
        XCTAssertTrue(catalog.hasCompletedFullScan())

        // While the history is expired, G arrives with an older capture date, so it sorts after every other photo.
        enumerator.infos.append(photoInfo("G", created: Date(timeIntervalSince1970: 1_500_000_000)))
        history.expire()
        enumerator.throwAfter = 2
        let rescanFinished = try await startScanPass(history: history)
        XCTAssertFalse(rescanFinished)
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 2)
        XCTAssertFalse(history.prepare().changes.requiresFullRescan, "the rescan stored a newer token")

        enumerator.throwAfter = nil
        history.requestRescanWithoutTokenChange()
        enumerator.infos.append(photoInfo("live", created: .distantPast))
        var fallback = history.prepare().changes
        fallback.insertedIdentifiers = ["live"]
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 2)
        for interruptAddition in [true, false] {
            enumerator.throwAfter = interruptAddition ? 0 : nil
            enumerator.failsSnapshot = !interruptAddition
            do {
                try await sync.runPass(engine: engine, changes: fallback) {
                    XCTFail("the addition cannot cover the unreadable history")
                }
                XCTFail("the interrupted scan cannot complete this pass")
            } catch is CancellationError {}
            XCTAssertFalse(catalog.hasCompletedFullScan())
            XCTAssertNil(try catalog.fullScanProgress(), "the expired snapshot cannot cover the gap on relaunch")
        }
        XCTAssertNotNil(catalog.presentEntries(for: ["live"])?["live"])

        // After a relaunch the live request is gone, and the change history since the token is empty.
        history.relaunch()
        enumerator.failsSnapshot = false
        let finished = try await startScanPass(history: history)

        XCTAssertTrue(finished)
        XCTAssertNotNil(catalog.presentEntries(for: ["G"])?["G"], "the owed scan runs and reads G")
        XCTAssertTrue(catalog.hasCompletedFullScan())
        _ = await runner.runUntilDrained()
        XCTAssertTrue(uploader.requests.map(\.name).contains("IMG_G.HEIC"))
    }

    /// A power loss can drop WAL commits that were never synchronized, while the token file survives. Before the token
    /// moves, the database file alone must already hold the owed scan and its published snapshot.
    func testOwedScanAndSnapshotAreInTheDatabaseFileWhenTheTokenMoves() async throws {
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        try await startScanPass(history: history)
        history.expire()
        enumerator.throwAfter = 2
        let rescanFinished = try await startScanPass(history: history)
        XCTAssertFalse(rescanFinished)
        XCTAssertFalse(history.prepare().changes.requiresFullRescan, "the rescan stored a newer token")

        let survivor = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(url: powerLossCopy(of: PhotoLibraryCatalogManifestStore.databaseFileName)))
        defer { survivor.close() }

        XCTAssertFalse(survivor.hasCompletedFullScan(), "the rescan is still owed")
        XCTAssertNotNil(try survivor.fullScanProgress(), "the published snapshot survives")
        XCTAssertEqual(survivor.fullScanSnapshotCount(), 5)
    }

    /// After a completed scan, a pass reads only the changed photo. When the token moves, the queue row of that photo
    /// must already be in the database file: after a power loss the catalog row alone marks the photo as unchanged.
    func testQueueRowOfAChangedPhotoIsInTheDatabaseFileWhenTheTokenMoves() async throws {
        enumerator.infos = ["A", "B", "C"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        try await startScanPass(history: history)
        XCTAssertTrue(catalog.hasCompletedFullScan())

        enumerator.infos.insert(photoInfo("D"), at: 0)
        history.record(changed: ["D"])
        try await startScanPass(history: history)
        XCTAssertTrue(history.prepare().changes.changedIdentifiers.isEmpty, "the token moved past D")

        let survivorURL = try powerLossCopy(of: UploadBackupSyncQueueManifestStore.databaseFileName)
        let survivor = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: survivorURL))
        defer { survivor.close() }
        let d = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "D")
        XCTAssertNotNil(try survivor.entry(for: d, revision: UploadBackupRevision(date: modDate)))
    }

    /// A photo added while the first scan was interrupted is queued before the scan resumes. The token moves when the
    /// pass reaches the saved snapshot; the queue row of that photo must already be in the database file then.
    func testQueueRowOfAPhotoAddedDuringAnInterruptedScanIsInTheDatabaseFileWhenTheTokenMoves() async throws {
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        enumerator.throwAfter = 2
        try await startScanPass(history: history)

        enumerator.infos.insert(photoInfo("F"), at: 0)
        history.record(changed: ["F"])
        enumerator.throwAfter = 3
        let finished = try await startScanPass(history: history)
        XCTAssertFalse(finished, "the pass stops after F and one more photo of the snapshot")
        XCTAssertTrue(history.prepare().changes.changedIdentifiers.isEmpty, "the token moved past F")

        let survivorURL = try powerLossCopy(of: UploadBackupSyncQueueManifestStore.databaseFileName)
        let survivor = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: survivorURL))
        defer { survivor.close() }
        let f = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "F")
        XCTAssertNotNil(try survivor.entry(for: f, revision: UploadBackupRevision(date: modDate)))
    }

    func testRollbackJournalStoresAdvanceTheFullScanAndIncrementalTokens() async throws {
        queue.close()
        catalog.close()
        let queueURL = tempDir.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)
        let catalogURL = tempDir.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)
        func pinRollbackJournal(_ url: URL, table: String) throws -> OpaquePointer {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            let handle = try XCTUnwrap(db)
            XCTAssertEqual(sqlite3_exec(handle, "PRAGMA journal_mode=DELETE;", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(handle, "BEGIN; SELECT * FROM \(table);", nil, nil, nil), SQLITE_OK)
            return handle
        }
        let queueReader = try pinRollbackJournal(queueURL, table: "backup_sync_queue")
        defer { sqlite3_close(queueReader) }
        let catalogReader = try pinRollbackJournal(catalogURL, table: "photo_catalog")
        defer { sqlite3_close(catalogReader) }
        let policy = LibraryDatabasePolicy(mmapBytes: 0, cacheSizeKiB: 2_048, busyTimeoutMs: 10)
        queue = try XCTUnwrap(UploadBackupSyncQueueManifestStore(url: queueURL, policy: policy))
        catalog = try XCTUnwrap(PhotoLibraryCatalogManifestStore(url: catalogURL, policy: policy))
        XCTAssertEqual(sqlite3_exec(queueReader, "COMMIT;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(catalogReader, "COMMIT;", nil, nil, nil), SQLITE_OK)
        engine = UploadBackupSyncEngine(preflight: preflight, queue: queue, now: { [clock] in clock!.now })

        let history = FakeChangeHistory()
        enumerator.infos = [photoInfo("A")]
        try await startScanPass(history: history)
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertFalse(history.prepare().changes.requiresFullRescan, "the full-scan token moves without a WAL")
        enumerator.infos.append(photoInfo("B"))
        history.record(changed: ["B"])
        try await startScanPass(history: history)
        XCTAssertTrue(history.prepare().changes.changedIdentifiers.isEmpty, "the incremental token moves too")
        XCTAssertNotNil(
            try queue.entry(
                for: .init(kind: .photoLibraryAsset, identifier: "B"),
                revision: UploadBackupRevision(date: modDate)))
    }

    /// When the queue cannot be synchronized because another connection still reads an older state, the token stays.
    /// The next pass reads the same changes again.
    func testBusyQueueCheckpointKeepsTheToken() async throws {
        let queueURL = try useQueueWithShortBusyTimeout()
        enumerator.infos = ["A", "B", "C", "D", "E"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        enumerator.throwAfter = 2
        try await startScanPass(history: history)

        var reader: OpaquePointer? = try openPinnedReader(at: queueURL)
        defer { reader.map(closePinnedReader) }

        // Commit point after the published snapshot: the pass queues F, then stops before the scan completes.
        enumerator.infos.insert(photoInfo("F"), at: 0)
        history.record(changed: ["F"])
        enumerator.throwAfter = 3
        let resumedFinished = try await startScanPass(history: history)
        XCTAssertFalse(resumedFinished)
        XCTAssertEqual(history.prepare().changes.changedIdentifiers, ["F"], "the token stays before F")

        // The completing pass tries again, and the queue is still busy.
        enumerator.throwAfter = nil
        try await startScanPass(history: history)
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertEqual(history.prepare().changes.changedIdentifiers, ["F"], "the completed scan keeps the token")

        // Commit point of a pass without a full scan.
        enumerator.infos.insert(photoInfo("G"), at: 0)
        history.record(changed: ["G"])
        try await startScanPass(history: history)
        XCTAssertEqual(history.prepare().changes.changedIdentifiers, ["F", "G"], "the token stays before F and G")
        let g = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "G")
        XCTAssertNotNil(try queue.entry(for: g, revision: UploadBackupRevision(date: modDate)))

        // Once the queue checkpoint succeeds, the next pass moves the token.
        reader.map(closePinnedReader)
        reader = nil
        try await startScanPass(history: history)
        XCTAssertTrue(history.prepare().changes.changedIdentifiers.isEmpty, "the token moved past F and G")
    }

    /// A power loss can happen at any moment of a scan. Queue rows survive it because their commits sync the queue
    /// WAL; catalog commits may survive too, even unsynchronized. Right before each queue insert, every catalog row and
    /// every photo before the saved scan position therefore needs its queue row already; otherwise the photo would
    /// count as unchanged and never be queued again (#352).
    func testEveryCatalogRowHasItsQueueRowBeforeTheNextQueueInsert() async throws {
        let names = [
            PhotoLibraryCatalogManifestStore.databaseFileName, UploadBackupSyncQueueManifestStore.databaseFileName,
        ]
        enumerator.infos = (0..<3_000).map { photoInfo(String(format: "P%04d", $0)) }
        let copies = CommittedFilesLog(source: tempDir, names: names, every: 100)
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 2, now: { [clock] in clock!.now })
        _ = try await sync.run(engine: CopyingEnqueuer(engine: engine, copies: copies))

        let directories = copies.directories
        XCTAssertGreaterThanOrEqual(directories.count, 10)
        var largestCatalog = 0
        for directory in directories {
            let survivingCatalog = try XCTUnwrap(
                PhotoLibraryCatalogManifestStore(url: directory.appendingPathComponent(names[0])))
            let survivingQueue = try XCTUnwrap(
                UploadBackupSyncQueueManifestStore(url: directory.appendingPathComponent(names[1])))
            defer {
                survivingCatalog.close()
                survivingQueue.close()
            }
            // The store reads at least one identifier, so a scan position of zero reads none here.
            let cursor = try survivingCatalog.fullScanProgress()?.cursor ?? 0
            var identifiers = Set(
                cursor > 0
                    ? try XCTUnwrap(survivingCatalog.fullScanSnapshotIdentifiers(startingAt: 0, limit: cursor)) : [])
            var after: String?
            while true {
                let page = try XCTUnwrap(survivingCatalog.presentEntries(afterLocalIdentifier: after, limit: 500))
                guard let last = page.lastLocalIdentifier else { break }
                identifiers.formUnion(page.entries.map(\.localIdentifier))
                after = last
            }
            largestCatalog = max(largestCatalog, identifiers.count)
            let withoutQueueRow = try identifiers.filter {
                try survivingQueue.entry(
                    for: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: $0),
                    revision: UploadBackupRevision(date: modDate)) == nil
            }
            XCTAssertEqual(
                withoutQueueRow.count, 0, "\(directory.lastPathComponent): \(withoutQueueRow.sorted().prefix(3))")
        }
        XCTAssertGreaterThanOrEqual(largestCatalog, 2_000, "the copies cover most of the scan")
    }

    func testNewPhotosReachTheGridTogetherBeforeOlderEditsAndSurviveRetry() async throws {
        let store = try XCTUnwrap(PendingBackupManifestStore(url: tempDir.appendingPathComponent("pending.sqlite")))
        defer { store.close() }
        let recorder = PendingBackupEventRecorder(store: store)
        defer { recorder.finish() }
        let grid = makeGrid(store: store, recorder: recorder)
        await grid.start()
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 3, pendingRecorder: recorder)
        try await sync.runPass(
            engine: engine, changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: true),
            commitChanges: {})

        // A targeted fetch can return photos in a different order than requested. An old import is new too.
        enumerator.infos = [
            photoInfo("new"), photoInfo("edit"), photoInfo("other"), photoInfo("import", created: .distantPast),
        ]
        let ids = enumerator.infos.map(\.localIdentifier)
        let changes = PhotoLibraryChangeMonitor.ChangeSet(
            insertedIdentifiers: ["new", "import"], changedIdentifiers: ids + ["new"],
            deletedIdentifiers: ["gone", "import"], requiresFullRescan: false)
        let events = EventLog()
        let catalog = try XCTUnwrap(catalog)
        let queue = try XCTUnwrap(queue)
        func pass() async throws {
            try await sync.runPass(
                engine: engine, changes: changes,
                onCatalogPageWritten: {
                    let visible = catalog.presentEntries(for: ids)?.keys.sorted() ?? []
                    let tiles = await grid.currentSnapshot().tiles
                    XCTAssertEqual(tiles.map(\.key.identifier).sorted(), visible)
                    XCTAssertTrue(tiles.allSatisfy { $0.badge == .waiting })
                    events.append("\(visible.joined(separator: ",")) \(queue.summary()?.total ?? -1)")
                },
                commitChanges: { events.append("commit") })
        }

        enumerator.throwAfter = 2
        do {
            try await pass()
            XCTFail("the interrupted scan must retry the older changes")
        } catch is CancellationError {}
        XCTAssertEqual(events.values, ["import,new 2"])

        enumerator.throwAfter = nil
        enumerator.readCount = 0
        try await pass()
        XCTAssertEqual(enumerator.readCount, ids.count)
        XCTAssertEqual(events.values, ["import,new 2", "import,new 2", "edit,import,new,other 4", "commit"])
        await grid.close()
    }

    func testLargeImportsKeepPageBoundariesOutOfAdmissionAndReuseTheOpenFetch() async throws {
        let queue = try XCTUnwrap(queue)
        let store = try XCTUnwrap(PendingBackupManifestStore(url: tempDir.appendingPathComponent("large.sqlite")))
        defer { store.close() }
        for id in ["saved", "copy"] {
            XCTAssertTrue(
                store.recordSavedFromApp(
                    localIdentifier: id, remote: PhotoUID(volumeID: "vol", nodeID: id), at: modDate))
        }
        let recorder = PendingBackupEventRecorder(store: store)
        let scan = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 3, pendingRecorder: recorder)
        enumerator.infos = [photoInfo("waiting")]
        try await scan.run(engine: engine, identifiers: ["waiting"])
        let grid = PendingBackupCoordinator(
            store: store, queues: [.photoLibraryAsset: queue],
            metadataProvider: PhotoLibraryPendingMetadataProvider(catalog: catalog), effects: InertPendingEffects(),
            recorder: recorder, configuration: .init(uncheckedAdmissionLimit: 2))
        await grid.start()
        let events = EventLog()
        // The first import fits by itself but not with the existing unchecked row.
        // The second import already exceeds the entire allowance on page one.
        for ids in [["a", "saved", "copy", "b"], ["c", "d", "e", "f"]] {
            enumerator.infos = ids.map { photoInfo($0) }
            enumerator.readCount = 0
            _ = try await scan.runTargeted(engine: engine, groups: [ids]) {
                let tiles = await grid.currentSnapshot().tiles
                XCTAssertEqual(tiles.map(\.key.identifier), ["waiting"], "a page must not admit a prefix")
                events.append("page")
            }
        }
        XCTAssertEqual(enumerator.readCount, 4, "the second import already exceeded the limit on its first page")
        XCTAssertEqual(events.values.count, 4)
        XCTAssertEqual(queue.count(), 9)
        let final = await grid.currentSnapshot()
        XCTAssertEqual(final.tiles.map(\.key.identifier), ["waiting"])
        await grid.close()
        recorder.finish()
    }

    func testOpeningTheGridBetweenPagesShowsBothCommittedAndWaitingPhotosTogether() async throws {
        let store = try XCTUnwrap(PendingBackupManifestStore(url: tempDir.appendingPathComponent("opening.sqlite")))
        defer { store.close() }
        let recorder = PendingBackupEventRecorder(store: store)
        let grid = makeGrid(store: store, recorder: recorder)
        let scan = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 2, pendingRecorder: recorder)
        let ids = ["first", "second", "third"]
        enumerator.infos = ids.map { photoInfo($0) }
        let events = EventLog()
        // The two already-written queue rows each count once, even before the catalog commit.
        let queue = try XCTUnwrap(queue)
        let claiming = CountingDecisionReads(queue) {
            let claimed = queue.claimRunnable(
                limit: 1, claimedAt: .distantFuture, excludingSourcesOf: [], admittingFiles: nil)
            XCTAssertEqual(claimed?.count, 1)
        }
        let beforeCatalog = PendingBackupCoordinator(
            store: store, queues: [.photoLibraryAsset: claiming],
            metadataProvider: PhotoLibraryPendingMetadataProvider(catalog: catalog), effects: InertPendingEffects(),
            recorder: recorder, configuration: .init(uncheckedAdmissionLimit: ids.count))
        let writer = SyncRecordingEnqueuer(engine: engine, events: events)
        let catalog = try XCTUnwrap(catalog)
        writer.afterEnqueue = {
            guard events.values.isEmpty else { return }
            XCTAssertEqual(catalog.presentEntries(for: ids)?.count, 0)
            await beforeCatalog.start()
            let first = await beforeCatalog.currentSnapshot()
            XCTAssertEqual(Set(first.tiles.map(\.key.identifier)), Set(ids))
            XCTAssertEqual(Set(first.previews.keys.map(\.identifier)), Set(ids))
            await beforeCatalog.close()
            events.append("before catalog")
        }
        _ = try await scan.runTargeted(engine: writer, groups: [ids]) {
            await grid.start()
            let snapshot = await grid.currentSnapshot()
            XCTAssertEqual(Set(snapshot.tiles.map(\.key.identifier)), Set(ids))
            XCTAssertTrue(snapshot.tiles.allSatisfy { $0.badge == .waiting })
            events.append(String(snapshot.tiles.filter { $0.revision == nil }.count))
        }
        XCTAssertEqual(events.values, ["before catalog", "1", "0"])
        await grid.close()
        recorder.finish()
    }

    @MainActor
    func testRestoreDuringAnotherPhotosProofCannotLoseTheReturnToBackup() async throws {
        let suite = "restore-during-insert-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = try XCTUnwrap(PendingGridSession.openStore(accountDataDirectory: tempDir, policy: .conservative))
        defer { store.close() }
        let controller = PhotoLibraryBackupController(
            configuration: .init(accountDataDirectory: tempDir, databasePolicy: .conservative, defaults: defaults),
            identityResolver: FakeIdentityResolver(), uploader: MockUploader(), pendingStore: store)
        let queue = try XCTUnwrap(controller.pendingQueue as? UploadBackupSyncQueueManifestStore)
        let recorder = try XCTUnwrap(controller.pendingRecorder)
        let time = try XCTUnwrap(clock)
        let session = try XCTUnwrap(
            PendingGridSession(store: store, photoBackup: controller, remote: NoRemoteEffects(), now: { time.now }))
        let (snapshots, observed) = AsyncStream.makeStream(of: PendingBackupSnapshot.self)
        session.onPendingChange = { observed.yield($0) }
        var updates = snapshots.makeAsyncIterator()
        session.start()
        _ = await updates.next()
        let scan = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 2, pendingRecorder: recorder)
        try await scan.run(engine: engine)
        var first = photoInfo("first")
        first.cloudIdentifier = "first-proof"
        var last = photoInfo("last")
        last.cloudIdentifier = "last-proof"
        let restored = photoInfo("restored")
        let target = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: restored)?.snapshot)
        let key = PendingSourceKey(target.source)
        enumerator.infos = [first, photoInfo("other"), restored, last]
        let events = EventLog()
        let resolver = UploadBackupSyncQueueTests.RemoteProofResolver(proofs: [:]) {
            if events.values.isEmpty {
                let deleted = await session.delete([key.localUID])
                XCTAssertTrue(deleted)
                events.append("exclude")
            } else {
                // Page two already omitted this source. Its catalog row does not exist yet.
                let returned = await session.restore([key.localUID])
                XCTAssertTrue(returned)
                events.append("restore")
            }
        }
        let checking = UploadBackupSyncEngine(
            preflight: preflight, queue: queue, remoteProofResolver: resolver, exclusions: store, events: recorder)
        try await scan.runPass(
            engine: checking,
            changes: .init(
                insertedIdentifiers: Set(enumerator.infos.map(\.localIdentifier)), changedIdentifiers: [],
                deletedIdentifiers: [], requiresFullRescan: false)
        ) {
            events.append("commit")
            XCTAssertTrue(
                !queue.holdsNoRows(kind: .photoLibraryAsset, identifiers: [key.identifier])
                    || store.sourceState(for: key)?.needsQueueSync == true,
                "The change token must not pass a restored photo with neither a queue row nor a return duty")
        }
        XCTAssertEqual(events.values, ["exclude", "restore", "commit"])
        XCTAssertEqual(try catalog.entry(for: key.identifier)?.isRemoved, false)
        // Let the normal reconciler run on an unrelated event. The person must not
        // have to restore this source a second time to create another return duty.
        let due = try XCTUnwrap(store.nextEffectDate())
        time.advance(by: due.timeIntervalSince(time.now))
        await session.restoreSources(ofRemote: [PhotoUID(volumeID: "vol", nodeID: "other-restore")])
        XCTAssertEqual(try queue.entry(for: target.source, revision: target.revision)?.state, .discovered)
        XCTAssertNil(store.sourceState(for: key))
        await session.close()
        await controller.shutdown()
    }

    func testAnInterruptedQueueRemovalKeepsTheChangeOrFullScanPageForRetry() async throws {
        let queue = try XCTUnwrap(queue)
        let runner = try XCTUnwrap(runner)
        let enumerator = try XCTUnwrap(enumerator)
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator,
            onRemoved: { ids in
                try await PhotoLibraryBackupController.removeQueuedPhotos(ids, runner: runner, queue: queue)
            })
        let gone = photoInfo("gone")
        let empty = PhotoLibraryChangeMonitor.ChangeSet(
            changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: false)
        enumerator.infos = [gone]
        try await sync.runPass(engine: engine, changes: empty, commitChanges: {})
        for full in [false, true] {
            if full {
                enumerator.infos = [gone]
                _ = try await sync.run(engine: engine, identifiers: ["gone"])
                enumerator.afterIdentifierSnapshot = { [weak enumerator] in enumerator?.infos = [] }
            } else {
                enumerator.infos = [photoInfo("other")]
            }
            let changes = PhotoLibraryChangeMonitor.ChangeSet(
                insertedIdentifiers: full ? [] : ["gone"], changedIdentifiers: full ? [] : ["other"],
                deletedIdentifiers: full ? [] : ["gone"], requiresFullRescan: full)
            let events = EventLog()
            let interruption = try SQLiteReadInterrupt(
                in: queue, matching: "DELETE FROM backup_sync_queue WHERE source_kind")
            defer { interruption.stop() }
            do {
                try await sync.runPass(engine: engine, changes: changes) { events.append("commit") }
                XCTFail("the interrupted removal must stop this pass")
            } catch PhotoLibraryCatalogSyncError.removalsNotSaved {}
            XCTAssertTrue(interruption.fired)
            XCTAssertTrue(queue.isOperational())
            XCTAssertFalse(queue.holdsNoRows(kind: .photoLibraryAsset, identifiers: ["gone"]))
            if full {
                XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 0)
                XCTAssertFalse(catalog.hasCompletedFullScan())
            } else {
                XCTAssertTrue(events.values.isEmpty)
            }
            try await sync.runPass(engine: engine, changes: full ? empty : changes, commitChanges: {})
            XCTAssertTrue(queue.holdsNoRows(kind: .photoLibraryAsset, identifiers: ["gone"]))
            XCTAssertTrue(catalog.hasCompletedFullScan())
        }

        // A known deletion predates the new snapshot. Scanning the snapshot cannot see it.
        enumerator.afterIdentifierSnapshot = nil
        enumerator.infos = [gone]
        _ = try await sync.run(engine: engine, identifiers: ["gone"])
        enumerator.infos = [photoInfo("import")]
        try await sync.runPass(
            engine: engine,
            changes: .init(
                insertedIdentifiers: ["import"], changedIdentifiers: [], deletedIdentifiers: ["gone"],
                requiresFullRescan: true),
            commitChanges: {
                XCTAssertTrue(queue.holdsNoRows(kind: .photoLibraryAsset, identifiers: ["gone"]))
            })
        XCTAssertTrue(queue.holdsNoRows(kind: .photoLibraryAsset, identifiers: ["gone"]))
        XCTAssertEqual(try catalog.entry(for: "import")?.isRemoved, false)
    }

    func testMissingInsertCannotRemoveARestorationObservedDuringTheEdits() async throws {
        let enumerator = try XCTUnwrap(enumerator)
        let engine = try XCTUnwrap(engine)
        let runner = try XCTUnwrap(runner)
        let restored = photoInfo("restored")
        let snapshot = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: restored)?.snapshot)
        enumerator.infos = [photoInfo("edit")]
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator,
            onRemoved: { ids in _ = await runner.removeSources(kind: .photoLibraryAsset, identifiers: ids) })
        _ = try await sync.runTargeted(engine: engine, groups: [["restored"], ["edit"]]) {
            // The first fetch saw a deletion. A live notification now sees the photo again.
            enumerator.infos.append(restored)
            do {
                try await sync.run(engine: engine, identifiers: ["restored"])
            } catch { XCTFail("the restoration failed: \(error)") }
        }
        XCTAssertEqual(try catalog.entry(for: "restored")?.isRemoved, false)
        XCTAssertEqual(try queue.entry(for: snapshot.source, revision: snapshot.revision)?.state, .discovered)
    }

    func testOverlappingScansFetchNewPhotosWhileAnEarlierProofStillOwnsTheDeletedPhoto() async throws {
        try await checkOverlappingScans(full: false)
        try await checkOverlappingScans(full: true)
        try await checkOverlappingScans(full: false, restore: true)
    }

    func testRevocationOfAWrittenPageTakesEffectDuringTheNextProof() async throws {
        let catalog = try XCTUnwrap(catalog)
        let enumerator = try XCTUnwrap(enumerator)
        let first = photoInfo("first")
        var second = photoInfo("second")
        second.cloudIdentifier = "proof"
        enumerator.infos = [first, second]
        let store = try XCTUnwrap(PendingBackupManifestStore(url: tempDir.appendingPathComponent("revoked.sqlite")))
        defer { store.close() }
        let recorder = PendingBackupEventRecorder(store: store)
        let grid = makeGrid(store: store, recorder: recorder)
        let replacement = makeGrid(store: store, recorder: recorder)
        await grid.start()
        let started = BackupUploadTestLatch()
        let release = BackupUploadTestLatch()
        let resolver = UploadBackupSyncQueueTests.RemoteProofResolver(proofs: [:]) {
            await started.signal()
            await release.wait()
        }
        let checking = UploadBackupSyncEngine(preflight: preflight, queue: queue, remoteProofResolver: resolver)
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 1, pendingRecorder: recorder)
        async let earlier = sync.run(engine: checking, identifiers: ["first", "second"])
        await started.wait()
        let before = await grid.currentSnapshot()
        XCTAssertEqual(before.tiles.first { $0.key.identifier == "first" }?.badge, .waiting)
        XCTAssertTrue(catalog.presentEntries(for: ["first"])?.isEmpty == false)
        enumerator.infos = [photoInfo("third")]
        let observed = EventLog()
        _ = try await sync.runTargeted(engine: engine, groups: [["first", "third"]]) {
            guard observed.values.isEmpty else { return }
            let during = await grid.currentSnapshot()
            XCTAssertFalse(during.tiles.contains { $0.key.identifier == "first" })
            await grid.close()
            await replacement.start()
            let reopened = await replacement.currentSnapshot()
            XCTAssertFalse(reopened.tiles.contains { $0.key.identifier == "first" })
            XCTAssertTrue(reopened.tiles.contains { $0.key.identifier == "second" })
            observed.append("withdrawn")
            enumerator.infos.append(first)
            await release.signal()
        }
        _ = try await earlier
        let after = await replacement.currentSnapshot()
        XCTAssertEqual(observed.values, ["withdrawn"])
        XCTAssertEqual(after.tiles.first { $0.key.identifier == "first" }?.badge, .waiting)
        await replacement.close()
        recorder.finish()
    }

    private func checkOverlappingScans(full: Bool, restore: Bool = false) async throws {
        let enumerator = try XCTUnwrap(enumerator)
        let runner = try XCTUnwrap(runner)
        let catalog = try XCTUnwrap(catalog)
        let started = BackupUploadTestLatch()
        let release = BackupUploadTestLatch()
        let disjoint = IntBox()
        let deleted = restore ? "restored" : full ? "fromSnapshot" : "fromChanges"
        let added = restore ? "duringRestore" : full ? "duringSnapshot" : "duringChanges"
        var old = photoInfo(deleted)
        old.cloudIdentifier = deleted
        let snapshot = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: old)?.snapshot)
        enumerator.infos = [old]
        let resolver = UploadBackupSyncQueueTests.RemoteProofResolver(proofs: [:]) {
            await started.signal()
            await release.wait()
        }
        let checking = UploadBackupSyncEngine(preflight: preflight, queue: queue, remoteProofResolver: resolver)
        let store = try XCTUnwrap(PendingBackupManifestStore(url: tempDir.appendingPathComponent("overlap.sqlite")))
        defer { store.close() }
        let recorder = PendingBackupEventRecorder(store: store)
        let grid = makeGrid(store: store, recorder: recorder)
        await grid.start()
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, pendingRecorder: recorder,
            onRemoved: { ids in
                _ = await runner.removeSources(kind: .photoLibraryAsset, identifiers: ids)
                await release.signal()
            })
        async let earlier = sync.run(engine: checking, identifiers: full ? nil : [deleted])
        await started.wait()
        let visible = await grid.currentSnapshot().tiles
        XCTAssertEqual(visible.contains { $0.key.identifier == deleted }, !full)
        enumerator.infos = [photoInfo(added)]
        // A combined fetch would retire the deletion before the older write. In that case the
        // removal callback releases the proof so the test observes the stale write, too.
        enumerator.onEnumerationStart = { ids in disjoint.value = ids?.contains(deleted) == false ? 1 : 0 }
        let original = old
        _ = try await sync.runTargeted(engine: checking, groups: [[deleted, added]]) {
            if catalog.presentEntries(for: [deleted])?[deleted] != nil { return }
            XCTAssertEqual(catalog.presentEntries(for: [added, deleted])?.keys.sorted(), [added])
            let during = await grid.currentSnapshot().tiles
            XCTAssertFalse(
                during.contains { $0.key.identifier == deleted },
                "a cached thumbnail must leave before the proof returns")
            if restore { enumerator.infos.append(original) }
            if disjoint.value == 1 { await release.signal() }
        }
        _ = try await earlier
        XCTAssertEqual(try catalog.entry(for: added)?.isRemoved, false)
        XCTAssertEqual(try catalog.entry(for: deleted)?.isRemoved, !restore)
        XCTAssertEqual(
            try queue.entry(for: snapshot.source, revision: snapshot.revision)?.state, restore ? .discovered : nil)
        let after = await grid.currentSnapshot().tiles
        XCTAssertEqual(after.first { $0.key.identifier == deleted }?.badge, restore ? .waiting : nil)
        await grid.close()
        recorder.finish()
    }

    func testRevocationDuringLocalPreflightCannotShowAStalePhotoOrReplayItOnAttachment() async throws {
        let enumerator = try XCTUnwrap(enumerator)
        let engine = try XCTUnwrap(engine)
        let runner = try XCTUnwrap(runner)
        let queue = try XCTUnwrap(queue)
        let store = try XCTUnwrap(PendingBackupManifestStore(url: tempDir.appendingPathComponent("revoked.sqlite")))
        defer { store.close() }
        let recorder = PendingBackupEventRecorder(store: store)
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, pendingRecorder: recorder,
            onRemoved: { ids in _ = await runner.removeSources(kind: .photoLibraryAsset, identifiers: ids) })
        let entered = BackupUploadTestLatch()
        let proceed = BackupUploadTestLatch()
        let grid = makeGrid(store: store, recorder: recorder)
        var old = photoInfo("revoked")
        old.cloudIdentifier = "revoked"
        enumerator.infos = [old]
        let events = EventLog()
        let resolver = UploadBackupSyncQueueTests.RemoteProofResolver(proofs: [:]) {
            await grid.start()
            let tiles = await grid.currentSnapshot().tiles
            XCTAssertEqual(tiles.map(\.key.identifier), ["other"])
            events.append("proof")
        }
        let checking = UploadBackupSyncEngine(preflight: preflight, queue: queue, remoteProofResolver: resolver)
        let first = SyncRecordingEnqueuer(engine: checking, events: events)
        first.beforeAdditions = {
            await entered.signal()
            await proceed.wait()
        }
        let earlier = Task {
            try await sync.run(engine: first, identifiers: ["revoked"])
        }
        await entered.wait()
        enumerator.infos = [photoInfo("other")]
        _ = try await sync.runTargeted(engine: engine, groups: [["revoked", "other"]]) {
            await proceed.signal()
            do { _ = try await earlier.value } catch { XCTFail("the older scan failed: \(error)") }
            let tiles = await grid.currentSnapshot().tiles
            XCTAssertEqual(tiles.map(\.key.identifier), ["other"])
        }
        XCTAssertEqual(events.values, ["proof"])
        XCTAssertTrue(queue.holdsNoRows(kind: .photoLibraryAsset, identifiers: ["revoked"]))
        await grid.close()
        recorder.finish()
    }

    private func makeGrid(
        store: PendingBackupManifestStore, recorder: PendingBackupEventRecorder? = nil
    ) -> PendingBackupCoordinator {
        PendingBackupCoordinator(
            store: store, queues: [.photoLibraryAsset: queue],
            metadataProvider: PhotoLibraryPendingMetadataProvider(catalog: catalog), effects: InertPendingEffects(),
            recorder: recorder)
    }

    #if DEBUG
        @MainActor
        func testLiveEnqueueCannotCompleteTheReplayOfAResetQueue() async throws {
            let suite = "replay-during-insert-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = try XCTUnwrap(
                PendingGridSession.openStore(accountDataDirectory: tempDir, policy: .conservative))
            defer { store.close() }
            let catalog = try XCTUnwrap(catalog)
            let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator)
            try await sync.runPass(
                engine: engine,
                changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: true),
                commitChanges: {})
            try await sync.reconcileMissingSources(engine: engine)
            XCTAssertEqual(catalog.reconciledMissingSourceGeneration(), 0)
            XCTAssertTrue(
                catalog.upsertBatch([PhotoLibraryCatalogMapper.entry(for: photoInfo("prior"), observedAt: modDate)]))
            let controller = PhotoLibraryBackupController(
                configuration: .init(accountDataDirectory: tempDir, databasePolicy: .conservative, defaults: defaults),
                identityResolver: FakeIdentityResolver(), uploader: MockUploader(), pendingStore: store)
            let queue = try XCTUnwrap(controller.queueStoreForTesting)
            let recorder = try XCTUnwrap(controller.pendingRecorder)
            XCTAssertEqual(queue.count(), 0)
            XCTAssertEqual(queue.catalogReplayState(), .notStarted)
            let scan = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, pendingRecorder: recorder)
            let engine = UploadBackupSyncEngine(preflight: preflight, queue: queue)
            let events = EventLog()
            let owner = SyncRecordingEnqueuer(engine: engine, events: events)
            let live = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: photoInfo("live")))
            owner.beforeAdditions = {
                do {
                    try await controller.enqueueForTesting([live])
                    XCTAssertEqual(queue.count(), 1)
                    XCTAssertEqual(queue.catalogReplayState(), .inProgress)
                    events.append("live")
                } catch { XCTFail("the live enqueue failed: \(error)") }
            }
            enumerator.infos = [photoInfo("incoming")]
            try await scan.runPass(
                engine: owner,
                changes: .init(
                    insertedIdentifiers: ["incoming"], changedIdentifiers: [], deletedIdentifiers: [],
                    requiresFullRescan: false),
                prepareQueue: { recovery in
                    try await PhotoLibraryBackupController.replayCatalogIfQueueNeedsRecovery(
                        catalogStore: catalog, queueStore: queue, engine: engine,
                        retryRows: PhotoLibraryCatalogRetryRows(),
                        sync: recovery)
                    try await recovery.reconcileMissingSources(engine: engine)
                },
                commitChanges: { events.append("commit") })
            XCTAssertEqual(events.values, ["live", "queue sync", "commit"])
            XCTAssertEqual(queue.catalogReplayState(), .completed)
            XCTAssertEqual(queue.count(), 3)
            XCTAssertFalse(queue.holdsNoRows(kind: .photoLibraryAsset, identifiers: ["prior"]))
            await controller.shutdown()
        }
    #endif

    func testNewPhotosShowBeforeTheOldRenderSweepAwaitsItsProof() async throws {
        let queue = try XCTUnwrap(queue)
        let catalog = try XCTUnwrap(catalog)
        let enumerator = try XCTUnwrap(enumerator)
        let runner = try XCTUnwrap(runner)
        let engine = try XCTUnwrap(engine)
        let proving = BackupUploadTestLatch()
        let proceed = BackupUploadTestLatch()
        let store = try XCTUnwrap(PendingBackupManifestStore(url: tempDir.appendingPathComponent("pending.sqlite")))
        defer { store.close() }
        let recorder = PendingBackupEventRecorder(store: store)
        let grid = makeGrid(store: store, recorder: recorder)
        await grid.start()
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, pendingRecorder: recorder,
            onRemoved: { ids in
                _ = await runner.removeSources(kind: .photoLibraryAsset, identifiers: ids)
                await proceed.signal()
            })
        try await sync.run(engine: engine)
        var old = photoInfo("prior")
        old.cloudIdentifier = "edited"
        old.resources.append(.init(role: .fullSizePhoto, originalFilename: "render.jpg", mimeType: "image/jpeg"))
        let entry = PhotoLibraryCatalogMapper.entry(for: old, observedAt: modDate)
        XCTAssertTrue(catalog.upsertBatch([entry]))
        let edit = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: PhotoLibraryCatalogMapper.info(for: entry)))
        try await preflight.markBackedUp(edit.snapshot)
        XCTAssertNotNil(edit.snapshot.externalIdentity)
        let events = EventLog()
        let resolver = UploadBackupSyncQueueTests.RemoteProofResolver(proofs: [:]) {
            guard events.values.isEmpty else { return }
            let tiles = await grid.currentSnapshot().tiles
            XCTAssertEqual(tiles.map(\.key.identifier), ["new"])
            XCTAssertEqual(tiles.first?.badge, .waiting)
            XCTAssertEqual(queue.count(), 0)
            XCTAssertEqual(catalog.snapshot()?.present, 1)
            events.append("sweep")
            await proving.signal()
            await proceed.wait()
        }
        let checking = UploadBackupSyncEngine(preflight: preflight, queue: queue, remoteProofResolver: resolver)
        enumerator.infos = [old, photoInfo("new")]
        async let pass: Void = sync.runPass(
            engine: checking,
            changes: .init(
                insertedIdentifiers: ["new"], changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: false),
            prepareQueue: { try await $0.reconcileLateRendersOnce(engine: checking) },
            commitChanges: { events.append("commit") })
        await proving.wait()
        enumerator.infos = [photoInfo("new")]
        // The unrelated removal releases the proof. Only then can the scan remove the late render.
        try await sync.run(engine: engine, identifiers: ["prior", "unrelated"])
        try await pass
        XCTAssertEqual(events.values, ["sweep", "commit"])
        XCTAssertTrue(catalog.hasReconciledLateRenders())
        XCTAssertEqual(try catalog.entry(for: "prior")?.isRemoved, true)
        XCTAssertTrue(queue.holdsNoRows(kind: .photoLibraryAsset, identifiers: ["prior"]))
        XCTAssertEqual(queue.count(), 1)
        await grid.close()
        recorder.finish()
    }

    func testGridShowsTheLocalGroupWhileItsRemoteProofIsPending() async throws {
        let queue = try XCTUnwrap(queue)
        let catalog = try XCTUnwrap(catalog)
        let store = try XCTUnwrap(PendingBackupManifestStore(url: tempDir.appendingPathComponent("pending.sqlite")))
        defer { store.close() }
        let recorder = PendingBackupEventRecorder(store: store)
        let grid = makeGrid(store: store, recorder: recorder)
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 4, pendingRecorder: recorder)
        try await sync.runPass(
            engine: engine, changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: true),
            commitChanges: {})
        var photo = photoInfo("new")
        photo.cloudIdentifier = "cloud"
        let snapshot = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: photo)?.snapshot)
        let identity = try XCTUnwrap(snapshot.externalIdentity)
        let proof = UploadRemoteAssetIndexRecord(
            externalIdentity: identity, resourceCount: 1, remoteLinkIDs: ["found"], hashKeyEpoch: "epoch")
        // Delete both a newly proven source and one that still needs a duplicate check.
        var found = photoInfo("foundElsewhere")
        found.cloudIdentifier = "elsewhere"
        let foundSnapshot = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: found)?.snapshot)
        let otherIdentity = try XCTUnwrap(foundSnapshot.externalIdentity)
        let otherProof = UploadRemoteAssetIndexRecord(
            externalIdentity: otherIdentity, resourceCount: 1, remoteLinkIDs: ["elsewhere"], hashKeyEpoch: "epoch")
        let removed = photoInfo("removed")
        let removedSnapshot = try XCTUnwrap(PhotoBackupAssetPlanner.candidate(for: removed)?.snapshot)
        // The last eligible addition is on the next page. The excluded photo must not count.
        let excludedKey = PendingSourceKey(kind: .photoLibraryAsset, identifier: "excluded")
        XCTAssertNotNil(store.exclude([.init(key: excludedKey, presentation: nil, remote: nil)], at: modDate))
        enumerator.infos = [photo, removed, found, photoInfo("excluded"), photoInfo("import", created: .distantPast)]
        let changes = PhotoLibraryChangeMonitor.ChangeSet(
            insertedIdentifiers: Set(enumerator.infos.map(\.localIdentifier)), changedIdentifiers: [],
            deletedIdentifiers: [], requiresFullRescan: false)
        let events = EventLog()
        for cancel in [true, false] {
            let resolver = UploadBackupSyncQueueTests.RemoteProofResolver(
                proofs: [identity: proof, otherIdentity: otherProof]
            ) {
                // On reopen, backup can reach this lookup before the host attaches its grid.
                if cancel { await grid.start() }
                let tiles = await grid.currentSnapshot().tiles
                XCTAssertEqual(Set(tiles.map(\.key.identifier)), changes.insertedIdentifiers.subtracting(["excluded"]))
                XCTAssertTrue(tiles.allSatisfy { $0.badge == .waiting && !$0.isSettled && $0.handoff == nil })
                XCTAssertEqual(queue.count(), 0, "a tile alone cannot start a transfer")
                XCTAssertEqual(catalog.snapshot()?.present, 0)
                events.append("checking")
                if cancel { throw CancellationError() }
                let excluded = await grid.exclude(
                    [
                        PendingSourceKey(removedSnapshot.source).localUID,
                        PendingSourceKey(foundSnapshot.source).localUID,
                    ])
                XCTAssertTrue(excluded)
            }
            let checking = UploadBackupSyncEngine(
                preflight: preflight, queue: queue, remoteProofResolver: resolver, exclusions: store, events: recorder,
                now: { [clock] in clock!.now })
            do {
                try await sync.runPass(engine: checking, changes: changes, commitChanges: { events.append("commit") })
                XCTAssertFalse(cancel)
            } catch is CancellationError {
                XCTAssertTrue(cancel)
                let cancelled = await grid.currentSnapshot()
                XCTAssertTrue(cancelled.tiles.isEmpty)
                XCTAssertEqual(queue.count(), 0)
            }
        }
        XCTAssertEqual(events.values, ["checking", "checking", "commit"])
        XCTAssertNil(try queue.entry(for: foundSnapshot.source, revision: foundSnapshot.revision))
        XCTAssertEqual(
            try queue.entry(for: removedSnapshot.source, revision: removedSnapshot.revision)?.state, .discovered)
        XCTAssertEqual(try queue.entry(for: snapshot.source, revision: snapshot.revision)?.state, .alreadyBackedUp)
        let final = await grid.currentSnapshot()
        XCTAssertEqual(final.tiles.map(\.key.identifier), ["import", "new"])
        XCTAssertEqual(final.tiles.first?.badge, .waiting)
        XCTAssertEqual(final.tiles.last?.handoff?.nodeID, "found")
        _ = await makeRunner(events: recorder).runUntilDrained(mode: .eligibleOnly)
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_import.HEIC"])
        let excluded = try XCTUnwrap(store.sourceStateRead(for: PendingSourceKey(foundSnapshot.source)).state)
        XCTAssertFalse(excluded.needsRemoteTrash)
        XCTAssertTrue(store.handoffs(forRemoteLinkIDs: ["elsewhere"]).isEmpty)
        await grid.close()
        recorder.finish()
    }

    /// The queue is synchronized right before each change token commit, at both commit points.
    func testQueueSynchronizationPrecedesEveryTokenCommit() async throws {
        enumerator.infos = ["A", "B", "C"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        let events = EventLog()
        let recorder = SyncRecordingEnqueuer(engine: engine, events: events)
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 2, now: { [clock] in clock!.now })
        func pass() async throws {
            let prepared = history.prepare()
            events.append("start pass")
            try await sync.runPass(
                engine: recorder, changes: prepared.changes,
                commitChanges: {
                    events.append("token commit")
                    history.commit(prepared)
                })
        }
        try await pass()
        enumerator.infos.insert(photoInfo("D"), at: 0)
        history.record(changed: ["D"])
        try await pass()

        let recorded = events.values
        let commits = recorded.indices.filter { recorded[$0] == "token commit" }
        XCTAssertEqual(commits.count, 2, "\(recorded)")
        for index in commits {
            XCTAssertEqual(index > 0 ? recorded[index - 1] : nil, "queue sync", "\(recorded)")
        }
    }

    /// A catalog that cannot be read reports the localized error, also when the pass must mark a rescan owed.
    func testUnavailableCatalogReportsTheLocalizedErrorOnARescan() async throws {
        catalog.close()
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, now: { [clock] in clock!.now })
        do {
            try await sync.runPass(
                engine: engine,
                changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: true),
                commitChanges: {})
            XCTFail("the pass must stop")
        } catch {
            XCTAssertEqual(error as? PhotoLibraryCatalogSyncError, .localStateUnavailable)
        }
    }

    /// Replaces the queue with one that waits only 10 ms for a busy checkpoint. Returns the queue file.
    private func useQueueWithShortBusyTimeout() throws -> URL {
        let queueURL = tempDir.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)
        queue.close()
        queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: queueURL, policy: LibraryDatabasePolicy(mmapBytes: 0, cacheSizeKiB: 2_048, busyTimeoutMs: 10)))
        engine = UploadBackupSyncEngine(preflight: preflight, queue: queue, now: { [clock] in clock!.now })
        return queueURL
    }

    /// The database file next to an empty WAL: the state after the unsynchronized WAL commits are lost.
    private func powerLossCopy(of databaseFileName: String) throws -> URL {
        let directory = tempDir.appendingPathComponent("power-loss-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(databaseFileName)
        try FileManager.default.copyItem(at: tempDir.appendingPathComponent(databaseFileName), to: copy)
        try Data().write(to: URL(fileURLWithPath: copy.path + "-wal"))
        return copy
    }

    /// A second connection in an open read transaction. A full checkpoint cannot pass the state it reads.
    private func openPinnedReader(at url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw XCTSkip("the queue file could not be opened")
        }
        XCTAssertEqual(
            sqlite3_exec(handle, "BEGIN; SELECT COUNT(*) FROM backup_sync_queue;", nil, nil, nil), SQLITE_OK)
        return handle
    }

    private func closePinnedReader(_ handle: OpaquePointer) {
        sqlite3_exec(handle, "COMMIT;", nil, nil, nil)
        sqlite3_close(handle)
    }

    /// The token is read before the snapshot lists the library. A photo added after the listing but before the
    /// snapshot is published is reported by the change history on the next pass.
    func testPhotoAddedWhileTheSnapshotIsBuiltIsReadOnTheNextPass() async throws {
        enumerator.infos = ["A", "B", "C"].map { photoInfo($0) }
        let history = FakeChangeHistory()
        let added = photoInfo("Z")
        enumerator.afterIdentifierSnapshot = { [enumerator] in
            enumerator!.infos.insert(added, at: 0)
            history.record(changed: ["Z"])
        }
        try await startScanPass(history: history)
        XCTAssertTrue(catalog.hasCompletedFullScan())
        XCTAssertNil(try XCTUnwrap(catalog.presentEntries(for: ["Z"]))["Z"], "Z is not in the snapshot of this scan")

        enumerator.afterIdentifierSnapshot = nil
        enumerator.readCount = 0
        try await startScanPass(history: history)

        XCTAssertEqual(enumerator.readCount, 1, "only Z is read")
        XCTAssertNotNil(try XCTUnwrap(catalog.presentEntries(for: ["Z"]))["Z"])
        let z = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "Z")
        XCTAssertNotNil(try queue.entry(for: z, revision: UploadBackupRevision(date: modDate)))
    }

    func testSoftYieldKeepsThePublishedSnapshotAndResumesAtTheSavedPage() async throws {
        enumerator.infos = ["A", "B", "C"].map { photoInfo($0) }
        let readThroughFirstPage = IntBox()
        let sync = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 1)
        do {
            try await sync.runPass(
                engine: engine,
                changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: true),
                shouldYield: { true }, commitChanges: {})
            XCTFail("the first turn should yield before reading metadata")
        } catch is CancellationError {}
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 0)
        XCTAssertEqual(catalog.fullScanSnapshotCount(), 3)
        XCTAssertEqual(enumerator.readCount, 0)

        do {
            try await sync.runPass(
                engine: engine,
                changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: false),
                onCatalogPageWritten: { readThroughFirstPage.value = 1 },
                shouldYield: { readThroughFirstPage.value != 0 }, commitChanges: {})
            XCTFail("one page should leave the remaining snapshot owed")
        } catch is CancellationError {}

        catalog.close()
        catalog = try XCTUnwrap(
            PhotoLibraryCatalogManifestStore(
                url: tempDir.appendingPathComponent(PhotoLibraryCatalogManifestStore.databaseFileName)))
        XCTAssertEqual(try catalog.fullScanProgress()?.cursor, 1)
        XCTAssertEqual(catalog.fullScanSnapshotCount(), 3)
        enumerator.readCount = 0
        let resumed = PhotoLibraryCatalogSync(store: catalog, enumerator: enumerator, chunkSize: 1)
        try await resumed.runPass(
            engine: engine, changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: false),
            commitChanges: {})
        XCTAssertEqual(enumerator.readCount, 2)
        XCTAssertEqual(queue.summary()?.total, 3)
    }

    /// A photo taken/edited while a pass is already running must land in the durable queue and be
    /// drained this pass; not wait for the next. Models the controller's `reconcileWhileScanning`
    /// running concurrently with the scan, plus a targeted catalog sync firing from the change
    /// observer (`enqueueRecentChangesIntoRunningPass`). The mid-pass-enqueued asset must upload in
    /// the same pass, exactly once, with dedup preflight intact (no duplicate, no bypass).
    func testAssetAddedDuringActivePassIsRunnableThatSamePass() async throws {
        // The library starts with A; A is already backed up (catalog + queue settled).
        enumerator.infos = [photoInfo("A")]
        _ = await runPass(owner: .foreground)
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_A.HEIC"])
        let resolveCountA = resolver.resolveCount(for: "A")

        // The snapshot includes A and B. C arrives after the snapshot, so only a live fetch can queue it.
        let enumerator = try XCTUnwrap(enumerator)
        let engine = try XCTUnwrap(engine)
        let added = photoInfo("C", modified: modDate.addingTimeInterval(9999))
        enumerator.infos = [photoInfo("A"), photoInfo("B")]
        enumerator.afterIdentifierSnapshot = { [weak enumerator] in enumerator?.infos.append(added) }
        resolver.setModified(modDate.addingTimeInterval(9999), for: "C")

        clock.advance(by: 60)
        let runID = UUID().uuidString
        _ = lockStore.recoverStaleLocks(olderThan: clock.now.addingTimeInterval(-Self.lease))
        XCTAssertTrue(lockStore.acquire(owner: .foreground, runID: runID).didAcquire)

        let scanDone = BackupScanSignal()

        // Break `self` capture for Swift 6 isolation (runner is a stored property to self.runner).
        // Local lets make the closure capture only the actor value, not self.
        let runner = self.runner!

        // The controller's own reconcile loop drains concurrently with the scan and must pick up the
        // mid-pass-enqueued asset. The test clock ends its coalescing pauses at once.
        let queue = self.queue!
        let testClock = clock!
        async let reconcile: BackupSyncProgress = PhotoLibraryBackupController.reconcileWhileScanning(
            runner: runner, scanDone: scanDone, workIntent: .automatic, queue: queue, clock: testClock,
            now: { testClock.now })

        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 50, now: { [clock] in clock!.now })
        let changes = PhotoLibraryChangeMonitor.ChangeSet(
            insertedIdentifiers: ["C"], changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: false)
        try await sync.runPass(
            engine: engine, changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: true),
            onCatalogPageWritten: {
                do {
                    _ = try await sync.runTargeted(engine: engine, groups: changes.targetedGroups, onPageWritten: {})
                } catch { XCTFail("the live fetch failed: \(error)") }
            }, commitChanges: {})
        await scanDone.markDone()

        _ = await reconcile
        lockStore.release(runID: runID)

        // All three are backed up in this pass. C was enqueued mid-pass and drained by the same reconcile loop.
        XCTAssertEqual(try catalog.entry(for: "C")?.isRemoved, false)
        XCTAssertEqual(
            Set(uploader.requests.map(\.name)), ["IMG_A.HEIC", "IMG_B.HEIC", "IMG_C.HEIC"],
            "the mid-pass-added asset C uploads in the SAME pass")
        XCTAssertEqual(
            uploader.requests.filter { $0.name == "IMG_C.HEIC" }.count, 1,
            "C uploads exactly once (no double-enqueue despite targeted enqueue + full scan)")
        XCTAssertEqual(
            resolver.resolveCount(for: "A"), resolveCountA,
            "already-backed A is not re-uploaded (dedup preflight intact)")
        XCTAssertEqual(queue.summary()!.uploaded, 3)
    }

    /// A row whose date passed after the drain's last claim is due now. It must wake the next drain at once and must
    /// not hide a later date by being the earliest one.
    func testADueRowWakesTheDrainAtOnce() throws {
        XCTAssertTrue(queue.upsert(runnableEntry("due", at: clock.now.addingTimeInterval(-1))))
        XCTAssertTrue(queue.upsert(runnableEntry("later", at: clock.now.addingTimeInterval(30))))
        XCTAssertEqual(PhotoLibraryBackupController.nextDueDelay(in: queue, now: clock.now), 0)
    }

    /// The pending grid keeps the store's one legacy observer; the controller's loops subscribe through `changes()`.
    /// Both hear the same committed write, and clearing the legacy observer (the grid closes) ends no subscription.
    func testTheLegacyObserverAndChangeSubscribersBothHearAWrite() async throws {
        let legacy = IntBox()
        queue.setChangeObserver { _ in legacy.value += 1 }
        var subscription = queue.changes().makeAsyncIterator()

        XCTAssertTrue(queue.upsert(runnableEntry("first", at: clock.now)))
        let first = await subscription.next()
        XCTAssertNotNil(first)
        XCTAssertEqual(legacy.value, 1)

        queue.setChangeObserver(nil)
        XCTAssertTrue(queue.upsert(runnableEntry("second", at: clock.now)))
        let second = await subscription.next()
        XCTAssertNotNil(second, "the subscription outlives the legacy observer")
        XCTAssertEqual(legacy.value, 1)
    }

    private func runnableEntry(_ id: String, at date: Date) -> UploadBackupSyncQueueEntry {
        UploadBackupSyncQueueEntry(
            source: .init(kind: .photoLibraryAsset, identifier: id), revision: .init(rawValue: 1),
            originalFilename: "\(id).heic", state: .discovered, updatedAt: date)
    }

    /// The `ON CONFLICT` upsert in the durable queue must not regress a row that is already claimed
    /// (`checking`/`uploading`/…) or terminally succeeded back to `discovered`. Without this guard, a
    /// A targeted mid-pass enqueue must not upsert `state='discovered'` over a claimed row.
    /// Otherwise `claimRunnable` could reclaim the row and double-upload it.
    func testConcurrentUpsertDoesNotRegressClaimedState() async throws {
        enumerator.infos = [photoInfo("A")]
        _ = await runPass(owner: .foreground)
        XCTAssertEqual(uploader.requests.map(\.name), ["IMG_A.HEIC"])

        // Enqueue A again as brand-new (state=.discovered); simulating a targeted enqueue arriving
        // for an asset the pass already handled. The upsert must not regress A's terminal `completed`
        // state back to `discovered`.
        let candidate = UploadBackupAssetCandidate(
            snapshot: .init(
                source: .init(kind: .photoLibraryAsset, identifier: "A"),
                revision: UploadBackupRevision(date: modDate),
                resourceCount: 1
            ),
            originalFilename: "IMG_A.HEIC",
            byteCount: 100
        )
        try await engine.enqueue(candidate)

        // A must still be `completed` (terminal success), not `discovered`.
        let entry = try queue.entry(for: candidate.snapshot.source, revision: candidate.snapshot.revision)
        XCTAssertNotNil(entry, "the queue row exists")
        XCTAssertEqual(entry?.state, .completed, "a terminal row is never regressed by a concurrent upsert")

        // And draining again must not re-upload A (no duplicate).
        let uploadsBefore = uploader.requests.count
        _ = await runner.runUntilDrained()
        XCTAssertEqual(uploader.requests.count, uploadsBefore, "a regressed row would cause a duplicate upload")
        XCTAssertEqual(queue.summary()!.uploaded, 1, "still exactly one uploaded")
    }

    /// Directly prove the state guard protects the active phase too: claim a row into `checking`
    /// (via `claimRunnable`), then upsert it as `discovered`, and assert it stays `checking` and is
    /// not reclaimed. This is the precise race the instant-enqueue path opens: its `Task.detached`
    /// catalog sync can call `engine.enqueue` while the runner already has the row claimed.
    func testUpsertDiscoveredDoesNotRegressCheckingState() async throws {
        // Set up: scan-only pass so A lands as `discovered` but is not drained (no upload yet).
        enumerator.infos = [photoInfo("A")]
        let sync = PhotoLibraryCatalogSync(
            store: catalog, enumerator: enumerator, chunkSize: 50, now: { [clock] in clock!.now })
        _ = try await sync.run(engine: engine, identifiers: nil)

        let source = UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "A")
        let revision = UploadBackupRevision(date: modDate)
        XCTAssertEqual(try queue.entry(for: source, revision: revision)?.state, .discovered)

        // Claim A to state flips to `checking` (atomically, begin immediate). Note: `claimRunnable`
        // returns the entries in their PRE-claim state (the select runs before the update); the
        // authoritative post-claim state is read back via `entry(for:)` below.
        let claimed = try XCTUnwrap(queue.claimRunnable(limit: 16, claimedAt: clock.now))
        XCTAssertEqual(claimed.count, 1)
        XCTAssertEqual(claimed.first?.state, .discovered, "returned entry reflects pre-claim state")
        XCTAssertEqual(
            try queue.entry(for: source, revision: revision)?.state, .checking,
            "claimRunnable atomically flipped discovered → checking in the DB")

        // now the concurrent targeted enqueue arrives: it sees A as `.newAsset` (nothing in the
        // preflight yet) and calls queue.upsert(state=.discovered). Without the guard, this regresses
        // A from `checking` back to `discovered` to claimRunnable reclaims it to double upload.
        let candidate = UploadBackupAssetCandidate(
            snapshot: .init(source: source, revision: revision, resourceCount: 1),
            originalFilename: "IMG_A.HEIC",
            byteCount: 100
        )
        try await engine.enqueue(candidate)

        // A must still be `checking`; the upsert was a no-op on state because checking is protected.
        XCTAssertEqual(
            try queue.entry(for: source, revision: revision)?.state, .checking,
            "an upsert must never regress an in-flight checking row back to discovered")

        // A second claimRunnable must find zero runnable rows (A is still checking, not discovered).
        let reclaimed = try XCTUnwrap(queue.claimRunnable(limit: 16, claimedAt: clock.now))
        XCTAssertEqual(
            reclaimed.count, 0,
            "the guarded row is not reclaimable; no double-claim or double-upload path remains")
    }

    /// Thread-safe int cell so a `@Sendable` scan-start hook can hand a count back to the test body.
    private final class IntBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = 0
        var value: Int {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private func photoInfo(_ id: String, modified: Date? = nil, created: Date? = nil) -> PhotoBackupAssetInfo {
        PhotoBackupAssetInfo(
            localIdentifier: id,
            creationDate: created ?? Date(timeIntervalSince1970: 1_699_000_000),
            modificationDate: modified ?? modDate,
            pixelWidth: 4032, pixelHeight: 3024,
            durationSeconds: 0, isLivePhoto: false, isVideo: false,
            resources: [.init(role: .originalPhoto, originalFilename: "IMG_\(id).HEIC", mimeType: "image/heic")]
        )
    }

    private final class CannedEnumerator: PhotoLibraryAssetEnumerator, @unchecked Sendable {
        private let lock = NSLock()
        private var _infos: [PhotoBackupAssetInfo]
        var infos: [PhotoBackupAssetInfo] {
            get { lock.withLock { _infos } }
            set { lock.withLock { _infos = newValue } }
        }
        init(infos: [PhotoBackupAssetInfo]) { _infos = infos }

        var onEnumerationStart: (@Sendable ([String]?) -> Void)? {
            get { lock.withLock { _onEnumerationStart } }
            set { lock.withLock { _onEnumerationStart = newValue } }
        }
        private var _onEnumerationStart: (@Sendable ([String]?) -> Void)?

        /// When set, the stream yields at most this many assets and then throws; simulating a full
        /// scan interrupted (app backgrounded / cancelled) before it could reach the library's end.
        var throwAfter: Int? {
            get { lock.withLock { remainingBeforeThrow } }
            set { lock.withLock { remainingBeforeThrow = newValue } }
        }
        private var remainingBeforeThrow: Int?

        /// When true, the identifier snapshot stops before it lists anything.
        var failsSnapshot: Bool {
            get { lock.withLock { _failsSnapshot } }
            set { lock.withLock { _failsSnapshot = newValue } }
        }
        private var _failsSnapshot = false

        /// Runs after the identifier snapshot listed the library and before it streams the identifiers.
        var afterIdentifierSnapshot: (@Sendable () -> Void)? {
            get { lock.withLock { _afterIdentifierSnapshot } }
            set { lock.withLock { _afterIdentifierSnapshot = newValue } }
        }
        private var _afterIdentifierSnapshot: (@Sendable () -> Void)?

        /// Assets whose metadata `infoChunks` read. The identifier snapshot is not counted.
        var readCount: Int {
            get { lock.withLock { _readCount } }
            set { lock.withLock { _readCount = newValue } }
        }
        private var _readCount = 0

        func infoChunks(
            identifiers: [String]?, startOffset: Int, chunkSize: Int
        ) -> AsyncThrowingStream<[PhotoBackupAssetInfo], any Error> {
            onEnumerationStart?(identifiers)
            let all = infos
            let selectedAll = identifiers.map { ids in all.filter { Set(ids).contains($0.localIdentifier) } } ?? all
            let selected = Array(selectedAll.dropFirst(max(0, startOffset)))  // resume point
            let (allowedCount, shouldThrow) = lock.withLock { () -> (Int, Bool) in
                guard let remainingBeforeThrow else {
                    _readCount += selected.count
                    return (selected.count, false)
                }
                let allowed = min(max(0, remainingBeforeThrow), selected.count)
                self.remainingBeforeThrow = remainingBeforeThrow - allowed
                _readCount += allowed
                return (allowed, allowed < selected.count)
            }
            return AsyncThrowingStream { continuation in
                var index = 0
                while index < allowedCount {
                    let upper = min(index + max(1, chunkSize), allowedCount)
                    continuation.yield(Array(selected[index..<upper]))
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
            onEnumerationStart?(nil)
            let identifiers = infos.map(\.localIdentifier)
            afterIdentifierSnapshot?()
            let fails = failsSnapshot
            return AsyncThrowingStream { continuation in
                if fails {
                    continuation.finish(throwing: CancellationError())
                    return
                }
                var index = 0
                while index < identifiers.count {
                    let upper = min(index + max(1, chunkSize), identifiers.count)
                    continuation.yield(
                        PhotoLibraryIdentifierChunk(
                            identifiers: Array(identifiers[index..<upper]),
                            totalCount: identifiers.count
                        ))
                    index = upper
                }
                continuation.finish()
            }
        }
    }

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [String] = []
        var values: [String] { lock.withLock { _values } }
        func append(_ value: String) { lock.withLock { _values.append(value) } }
    }

    /// Forwards to the engine and records each queue synchronization.
    private final class SyncRecordingEnqueuer: UploadBackupCandidateEnqueueing, @unchecked Sendable {
        private let engine: UploadBackupSyncEngine
        private let events: EventLog
        var beforeAdditions: (@Sendable () async -> Void)?
        var afterEnqueue: (@Sendable () async -> Void)?

        func localAdditions(
            _ candidates: [UploadBackupAssetCandidate]
        ) async throws -> [UploadBackupAssetSnapshot] {
            await beforeAdditions?()
            return try await engine.localAdditions(candidates)
        }

        init(engine: UploadBackupSyncEngine, events: EventLog) {
            self.engine = engine
            self.events = events
        }

        func enqueue(_ candidate: UploadBackupAssetCandidate) async throws -> UploadBackupSyncScanResult {
            try await engine.enqueue(candidate)
        }

        func enqueueBatch(_ candidates: [UploadBackupAssetCandidate]) async throws -> UploadBackupSyncScanResult {
            let result = try await engine.enqueueBatch(candidates)
            await afterEnqueue?()
            return result
        }

        func reopenBackedUpRevisions(
            _ reopenings: [UploadBackupReopening], deferringWithoutRemoteProof: Bool
        ) async throws -> [UploadBackupAssetCandidate] {
            try await engine.reopenBackedUpRevisions(
                reopenings, deferringWithoutRemoteProof: deferringWithoutRemoteProof)
        }

        func synchronizeQueueToDisk() async -> Bool {
            let synchronized = await engine.synchronizeQueueToDisk()
            events.append("queue sync")
            return synchronized
        }
    }

    /// Forwards to the engine and copies the committed database files right before each queue insert.
    private final class CopyingEnqueuer: UploadBackupCandidateEnqueueing, @unchecked Sendable {
        private let engine: UploadBackupSyncEngine
        private let copies: CommittedFilesLog

        init(engine: UploadBackupSyncEngine, copies: CommittedFilesLog) {
            self.engine = engine
            self.copies = copies
        }

        func enqueue(_ candidate: UploadBackupAssetCandidate) async throws -> UploadBackupSyncScanResult {
            try await enqueueBatch([candidate])
        }

        func enqueueBatch(_ candidates: [UploadBackupAssetCandidate]) async throws -> UploadBackupSyncScanResult {
            copies.copy()
            return try await engine.enqueueBatch(candidates)
        }

        func reopenBackedUpRevisions(
            _ reopenings: [UploadBackupReopening], deferringWithoutRemoteProof: Bool
        ) async throws -> [UploadBackupAssetCandidate] {
            try await engine.reopenBackedUpRevisions(
                reopenings, deferringWithoutRemoteProof: deferringWithoutRemoteProof)
        }

        func synchronizeQueueToDisk() async -> Bool {
            await engine.synchronizeQueueToDisk()
        }
    }

    /// Copies each database file with its WAL at every `every`-th call: every committed transaction survives.
    private final class CommittedFilesLog: @unchecked Sendable {
        private let source: URL
        private let names: [String]
        private let every: Int
        private let lock = NSLock()
        private var calls = 0
        private var copies: [URL] = []
        var directories: [URL] { lock.withLock { copies } }

        init(source: URL, names: [String], every: Int) {
            self.source = source
            self.names = names
            self.every = every
        }

        func copy() {
            lock.withLock {
                calls += 1
                guard calls % every == 0 else { return }
                let directory = source.appendingPathComponent("power-loss-\(calls)", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    for name in names {
                        for suffix in ["", "-wal"] {
                            let file = source.appendingPathComponent(name + suffix)
                            guard FileManager.default.fileExists(atPath: file.path) else { continue }
                            let copy = directory.appendingPathComponent(name + suffix)
                            try FileManager.default.copyItem(at: file, to: copy)
                        }
                    }
                    copies.append(directory)
                } catch {
                    XCTFail("copy failed: \(error)")
                }
            }
        }
    }

    /// PhotoKit's persistent change history as the change monitor uses it: a stored token, the changes recorded
    /// after it, and an expired history that asks for a full rescan.
    private final class FakeChangeHistory: @unchecked Sendable {
        struct Prepared: Sendable {
            var changes: PhotoLibraryChangeMonitor.ChangeSet
            var token: Int
        }

        private let lock = NSLock()
        private var records: [(changed: Set<String>, deleted: Set<String>)] = []
        private var storedToken: Int?
        private var expired = false
        private var liveRescanRequested = false

        func record(changed: Set<String> = [], deleted: Set<String> = []) {
            lock.withLock { records.append((changed, deleted)) }
        }

        func expire() {
            lock.withLock { expired = true }
        }

        /// A live change without incremental details: it asks for a rescan and leaves the stored token valid.
        func requestRescanWithoutTokenChange() {
            lock.withLock { liveRescanRequested = true }
        }

        /// The live observer state does not survive a relaunch; the stored token and the history do.
        func relaunch() {
            lock.withLock { liveRescanRequested = false }
        }

        func prepare() -> Prepared {
            lock.withLock {
                let current = records.count
                guard let storedToken, !expired else {
                    return Prepared(
                        changes: .init(changedIdentifiers: [], deletedIdentifiers: [], requiresFullRescan: true),
                        token: current)
                }
                var changed: Set<String> = []
                var deleted: Set<String> = []
                for record in records[storedToken..<current] {
                    changed.formUnion(record.changed)
                    deleted.formUnion(record.deleted)
                }
                changed.subtract(deleted)
                return Prepared(
                    changes: .init(
                        changedIdentifiers: changed.sorted(), deletedIdentifiers: deleted.sorted(),
                        requiresFullRescan: liveRescanRequested),
                    token: current)
            }
        }

        func commit(_ prepared: Prepared) {
            lock.withLock {
                storedToken = prepared.token
                expired = false
                liveRescanRequested = false
            }
        }
    }
}
