import Foundation
import PhotosCore
import SQLite3
import SQLiteTestSupport
import XCTest

@testable import UploadCore

final class PendingBackupCoordinatorTests: XCTestCase {
    private var directory: URL!
    private var queue: UploadBackupSyncQueueManifestStore!
    private var store: PendingBackupManifestStore!
    private var recorder: PendingBackupEventRecorder!
    private var metadata: FakePendingMetadata!
    private var effects: FakePendingEffects!
    private var coordinator: PendingBackupCoordinator!
    private let date = Date(timeIntervalSince1970: 1_750_000_000.75)
    private let revision = UploadBackupRevision(rawValue: 9)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pending-coordinator-\(UUID().uuidString)", isDirectory: true)
        queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)))
        let storeURL = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        store = try XCTUnwrap(PendingBackupManifestStore(url: storeURL))
        recorder = PendingBackupEventRecorder(
            store: store, replacementLedger: .shared(accountDataDirectory: directory), now: { [date] in date })
        metadata = FakePendingMetadata()
        effects = FakePendingEffects()
        coordinator = makeCoordinator()
    }

    override func tearDown() async throws {
        await coordinator.close()
        recorder.finish()
        PendingReplacementLedger.clearForSignOut(accountDataDirectory: directory)
        queue.close()
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCoordinator(
        checkmarkDuration: Duration = .seconds(60),
        uncheckedAdmissionLimit: Int = 64,
        accessiblePhotos: (@Sendable ([String]) async -> Set<String>)? = nil,
        replacementJournal: (any EditReplacementJournaling)? = nil,
        relations: (any UploadDuplicateChecking)? = nil,
        sourceKind: UploadSourceIdentity.Kind = .photoLibraryAsset,
        membershipInterval: Duration = .zero,
        libraryChangeDelay: Duration = .zero,
        unreadableRetryDelay: Duration = .seconds(60),
        unreadableRetryLimit: Duration = .seconds(30 * 60),
        clock: ResultWriteClock? = nil,
        sleep: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) -> PendingBackupCoordinator {
        PendingBackupCoordinator(
            store: store,
            queues: [sourceKind: queue],
            metadataProvider: metadata,
            effects: effects,
            recorder: recorder,
            accessiblePhotos: accessiblePhotos,
            replacementJournal: replacementJournal,
            relations: relations,
            configuration: .init(
                membershipInterval: membershipInterval,
                progressInterval: .milliseconds(1),
                doneLinger: .milliseconds(20),
                checkmarkDuration: checkmarkDuration,
                uncheckedAdmissionLimit: uncheckedAdmissionLimit,
                libraryChangeDelay: libraryChangeDelay,
                unreadableRetryDelay: unreadableRetryDelay,
                unreadableRetryLimit: unreadableRetryLimit
            ),
            now: { [date] in clock?.now ?? date },
            sleep: sleep
        )
    }

    private func source(_ id: String) -> UploadSourceIdentity {
        UploadSourceIdentity(kind: .photoLibraryAsset, identifier: id, resource: .primary)
    }

    private func key(_ id: String) -> PendingSourceKey {
        PendingSourceKey(kind: .photoLibraryAsset, identifier: id)
    }

    private func enqueue(_ id: String, state: UploadBackupSyncQueueState, captureOffset: TimeInterval = 0) {
        metadata.set(
            key(id),
            PendingPresentationMetadata(
                captureTime: date.addingTimeInterval(captureOffset),
                mediaType: "image/heic",
                displayName: "\(id).heic"
            ))
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source(id),
                    revision: revision,
                    originalFilename: "\(id).heic",
                    state: state,
                    updatedAt: date
                )))
    }

    private func noteListedSources(_ keys: Set<PendingSourceKey>) async {
        let snapshot = await coordinator.currentSnapshot()
        let listed = snapshot.tiles.filter { keys.contains($0.key) }.compactMap(PendingHandoffIdentity.init)
        await coordinator.noteRemotePresence(Set(listed))
    }

    private func setState(_ id: String, _ state: UploadBackupSyncQueueState) {
        XCTAssertTrue(
            queue.updateState(
                source: source(id), revision: revision, state: state, attempts: nil, lastError: nil, updatedAt: date))
    }

    @discardableResult
    private func waitForSnapshot(
        _ description: String,
        _ predicate: @escaping @Sendable (PendingBackupSnapshot) -> Bool
    ) async -> PendingBackupSnapshot {
        if let snapshot = try? await awaitSnapshot(description, predicate) { return snapshot }
        return await coordinator.currentSnapshot()
    }

    /// The current snapshot when it matches, else the first published snapshot that matches. The wait ends on the
    /// publish itself; `predicate` must stay true once it is true.
    @discardableResult
    private func awaitSnapshot(
        _ description: String,
        _ predicate: @escaping @Sendable (PendingBackupSnapshot) -> Bool
    ) async throws -> PendingBackupSnapshot {
        let current = await coordinator.currentSnapshot()
        if predicate(current) { return current }
        return try await publishedSnapshot(description, after: {}, where: predicate)
    }

    /// Runs `action` and returns the first published snapshot that matches, so the wait ends on the publish itself
    /// instead of polling a deadline. The listener can start after `action`; the stream keeps the newest snapshot
    /// (`.bufferingNewest(1)`), so this is safe only for a predicate that stays true once it is true. A caller whose
    /// predicate can turn false again could miss its match. A pass already in flight can only cause a false pass,
    /// never a false failure; without the reconcile heal publish the target test fails, so the fired timer path is
    /// the one exercised. The timeout only stops a test whose publish never comes.
    private func publishedSnapshot(
        _ description: String,
        after action: () -> Void,
        where predicate: @escaping @Sendable (PendingBackupSnapshot) -> Bool
    ) async throws -> PendingBackupSnapshot {
        let published = expectation(description: description)
        let snapshots = coordinator.snapshots
        let listener = Task { () -> PendingBackupSnapshot? in
            for await snapshot in snapshots where predicate(snapshot) {
                published.fulfill()
                return snapshot
            }
            return nil
        }
        action()
        await fulfillment(of: [published], timeout: 30)
        listener.cancel()
        let snapshot = await listener.value
        return try XCTUnwrap(snapshot, description)
    }

    /// Waits until `clock` holds a live wait of `duration`. The wait ends on the registration itself; the timeout only
    /// stops a test whose timer never registers.
    private func waitForLiveWait(
        _ duration: Duration, on clock: ResultWriteClock, _ description: String
    ) async {
        let registered = expectation(description: description)
        let waiter = Task {
            await clock.waitForLiveWait(duration)
            registered.fulfill()
        }
        await fulfillment(of: [registered], timeout: 30)
        waiter.cancel()
    }

    private func tileIDs(_ snapshot: PendingBackupSnapshot) -> [String] {
        snapshot.tiles.map(\.key.identifier)
    }

    // MARK: - Restore recheck obligations (#829 part 2)

    private final class AppliedTrashReadCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    func testConfirmedRestoreRechecksActiveStateAfterLateTrashApplies() async throws {
        await coordinator.close()
        let relations = FakeChecker()
        coordinator = makeCoordinator(relations: relations)
        let sourceKey = key("restore-before-trash-applies")
        let remote = PhotoUID(volumeID: "vol", nodeID: "late-trash-photo")
        let pendingEffects = try XCTUnwrap(effects)
        let reads = AppliedTrashReadCount()
        relations.onVisibilityLookup = { [relations] in
            // The first read observes the person's Restore. A previously sent move arrives while
            // the source returns to backup. Only the compensating restore makes the link active again.
            let active = reads.next() == 1 || !pendingEffects.restored.isEmpty
            relations.linkVisibilityByID[remote.nodeID] = RemoteLinkVisibility(
                isActive: active, mainPhotoLinkID: nil, trashTime: active ? nil : 1_750_000_001)
        }
        defer { relations.onVisibilityLookup = nil }
        try store.seedLegacy(sourceKey, .sent(remote), at: date, queue: false)
        XCTAssertTrue(store.deferEffects(for: sourceKey, at: date))
        await coordinator.start()

        let result = await coordinator.restoreSources(ofRemote: [remote])

        XCTAssertEqual(effects.restored, [[remote]])
        XCTAssertEqual(effects.returned, [[sourceKey], [sourceKey]])
        XCTAssertEqual(reads.count, 4)
        XCTAssertEqual(result.outcomes[sourceKey], .completed)
        XCTAssertNil(store.sourceState(for: sourceKey))
    }

    func testRemoteRestoreReadmitsTheExcludedKeyBesideASourceWithoutPendingState() async throws {
        let (good, missing, before, _) = try await restoreWithMissingDiscoveredKey()
        XCTAssertEqual(before.desired, .excluded)
        XCTAssertNotEqual(
            store.sourceState(for: good)?.desired, .excluded, "A source without pending state must not block it")
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertFalse(snapshot.excludedTiles.contains { $0.key == good })
        XCTAssertEqual(effects.returned, [[good]], "Only the excluded key returns to the backup")
        XCTAssertTrue(effects.restored.isEmpty, "Proton already restored this photo")
        XCTAssertEqual(store.sourceStateRead(for: missing), .readable(nil), "Nothing pending is created for it")
    }

    func testRemoteRestoreLeavesASourceWithoutPendingStateOutOfTheResult() async throws {
        let (good, _, _, result) = try await restoreWithMissingDiscoveredKey()
        XCTAssertTrue(result.discoveryComplete, "the handoffs themselves were read completely")
        XCTAssertEqual(Set(result.outcomes.keys), [good], "A source without pending state has no outcome")
        XCTAssertNotEqual(result.outcomes[good], .unreadable)
        XCTAssertTrue(result.isReadable, "The host must not report a failed restore")
    }

    // An upload leaves a handoff; a delete in the timeline only trashes the Proton photo and writes no pending
    // state. Restoring it from Recently Deleted must not report a failure.
    func testRestoringAPhotoDeletedOnlyInProtonIsReadableAndChangesNothing() async throws {
        let id = "timeline-deleted-source"
        let sourceKey = key(id)
        let remote = PhotoUID(volumeID: "vol", nodeID: "timeline-deleted-photo")
        enqueue(id, state: .uploading)
        await coordinator.start()
        recorder.recordHandoff(source: source(id), revision: revision, remote: remote, kind: .uploaded)
        await waitForSnapshot("the handoff belongs to the source") { $0.tiles.first?.handoff == remote }
        XCTAssertEqual(store.sourceStateRead(for: sourceKey), .readable(nil), "The timeline delete wrote no state")

        let result = await coordinator.restoreSources(ofRemote: [remote])

        XCTAssertTrue(result.discoveryComplete)
        XCTAssertEqual(result.outcomes, [:], "Nothing was pending for this source")
        XCTAssertTrue(result.isReadable, "The host must not report a failed restore")
        XCTAssertEqual(store.sourceStateRead(for: sourceKey), .readable(nil))
        XCTAssertTrue(effects.returned.isEmpty)
        XCTAssertTrue(effects.restored.isEmpty)
    }

    private func restoreWithMissingDiscoveredKey() async throws -> (
        PendingSourceKey, PendingSourceKey, PendingSourceState, PendingBackupRestoreResult
    ) {
        await coordinator.close()
        coordinator = makeCoordinator()
        let good = key("readable-restore-source")
        let missing = key("missing-restore-source")
        let remote = PhotoUID(volumeID: "vol", nodeID: "shared-restored-photo")
        enqueue(good.identifier, state: .uploading)
        for sourceKey in [good, missing] {
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: sourceKey, revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
                .recorded)
        }
        try store.seedLegacy(good, .removed(remote), at: date, queue: false)
        let before = try XCTUnwrap(store.sourceState(for: good))
        XCTAssertEqual(store.sourceStateRead(for: missing), .readable(nil))
        await coordinator.start()

        let result = await coordinator.restoreSources(ofRemote: [remote])
        return (good, missing, before, result)
    }

    func testRestoreRecheckCleansMarkerForSameUIDAndGeneration() async throws {
        try await assertRestoreRecheckMarkerCleanup(changesGeneration: false)
    }

    func testRestoreRecheckKeepsMarkerForNewerUIDAndGeneration() async throws {
        try await assertRestoreRecheckMarkerCleanup(changesGeneration: true)
    }

    private func assertRestoreRecheckMarkerCleanup(changesGeneration: Bool) async throws {
        await coordinator.close()
        let id = "restored-marker-source"
        let sourceKey = key(id)
        let remote = PhotoUID(volumeID: "vol", nodeID: "restored-marker-photo")
        let relations = FakeChecker()
        relations.linkVisibilityByID[remote.nodeID] = .init(isActive: true, mainPhotoLinkID: nil)
        coordinator = makeCoordinator(relations: relations)
        enqueue(id, state: .alreadyBackedUp)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(key: sourceKey, revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .recorded)
        let excluded = try store.seedLegacy(sourceKey, .sent(remote), at: date)
        XCTAssertTrue(
            setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 5000)", of: id, at: storeURL))
        await coordinator.start()
        let later = date.timeIntervalSince1970 + 5000
        if changesGeneration {
            effects.onReturn = { [storeURL, store = store!] in
                XCTAssertTrue(
                    PendingBackupCoordinatorTests.setColumns(
                        "generation=generation+1, remote_link_id='newer-marker-photo', next_attempt_at=\(later)",
                        of: id, at: storeURL, serializedBy: store))
            }
        }

        await coordinator.restoreSources(ofRemote: [remote])

        XCTAssertTrue(effects.restored.isEmpty, "a freshly active photo needs no additional restore")
        if changesGeneration {
            let current = try XCTUnwrap(store.sourceState(for: sourceKey))
            XCTAssertEqual(current.generation, excluded.generation + 2)
            XCTAssertEqual(current.remote?.nodeID, "newer-marker-photo")
            XCTAssertEqual(current.remoteOperation, .remoteTrash, "an old recheck never clears a newer marker")
            XCTAssertTrue(current.needsQueueSync)
        } else {
            XCTAssertNil(
                store.sourceState(for: sourceKey), "a successful same-UID recheck must retire the stale marker row")
        }
    }

    func testOldDutyReadsAreBoundedAndAnUnreadableBindingCannotHoldBackItsNeighbors() async throws {
        await coordinator.close()
        let checker = FakeChecker()
        effects.volumeID = "vol"
        let count = ExactDuplicateFinder.maximumTrashRequestSize + 1
        for offset in 0..<count {
            let uid = PhotoUID(volumeID: "vol", nodeID: "read-\(offset)")
            try store.seedLegacy(key(uid.nodeID), .sent(uid), at: date, queue: false)
            checker.linkVisibilityByID[uid.nodeID] = .init(
                isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        }
        XCTAssertTrue(change("UPDATE remote_operation SET effect='future' WHERE source_id='read-0';"))
        coordinator = makeCoordinator(relations: checker)
        await coordinator.start()
        XCTAssertEqual(checker.linkVisibilityCallCount, 2)
        XCTAssertEqual(try rawCount("SELECT COUNT(*) FROM remote_operation;"), 1)
        XCTAssertEqual(store.dueSourceStates(by: date).map(\.key), [key("read-0")])
        XCTAssertTrue(effects.restored.isEmpty)
        XCTAssertTrue(change("UPDATE remote_operation SET effect='remoteTrash' WHERE source_id='read-0';"))
        await coordinator.close()
        try reopenStore()
        coordinator = makeCoordinator(relations: checker)
        await coordinator.start()
        XCTAssertTrue(store.dueSourceStates(by: .distantFuture).isEmpty)
        XCTAssertEqual(try rawCount("SELECT COUNT(*) FROM remote_operation;"), 0)
    }

    func testUnsentOldWorkEndsOfflineAndLaterCommitsCannotReviveIt() async throws {
        let local = key("offline-unsent")
        let old = try store.seedLegacy(local, .unsent(earlier), at: date, queue: false)
        effects.volumeID = nil
        let calls = AppliedTrashReadCount()
        effects.onVolumeLookup = { _ = calls.next() }
        await coordinator.start()
        let kept = try XCTUnwrap(store.sourceState(for: local))
        XCTAssertNil(kept.remote)
        XCTAssertEqual(kept.desired, .excluded)
        XCTAssertFalse(kept.needsRemoteTrash)
        XCTAssertFalse(kept.listedInTrash)
        XCTAssertEqual(kept.generation, old.generation)
        let later = PhotoUID(volumeID: "vol", nodeID: "later")
        let handoff = PendingHandoff(key: local, revision: edit, remote: later, kind: .uploaded, createdAt: date)
        XCTAssertEqual(store.recordHandoff(handoff), .recorded)
        XCTAssertTrue(store.acknowledgeHandoffs([(local, edit)]))
        await coordinator.close()
        try reopenStore()
        coordinator = makeCoordinator()
        await coordinator.start()
        XCTAssertEqual(store.sourceState(for: local), kept)
        XCTAssertEqual(store.handoffs(forRemoteLinkIDs: [later.nodeID]).map(\.key), [local])
        XCTAssertEqual(calls.count, 0)
    }

    private func rawCount(_ sql: String) throws -> Int32 {
        try withSQLiteDatabase(at: storeURL) { db in
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
            return sqlite3_column_int(stmt, 0)
        }
    }

    // MARK: - Confirmed Proton restore (#829)

    func testConfirmedRemoteRestoreOfPhotoSendsNoSecondRestore() async throws {
        try await assertConfirmedRemoteRestore(mediaType: "image/heic", isLivePhoto: false)
    }

    func testConfirmedRemoteRestoreOfVideoSendsNoSecondRestore() async throws {
        try await assertConfirmedRemoteRestore(mediaType: "video/quicktime", isLivePhoto: false)
    }

    func testConfirmedRemoteRestoreOfLivePhotoSendsNoSecondRestore() async throws {
        try await assertConfirmedRemoteRestore(mediaType: "image/heic", isLivePhoto: true)
    }

    func testRestoringAHistoricalHandoffStillRestoresTheDifferentCurrentTrashTarget() async throws {
        let id = "historical-restore"
        let sourceKey = key(id)
        let historical = PhotoUID(volumeID: "vol", nodeID: "historical-A")
        let current = PhotoUID(volumeID: "vol", nodeID: "current-B")
        enqueue(id, state: .uploading)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: sourceKey, revision: UploadBackupRevision(rawValue: revision.rawValue - 1),
                    remote: historical, kind: .uploaded, createdAt: date.addingTimeInterval(-1))), .recorded)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: sourceKey, revision: revision, remote: current, kind: .uploaded, createdAt: date)),
            .recorded)
        try store.seedLegacy(sourceKey, .removed(current), at: date, queue: false)
        await coordinator.start()
        XCTAssertEqual(store.handoffs(forRemoteLinkIDs: [historical.nodeID]).map(\.key), [sourceKey])
        let pendingStore = try XCTUnwrap(store)
        let pendingEffects = try XCTUnwrap(effects)
        effects.onVolumeLookup = {
            guard let state = pendingStore.sourceState(for: sourceKey) else {
                XCTFail("B's compensation must remain durable before its restore dispatch")
                return
            }
            XCTAssertEqual(state.remote, current)
            XCTAssertTrue(state.remoteTrashed, "restoring A is not evidence that B left the trash")
            XCTAssertTrue(state.needsRemoteRestore, "B still needs the ordinary include compensation")
        }
        effects.onReturn = {
            XCTAssertEqual(pendingEffects.restored, [[current]], "restore B before returning the local source")
            XCTAssertFalse(pendingStore.sourceState(for: sourceKey)?.remoteTrashed ?? true)
        }

        // Only A was restored by the person; B still needs its ordinary remote restore.
        await coordinator.restoreSources(ofRemote: [historical])

        XCTAssertEqual(effects.restored, [[current]], "a historical A handoff must not silently mark B restored")
        XCTAssertEqual(effects.order.suffix(2), ["restore", "return"])
        XCTAssertEqual(effects.returned, [[sourceKey]])
    }

    private func assertConfirmedRemoteRestore(mediaType: String, isLivePhoto: Bool) async throws {
        let id = "restored-source"
        enqueue(id, state: .uploading)
        metadata.set(
            key(id),
            PendingPresentationMetadata(
                captureTime: date, mediaType: mediaType, isLivePhoto: isLivePhoto, displayName: "restored-media"))
        let remote = PhotoUID(volumeID: "vol", nodeID: "restored-photo")
        recorder.recordHandoff(source: source(id), revision: revision, remote: remote, kind: .uploaded)
        let prior = try store.seedLegacy(key(id), .removed(remote), at: date, queue: false)
        await coordinator.start()
        let pendingStore = try XCTUnwrap(store)
        let sourceKey = key(id)
        effects.onReturn = {
            guard let state = pendingStore.sourceState(for: sourceKey) else {
                XCTFail("the included source must remain durable until queue acknowledgement")
                return
            }
            XCTAssertEqual(state.remote, remote, "the confirmed restored UID remains provenance")
            XCTAssertEqual(state.generation, prior.generation + 1)
            XCTAssertTrue(state.needsQueueSync)
            XCTAssertFalse(state.remoteTrashed)
            XCTAssertFalse(state.needsRemoteTrash)
            XCTAssertFalse(state.needsRemoteRestore)
        }

        await coordinator.restoreSources(ofRemote: [remote])

        XCTAssertTrue(effects.restored.isEmpty, "Proton already restored this photo")
        XCTAssertEqual(effects.returned, [[sourceKey]])
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertFalse(snapshot.excludedTiles.contains { $0.key == sourceKey })
        await coordinator.restoreSources(ofRemote: [remote])
        XCTAssertTrue(effects.restored.isEmpty)
        XCTAssertEqual(effects.returned, [[sourceKey]], "repeating the same restore is idempotent")
    }

    func testRemoteRestoreRefusesAReverseLookupThatCannotBePrepared() async throws {
        let remote = try await prepareRemoteRestoreLookup()
        let before = try XCTUnwrap(store.sourceState(for: key("lookup-source")))
        let failure = SourceListFailure(table: "handoff")
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        await coordinator.restoreSources(ofRemote: [remote])

        failure.remove(from: store)
        XCTAssertTrue(failure.denied, "the real reverse SELECT must be rejected")
        XCTAssertEqual(store.sourceState(for: before.key), before)
        XCTAssertTrue(effects.restored.isEmpty, "unreadable discovery grants no restore effect")
        XCTAssertTrue(effects.returned.isEmpty, "cached state must not bypass unreadable discovery")
    }

    func testRemoteRestoreRefusesAnInterruptedReverseLookup() async throws {
        let remote = try await prepareRemoteRestoreLookup()
        let before = try XCTUnwrap(store.sourceState(for: key("lookup-source")))
        let failure = KeyedReadFailure(matching: "FROM handoff WHERE remote_link_id=?", limit: 1)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        await coordinator.restoreSources(ofRemote: [remote])

        failure.remove(from: store)
        XCTAssertEqual(failure.count, 1, "the real reverse SELECT must be interrupted")
        XCTAssertEqual(store.sourceState(for: before.key), before)
        XCTAssertTrue(effects.restored.isEmpty)
        XCTAssertTrue(effects.returned.isEmpty, "an interrupted read cannot become cached absence")
    }

    private func prepareRemoteRestoreLookup() async throws -> PhotoUID {
        let id = "lookup-source"
        enqueue(id, state: .uploading)
        let remote = PhotoUID(volumeID: "vol", nodeID: "lookup-photo")
        recorder.recordHandoff(source: source(id), revision: revision, remote: remote, kind: .uploaded)
        try store.seedLegacy(key(id), .removed(remote), at: date, queue: false)
        await coordinator.start()
        return remote
    }

    /// Photos that a batch found in Proton get their tiles together, as when each one was recorded alone.
    func testABatchOfFoundHandoffsShowsASettledTileForEveryPhoto() async throws {
        let ids = ["found-a", "found-b", "found-c"]
        for id in ids { enqueue(id, state: .alreadyBackedUp) }
        await coordinator.start()
        let remotes = ids.map { PhotoUID(volumeID: "", nodeID: "photo-\($0)") }

        var outcomes: [PendingHandoffOutcome] = []

        let snapshot = try await publishedSnapshot(
            "every found photo has its tile",
            after: {
                outcomes = recorder.recordFoundHandoffs(
                    zip(ids, remotes).map { BackupFoundHandoff(source: source($0), revision: revision, remote: $1) })
            },
            where: { Set($0.tiles.compactMap(\.handoff)) == Set(remotes) })

        XCTAssertEqual(outcomes, [.recorded, .recorded, .recorded])
        XCTAssertTrue(snapshot.tiles.allSatisfy(\.isSettled))
    }

    func testConfirmedRemoteRestoreKeepsADelayedTrashAcknowledgementFromRestoringAgain() async throws {
        let sourceKey = key("delayed-trash")
        let remote = PhotoUID(volumeID: "vol", nodeID: "restored")
        let old = try store.seedLegacy(sourceKey, .sent(remote), at: date, queue: false)
        XCTAssertTrue(store.deferEffects(for: sourceKey, at: date))
        let pending = try XCTUnwrap(store)
        effects.onReturn = {
            XCTAssertEqual(pending.sourceState(for: sourceKey)?.desired, .included)
            XCTAssertTrue(
                pending.completeEffect(
                    .remoteTrash, for: sourceKey, generation: old.generation, remoteLinkID: remote.nodeID,
                    at: old.updatedAt))
            XCTAssertEqual(pending.sourceState(for: sourceKey)?.needsRemoteRestore, false)
            XCTAssertNil(pending.sourceState(for: sourceKey)?.remoteOperation)
        }
        await coordinator.start()
        await coordinator.restoreSources(ofRemote: [remote])
        XCTAssertTrue(effects.restored.isEmpty)
        XCTAssertEqual(effects.returned, [[sourceKey]])
        XCTAssertNil(store.sourceState(for: sourceKey))
    }

    func testDismissedMissingSourceRecheckStaysHiddenThroughIncrementalReloadAndRelaunch() async throws {
        enqueue("acknowledged", state: .discovered)
        await coordinator.start()
        _ = await waitForSnapshot("the ordinary unchecked source starts visible") { $0.tiles.count == 1 }
        let reason = BackupIssueRecord(kind: .sourceMissing, detail: "acknowledged missing").persistedValue
        XCTAssertTrue(
            queue.updateState(
                source: source("acknowledged"), revision: revision, state: .discovered,
                attempts: nil, lastError: reason, updatedAt: date))
        _ = await waitForSnapshot("the incremental marker projection hides the tile") { $0.tiles.isEmpty }
        let pending = try XCTUnwrap(queue.entry(for: source("acknowledged"), revision: revision))
        await coordinator.close()
        coordinator = makeCoordinator()
        await coordinator.start()
        let relaunched = await coordinator.currentSnapshot()
        XCTAssertTrue(relaunched.tiles.isEmpty, "The complete reload must preserve the dismissal")
        var ordinary = pending
        ordinary.lastError = nil
        ordinary.state = .queuedForUpload
        XCTAssertTrue(queue.upsert(ordinary))
        XCTAssertEqual(try queue.entry(for: pending.source, revision: pending.revision), pending)
        var released = pending
        released.state = .checking
        XCTAssertEqual(queue.claimRunnable(limit: 1, claimedAt: date)?.count, 1)
        released.lastError = nil
        XCTAssertEqual(
            queue.updateDismissedSourceRecheck(released, matchingState: .checking, matchingLastError: reason), true)
        let visible = await waitForSnapshot("the proof release permits exactly one tile") { $0.tiles.count == 1 }
        XCTAssertEqual(tileIDs(visible), ["acknowledged"])
    }

    // MARK: - Edits of backed-up photos

    private let edit = UploadBackupRevision(rawValue: 10)
    private let earlier = PhotoUID(volumeID: "vol", nodeID: "link-earlier")

    private func enqueueEdit(_ id: String, state: UploadBackupSyncQueueState) {
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source(id), revision: edit, originalFilename: "\(id).heic", state: state, updatedAt: date)))
    }

    private func makeJournalCoordinator(
        relations: (any UploadDuplicateChecking)? = nil,
        sleep: @Sendable @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) throws -> EditReplacementJournalFileStore {
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        coordinator = makeCoordinator(
            replacementJournal: journal, relations: relations,
            sleep: sleep)
        return journal
    }

    func testChangedWatchedFileShowsWithUploadEvidenceAndAfterAnUploadFailure() async throws {
        await coordinator.close()
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        coordinator = makeCoordinator(replacementJournal: journal, sourceKind: .fileURL)
        let source = UploadSourceIdentity(kind: .fileURL, identifier: "watched-photo", resource: .primary)
        let key = PendingSourceKey(source)
        metadata.set(
            key, PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "photo.heic"))
        for (revision, state) in [(revision, UploadBackupSyncQueueState.completed), (edit, .discovered)] {
            XCTAssertTrue(
                queue.upsert(
                    UploadBackupSyncQueueEntry(
                        source: source, revision: revision, originalFilename: "photo.heic", state: state,
                        updatedAt: date)))
        }
        await coordinator.start()
        recorder.recordUploadEvidence(source: source, revision: edit, replaces: [earlier])
        XCTAssertTrue(
            queue.updateState(
                source: source, revision: edit, state: .uploading, attempts: nil, lastError: nil, updatedAt: date))
        let uploading = await waitForSnapshot("the changed watched file shows after its check") { $0.tiles.count == 1 }
        XCTAssertEqual(uploading.tiles.first?.key, key)
        XCTAssertEqual(uploading.tiles.first?.replaces, [])
        let membership = uploading.membershipRevision

        XCTAssertTrue(
            queue.updateState(
                source: source, revision: edit, state: .failedPermanent, attempts: nil, lastError: nil, updatedAt: date)
        )
        let failed = await waitForSnapshot("the watched file stays visible after an upload failure") {
            $0.membershipRevision > membership && $0.tiles.first?.badge == .attention
        }
        XCTAssertEqual(failed.tiles.first?.key, key)
        XCTAssertEqual(failed.tiles.first?.replaces, [])
    }

    func testManyReplacementEventsShareOneMembershipPublication() async throws {
        await coordinator.close()
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        let gate = PendingMembershipSleepGate()
        coordinator = makeCoordinator(
            uncheckedAdmissionLimit: 0, replacementJournal: journal, membershipInterval: .seconds(60),
            sleep: { _ in await gate.wait() })
        for index in 0..<40 { enqueue("edit-\(index)", state: .discovered) }
        await coordinator.start()
        let initial = await coordinator.currentSnapshot()
        for index in 0..<40 {
            let id = "edit-\(index)"
            try journal.addSuperseded(earlier, for: source(id))
            recorder.recordUploadEvidence(source: source(id), revision: revision, replaces: [earlier])
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(0..<40).allSatisfy({ metadata.wasRequested(key("edit-\($0)")) }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue((0..<40).allSatisfy { metadata.wasRequested(key("edit-\($0)")) })
        let beforeTimer = await coordinator.currentSnapshot()
        XCTAssertEqual(beforeTimer.membershipRevision, initial.membershipRevision, "no event bypasses the throttle")
        await gate.release()
        let burst = await waitForSnapshot("all edits publish together") { $0.tiles.count == 40 }
        XCTAssertEqual(burst.membershipRevision - initial.membershipRevision, 1, "count actual membership publications")
    }

    func testRebuiltCoordinatorKeepsAnUnacknowledgedSettledReplacement() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .uploading)
        try journal.addSuperseded(earlier, for: source("p"))
        recorder.recordUploadEvidence(source: source("p"), revision: edit, replaces: [earlier])
        try journal.settle([earlier.nodeID], related: [], trashed: true, for: source("p"))
        recorder.recordHandoff(
            source: source("p"), revision: edit, remote: PhotoUID(volumeID: "vol", nodeID: "edit"), kind: .uploaded)
        XCTAssertTrue(
            queue.updateState(
                source: source("p"), revision: edit, state: .completed, attempts: nil, lastError: nil, updatedAt: date))
        await coordinator.start()
        await waitForSnapshot("the first coordinator consumed the events") { $0.tiles.first?.isSettled == true }
        await coordinator.close()
        recorder.finish()
        recorder = PendingBackupEventRecorder(
            store: store, replacementLedger: .shared(accountDataDirectory: directory), replacementJournal: journal,
            now: { [date] in date })
        coordinator = makeCoordinator(replacementJournal: journal)
        await coordinator.start()
        let rebuilt = await coordinator.currentSnapshot()
        XCTAssertEqual(rebuilt.tiles.first?.replaces, [earlier])
        XCTAssertEqual(rebuilt.tiles.first?.revision, edit)
        XCTAssertEqual(store.unacknowledgedHandoffs().count, 1)
    }

    func testLargeQueuedLoadDoesNotReadIndividualSourcesOrTheirJournals() async {
        await coordinator.close()
        let queue = CountingPendingQueue(count: 5_000, date: date)
        let journal = CountingPendingJournal()
        coordinator = PendingBackupCoordinator(
            store: store, queues: [.photoLibraryAsset: queue], metadataProvider: metadata, effects: effects,
            recorder: nil, replacementJournal: journal)
        await coordinator.start()
        XCTAssertEqual(queue.sourceReads, 0)
        XCTAssertEqual(queue.aggregateReads, 1)
        XCTAssertEqual(journal.reads, 0)
    }

    func testWatchedFolderResetDoesNotRepeatPhotoLibraryAggregateRead() async throws {
        await coordinator.close()
        let library = CountingPendingQueue(count: 0, date: date)
        let folder = CountingPendingQueue(count: 0, date: date)
        coordinator = PendingBackupCoordinator(
            store: store, queues: [.photoLibraryAsset: library, .fileURL: folder],
            metadataProvider: metadata, effects: effects, recorder: nil)
        await coordinator.start()
        XCTAssertEqual(library.aggregateReads, 1)
        folder.notifyAll()
        let folderDeadline = ContinuousClock.now + .seconds(5)
        while folder.unsettledReads < 2, ContinuousClock.now < folderDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        _ = await coordinator.currentSnapshot()
        XCTAssertEqual(folder.unsettledReads, 2, "the watched-folder reset was consumed")
        XCTAssertEqual(library.aggregateReads, 1, "only the photo-library queue owns the cosmetic read")
        library.notifyAll()
        let libraryDeadline = ContinuousClock.now + .seconds(5)
        while library.aggregateReads < 2, ContinuousClock.now < libraryDeadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(library.aggregateReads, 2, "a photo-library reset still refreshes admission")
    }

    func testDurableEvidenceAloneDoesNotRecoverRetiredHistoryForARecheck() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        try journal.addSuperseded(earlier, for: source("p"))
        try journal.settle([earlier.nodeID], related: [], trashed: true, for: source("p"))
        enqueue("p", state: .alreadyBackedUp)
        // Evidence loaded from an earlier process is deliberately not sent through the live recorder.
        XCTAssertTrue(store.recordUploadEvidence(key("p"), revision: revision, at: date))
        recorder.recordHandoff(
            source: source("p"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "link-edit"),
            kind: .deduplicated)
        await coordinator.start()

        let rechecked = await waitForSnapshot("the manifest recheck hands off without an upload") {
            $0.tiles.first?.isSettled == true
        }
        XCTAssertEqual(rechecked.tiles.first?.replaces, [], "durable evidence cannot hide a restored earlier photo")
    }

    func testQueuedEditOfABackedUpPhotoWaitsForEvidence() async throws {
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .queuedForUpload)
        await coordinator.start()
        let queued = await coordinator.currentSnapshot()
        XCTAssertTrue(queued.tiles.isEmpty, "queued state alone does not prove an edited upload")
        recorder.recordUploadEvidence(source: source("p"), revision: edit, replaces: [earlier])
        let decided = await waitForSnapshot("evidence admits the queued edit") { $0.tiles.count == 1 }
        XCTAssertEqual(decided.tiles.first?.replaces, [earlier])
    }

    func testRelaunchedQueuedEditRecoversSupersededMainWithoutLedgerRecord() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .queuedForUpload)
        try journal.addSuperseded(earlier, for: source("p"))
        XCTAssertTrue(store.recordUploadEvidence(key("p"), revision: edit, at: date))
        XCTAssertNil(recorder.replacementLedger.evidence(for: key("p"), revision: edit))
        await coordinator.start()

        let recovered = await coordinator.currentSnapshot()
        XCTAssertEqual(recovered.tiles.first?.revision, edit)
        XCTAssertEqual(recovered.tiles.first?.replaces, [earlier])
        XCTAssertEqual(recovered.tiles.first?.isSettled, false)
    }

    func testNewerDiscoveredEditKeepsEarlierUploadsBeforeItsEvidence() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .uploading)
        try journal.addSuperseded(earlier, for: source("p"))
        recorder.recordUploadEvidence(source: source("p"), revision: edit, replaces: [earlier])
        await coordinator.start()
        let first = await coordinator.currentSnapshot()
        XCTAssertEqual(first.tiles.first?.revision, edit)
        let newer = UploadBackupRevision(rawValue: edit.rawValue + 1)
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("p"), revision: newer, originalFilename: "p.heic",
                    state: .discovered, updatedAt: date)))
        let checking = await waitForSnapshot("the second edit owns the tile") { $0.tiles.first?.revision == newer }
        XCTAssertNil(recorder.replacementLedger.evidence(for: key("p"), revision: newer))
        XCTAssertEqual(checking.tiles.first?.replaces, [earlier])
    }

    func testSettlementNarrowedToEmptyDoesNotFallBackToSupersededJournal() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .uploading)
        try journal.addSuperseded(earlier, for: source("p"))
        recorder.recordUploadEvidence(source: source("p"), revision: edit, replaces: [earlier])
        recorder.settleUploadEvidence(source: source("p"), revision: edit, retired: [])
        await coordinator.start()
        XCTAssertEqual(recorder.replacementLedger.evidence(for: key("p"), revision: edit)?.replaces, [])
        // The recorded and the settled evidence arrive as two events; the settled one is final.
        let uploading = await waitForSnapshot("an empty ledger record remains authoritative") {
            $0.tiles.first?.replaces == []
        }
        XCTAssertEqual(uploading.tiles.count, 1)
    }

    func testSourceLeavingQueueDropsAllItsLedgerRevisions() async throws {
        enqueue("p", state: .uploading)
        for value in [revision, edit] {
            recorder.recordUploadEvidence(source: source("p"), revision: value, replaces: [earlier])
        }
        recorder.recordUploadEvidence(source: source("other"), revision: revision, replaces: [earlier])
        await coordinator.start()
        let initial = await coordinator.currentSnapshot()
        XCTAssertEqual(initial.tiles.count, 1)
        XCTAssertEqual(queue.removeSources(kind: .photoLibraryAsset, identifiers: ["p"]), 1)
        await waitForSnapshot("the removed source leaves the grid") { $0.tiles.isEmpty }
        XCTAssertNil(recorder.replacementLedger.evidence(for: key("p"), revision: revision))
        XCTAssertNil(recorder.replacementLedger.evidence(for: key("p"), revision: edit))
        XCTAssertNotNil(recorder.replacementLedger.evidence(for: key("other"), revision: revision))
    }

    func testReturnedSourceRecordsItsSameRevisionAgain() async throws {
        enqueue("p", state: .uploading)
        recorder.recordUploadEvidence(source: source("p"), revision: revision, replaces: [earlier])
        await coordinator.start()
        await waitForSnapshot("the edit shows") { $0.tiles.count == 1 }
        let excluded = await coordinator.exclude([key("p").localUID])
        XCTAssertTrue(excluded)
        // A late callback of the excluded attempt records nothing, also after the queue reloads its row.
        enqueue("p", state: .queuedForUpload)
        recorder.recordUploadEvidence(source: source("p"), revision: revision, replaces: [earlier])
        XCTAssertNil(recorder.replacementLedger.evidence(for: key("p"), revision: revision))
        // The person returns the unchanged photo to backup: the same revision starts a new attempt.
        let restored = await coordinator.restore([key("p").localUID])
        XCTAssertTrue(restored)
        recorder.recordUploadEvidence(source: source("p"), revision: revision, replaces: [earlier])
        XCTAssertEqual(recorder.replacementLedger.evidence(for: key("p"), revision: revision)?.replaces, [earlier])
    }

    func testReconciliationHandoffSeedsJournalWithoutUploadEvidence() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        recorder.finish()
        recorder = PendingBackupEventRecorder(
            store: store, replacementLedger: .shared(accountDataDirectory: directory), replacementJournal: journal,
            now: { [date] in date })
        coordinator = makeCoordinator(replacementJournal: journal)
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .needsRemoteReconciliation)
        try journal.addSuperseded(earlier, for: source("p"))
        await coordinator.start()
        recorder.recordHandoff(
            source: source("p"), revision: edit, remote: PhotoUID(volumeID: "vol", nodeID: "edit"), kind: .uploaded)
        let recovered = await waitForSnapshot("reconciliation captures the still-superseded main") {
            $0.tiles.first?.handoff != nil
        }
        XCTAssertEqual(recovered.tiles.first?.replaces, [earlier])
        try journal.settle([earlier.nodeID], related: [], trashed: true, for: source("p"))
        recorder.settleUploadEvidence(source: source("p"), revision: edit, retired: [earlier.nodeID])
        XCTAssertEqual(recorder.replacementLedger.replacementHandoffs().first?.evidence.replaces, [earlier])
    }

    func testAcknowledgmentDropsOlderLedgerRevisionsAndKeepsNewerOnes() async throws {
        let newer = UploadBackupRevision(rawValue: edit.rawValue + 1)
        let other = source("other")
        for value in [revision, edit, newer] {
            recorder.recordUploadEvidence(source: source("p"), revision: value, replaces: [earlier])
            if value <= edit {
                recorder.recordHandoff(source: source("p"), revision: value, remote: earlier, kind: .uploaded)
            }
        }
        recorder.recordUploadEvidence(source: other, revision: revision, replaces: [earlier])
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .completed)
        await coordinator.start()
        let settled = await coordinator.currentSnapshot()
        XCTAssertEqual(settled.tiles.first?.revision, edit)
        XCTAssertEqual(settled.tiles.first?.isSettled, true)
        await noteListedSources([key("p")])
        XCTAssertNil(recorder.replacementLedger.evidence(for: key("p"), revision: revision))
        XCTAssertNil(recorder.replacementLedger.evidence(for: key("p"), revision: edit))
        XCTAssertNotNil(recorder.replacementLedger.evidence(for: key("p"), revision: newer))
        XCTAssertNotNil(recorder.replacementLedger.evidence(for: PendingSourceKey(other), revision: revision))
    }

    func testAnEditAdmittedAfterALargeScanWaitsForItsCheck() async throws {
        await coordinator.close()
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 1, replacementJournal: journal)
        enqueue("new", state: .discovered)
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .discovered)
        await coordinator.start()

        // The new photo's check decides on an upload; two unchecked rows become one, below the limit.
        recorder.recordUploadEvidence(source: source("new"), revision: revision)
        let admitted = await waitForSnapshot("the new photo shows") { $0.tiles.contains { $0.key.identifier == "new" } }
        XCTAssertFalse(
            admitted.tiles.contains { $0.key.identifier == "p" },
            "the edit's earlier photo stands alone until its check")
    }

    func testTheTileOfAnEditStandsInPlaceOfTheEarlierPhoto() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        try journal.addSuperseded(earlier, for: source("p"))
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .uploading)
        recorder.recordUploadEvidence(source: source("p"), revision: edit, replaces: [earlier])
        await coordinator.start()

        let uploading = await waitForSnapshot("the edit uploads") { $0.tiles.count == 1 }
        XCTAssertEqual(uploading.tiles.first?.replaces, [earlier])
    }

    func testOnlyAnEarlierPhotoThatMovedToTheTrashStaysHidden() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        try journal.addSuperseded(earlier, for: source("p"))
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .uploading)
        recorder.recordUploadEvidence(source: source("p"), revision: edit, replaces: [earlier])
        await coordinator.start()
        await waitForSnapshot("the edit uploads") { [earlier] in $0.tiles.first?.replaces == [earlier] }

        try journal.settle([earlier.nodeID], related: [], trashed: true, for: source("p"))
        recorder.recordHandoff(
            source: source("p"), revision: edit, remote: PhotoUID(volumeID: "vol", nodeID: "link-edit"),
            kind: .uploaded)
        XCTAssertTrue(
            queue.updateState(
                source: source("p"), revision: edit, state: .completed, attempts: nil, lastError: nil, updatedAt: date))

        let settled = await waitForSnapshot("the replacement settled") { $0.tiles.first?.isSettled == true }
        XCTAssertEqual(settled.tiles.first?.replaces, [earlier], "the trashed photo stays hidden")
    }

    func testAnEarlierPhotoThatTheReplacementKeptShowsAgain() async throws {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        try journal.addSuperseded(earlier, for: source("p"))
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .uploading)
        recorder.recordUploadEvidence(source: source("p"), revision: edit, replaces: [earlier])
        await coordinator.start()
        await waitForSnapshot("the edit uploads") { [earlier] in $0.tiles.first?.replaces == [earlier] }

        // Another photo of the library still needs the earlier upload.
        try journal.settle([earlier.nodeID], related: [], trashed: false, for: source("p"))
        recorder.settleUploadEvidence(source: source("p"), revision: edit, retired: [])
        XCTAssertTrue(
            queue.updateState(
                source: source("p"), revision: edit, state: .completed, attempts: nil, lastError: nil, updatedAt: date))
        recorder.recordHandoff(
            source: source("p"), revision: edit, remote: PhotoUID(volumeID: "vol", nodeID: "link-edit"),
            kind: .uploaded)

        let settled = await waitForSnapshot("the replacement settled") { $0.tiles.first?.isSettled == true }
        XCTAssertEqual(settled.tiles.first?.replaces, [], "a kept photo shows again")
    }

    // MARK: - Admission

    private func preview(_ ids: [String]) async -> UUID {
        let batch = UUID()
        let photos = ids.map { UploadBackupAssetSnapshot(source: source($0), revision: edit, resourceCount: 1) }
        let info = PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "photo")
        await coordinator.beginPhotoCheck(
            batch, additions: photos, metadata: Dictionary(uniqueKeysWithValues: ids.map { ($0, info) }))
        return batch
    }

    func testFoundCopiesCannotSettleOrTrashPhotosFromAnUnwrittenPage() async throws {
        await coordinator.start()
        let batch = await preview(["deleted", "failed"])
        let visible = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(tileIDs(visible)), ["deleted", "failed"])

        // The proof is durable, but its event and the queue write are still pending.
        for id in ["deleted", "failed"] {
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: edit, remote: PhotoUID(volumeID: "", nodeID: id),
                        kind: .deduplicated, createdAt: date), allowsExcluded: false), .recorded)
        }
        let deleted = await coordinator.exclude([key("deleted").localUID])
        XCTAssertTrue(deleted)
        await coordinator.endPhotoCheck(batch)
        let ended = await coordinator.currentSnapshot()
        XCTAssertTrue(ended.tiles.isEmpty)
        XCTAssertTrue(ended.trashTiles.isEmpty)
        XCTAssertEqual(ended.excludedTiles.map(\.key.identifier), ["deleted"])
        let state = try XCTUnwrap(store.sourceStateRead(for: key("deleted")).state)
        XCTAssertNil(state.remote)
        XCTAssertFalse(state.needsRemoteTrash)
        XCTAssertEqual(queue.count(), 0)
    }

    func testPhotoChecksRespectExistingRowsAndShareTheUncheckedLimit() async throws {
        await coordinator.close()
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 3)
        enqueue("queued", state: .discovered)
        enqueue("earlier", state: .completed)
        XCTAssertTrue(store.recordSavedFromApp(localIdentifier: "saved", remote: earlier, at: date))
        // A live lookup for another revision must not turn a queue row back into a preview.
        let prior = UUID()
        let info = PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "photo")
        await recorder.beginPhotoCheck(
            prior, additions: [.init(source: source("queued"), revision: edit, resourceCount: 1)],
            metadata: ["queued": info])
        await coordinator.start()
        let attached = await coordinator.currentSnapshot()
        XCTAssertTrue(attached.previews.isEmpty)
        XCTAssertEqual(attached.tiles.first?.revision, revision)
        await recorder.endPhotoCheck(prior)

        let first = await preview(["one", "two", "earlier", "saved"])
        let visible = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(tileIDs(visible)), ["one", "two", "queued"])
        let second = await preview(["one", "two"])
        let excess = await preview(["over"])
        await coordinator.endPhotoCheck(first)
        let shared = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(tileIDs(shared)), ["one", "two", "queued"])
        await coordinator.endPhotoCheck(second)
        await coordinator.endPhotoCheck(excess)
        let after = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(after), ["queued"])

        // New work already occupies both free slots, but its notification has not arrived.
        queue.setChangeObserver(nil)
        enqueue("unseenA", state: .discovered)
        enqueue("unseenB", state: .checking)
        let pending = await preview(["new"])
        let full = await coordinator.currentSnapshot()
        XCTAssertFalse(tileIDs(full).contains("new"))
        await coordinator.endPhotoCheck(pending)
        XCTAssertEqual(queue.count(), 4)

        // The same cap applies to a page that writes without waiting for a remote proof.
        enqueue("outside", state: .discovered)
        await coordinator.endPhotoCheck(UUID(), written: ["outside"])
        let overflow = await coordinator.currentSnapshot()
        XCTAssertFalse(tileIDs(overflow).contains("outside"))
        _ = queue.removeSources(kind: .photoLibraryAsset, identifiers: ["outside"])
        await coordinator.endPhotoCheck(UUID(), written: ["outside"])

        // The committed page fits after eligibility checks, even with no remote lookup or queue notification.
        await coordinator.endPhotoCheck(UUID(), written: ["saved", "earlier", "unseenA", "unseenB"])
        let written = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(tileIDs(written)), ["queued", "unseenA", "unseenB"])
    }

    func testAcceptedPhotoStaysVisibleWhenAnotherPageEndsDuringCatalogRefresh() async throws {
        await coordinator.start()
        queue.setChangeObserver(nil)
        let accepted = await preview(["accepted", "found"])
        let cancelled = await preview(["cancelled"])
        enqueueEdit("accepted", state: .discovered)
        metadata.set(key("accepted"), .init(captureTime: date, mediaType: "image/heic", displayName: "photo"))
        let found = key("found")
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(key: found, revision: edit, remote: earlier, kind: .deduplicated, createdAt: date),
                allowsExcluded: false), .recorded)
        enqueueEdit("found", state: .alreadyBackedUp)
        enqueue("other", state: .discovered)
        let coordinator = try XCTUnwrap(coordinator)
        metadata.fetchGate = {
            // The coordinator has seen the proof. The person still sees the unconfirmed tile.
            let before = await coordinator.currentSnapshot()
            XCTAssertTrue(before.tiles.contains { $0.key == found && $0.revision == nil && $0.handoff == nil })
            let deleted = await coordinator.exclude([found.localUID])
            XCTAssertTrue(deleted)
            await coordinator.endPhotoCheck(cancelled)
            let during = await coordinator.currentSnapshot()
            XCTAssertEqual(during.tiles.map(\.key.identifier), ["accepted"])
        }
        await coordinator.endPhotoCheck(accepted, written: ["accepted", "found", "other"])
        metadata.fetchGate = nil
        let exclusion = try XCTUnwrap(store.sourceState(for: found))
        XCTAssertNil(exclusion.remote, "a waiting tile must not target a duplicate")
        XCTAssertFalse(exclusion.needsRemoteTrash)
        XCTAssertFalse(exclusion.remoteTrashed)
        let after = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(tileIDs(after)), ["accepted", "other"])
        XCTAssertEqual(after.tiles.first { $0.key.identifier == "accepted" }?.revision, edit)

        // The coordinator can also finish the entire merge before the presenter replaces
        // the selectable preview. A late delete still applies to the version on screen.
        let late = key("late")
        let batch = await preview([late.identifier])
        let presented = await coordinator.currentSnapshot()
        XCTAssertNotNil(presented.previews[late])
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(key: late, revision: edit, remote: earlier, kind: .deduplicated, createdAt: date),
                allowsExcluded: false), .recorded)
        enqueueEdit(late.identifier, state: .alreadyBackedUp)
        await coordinator.endPhotoCheck(batch, written: [late.identifier])
        let committed = await coordinator.currentSnapshot()
        XCTAssertNil(committed.previews[late])
        let deleted = await coordinator.exclude([late.localUID], presented: presented.previews)
        XCTAssertTrue(deleted)
        XCTAssertNil(try XCTUnwrap(store.sourceState(for: late)).remote)
    }

    func testAnEventDuringTheFirstMetadataReadCannotSplitTheImport() async throws {
        let batch = UUID()
        let waiting = key("waiting")
        let info = PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "photo")
        recorder.collectPhotoCheck(batch, identifiers: ["written", waiting.identifier])
        await recorder.beginPhotoCheck(
            batch, additions: [.init(source: source("waiting"), revision: edit, resourceCount: 1)],
            metadata: [waiting.identifier: info], deferAdmission: true)
        enqueue("written", state: .discovered)
        await recorder.endPhotoCheck(batch, written: ["written"])

        let grid = try XCTUnwrap(coordinator)
        let other = key("other")
        metadata.fetchGate = {
            // A second insert can ask for publication while the first page reads its catalog row.
            await grid.beginPhotoCheck(
                UUID(),
                additions: [
                    .init(
                        source: .init(kind: other.kind, identifier: other.identifier),
                        revision: .init(rawValue: 1), resourceCount: 1)
                ],
                metadata: [other.identifier: info])
            let during = await grid.currentSnapshot()
            let shown = Set(during.tiles.map(\.key.identifier))
            XCTAssertEqual(shown.contains("written"), shown.contains("waiting"))
        }
        await grid.start()
        metadata.fetchGate = nil
        let initial = await grid.currentSnapshot()
        XCTAssertEqual(Set(tileIDs(initial)), ["written", "waiting", "other"])
        await recorder.endPhotoCheck(batch)
    }

    func testACatalogPageWrittenDuringStartupCannotLeaveOnlyTheWaitingSuffix() async throws {
        let batch = UUID()
        let waiting = key("waiting")
        let written = key("written")
        let info = PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "photo")
        enqueue("unrelated", state: .discovered)
        metadata.set(written, info)
        let queue = try XCTUnwrap(queue)
        let recorder = try XCTUnwrap(recorder)
        let metadata = try XCTUnwrap(metadata)
        let row = UploadBackupSyncQueueEntry(
            source: source("written"), revision: edit, originalFilename: "photo", state: .discovered, updatedAt: date)
        let pending = UploadBackupAssetSnapshot(source: source("waiting"), revision: edit, resourceCount: 1)
        metadata.fetchGate = {
            metadata.fetchGate = nil
            // The first inventory has returned. Both pages are known to the recorder,
            // but the first page's queue notification has not reached the grid yet.
            queue.setChangeObserver(nil)
            recorder.collectPhotoCheck(batch, identifiers: [written.identifier, waiting.identifier])
            await recorder.beginPhotoCheck(
                batch, additions: [pending], metadata: [waiting.identifier: info], deferAdmission: true)
            XCTAssertTrue(queue.upsert(row))
            await recorder.endPhotoCheck(batch, written: [written.identifier])
        }
        await coordinator.start()
        metadata.fetchGate = nil
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(tileIDs(snapshot)), ["unrelated", "written", "waiting"])
        XCTAssertEqual(Set(snapshot.previews.keys), [waiting])
        await recorder.endPhotoCheck(batch)
    }

    func testAnInterruptedHandoffReadCannotMakeAnOversizedImportFit() async throws {
        await coordinator.close()
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 2)
        let photos = ["a", "b", "c"].map {
            UploadBackupAssetSnapshot(source: source($0), revision: edit, resourceCount: 1)
        }
        let detached =
            photos
            + (0..<62).map {
                UploadBackupAssetSnapshot(source: source("other-\($0)"), revision: edit, resourceCount: 1)
            }
        let failure = KeyedReadFailure(matching: Self.latestHandoffRead, limit: 1)
        try failure.install(on: store)
        defer { failure.remove(from: store) }
        let bounded = await recorder.boundedAdditions(detached)
        XCTAssertEqual(failure.count, 1)
        XCTAssertNil(bounded?.count, "an unknown handoff cannot free a slot before attachment")
        failure.remove(from: store)
        await coordinator.start()
        let step = KeyedReadFailure(matching: Self.latestHandoffRead, limit: 1)
        try step.install(on: store)
        defer { step.remove(from: store) }
        let batch = await preview(["a", "b", "c"])
        XCTAssertEqual(step.count, 1)
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertTrue(snapshot.tiles.isEmpty)
        await coordinator.endPhotoCheck(batch)
        step.remove(from: store)

        await coordinator.close()
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 2)
        XCTAssertTrue(store.recordSavedFromApp(localIdentifier: "saved", remote: earlier, at: date))
        let savedRead = KeyedReadFailure(matching: "FROM saved_from_app")
        try savedRead.install(on: store)
        defer { savedRead.remove(from: store) }
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: key("other-0"), presentation: nil)], at: date))
        let unknownSaved = await recorder.boundedAdditions(detached)
        XCTAssertNil(unknownSaved?.count)
        await coordinator.start()
        let unreadable = await preview(["saved"])
        let blocked = await coordinator.currentSnapshot()
        XCTAssertGreaterThan(savedRead.count, 0)
        XCTAssertTrue(blocked.tiles.isEmpty)
        await coordinator.endPhotoCheck(unreadable)
        savedRead.recover()
        let confirmed = await preview(["saved", "fresh"])
        let recovered = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(recovered), ["fresh"])
        await coordinator.endPhotoCheck(confirmed)
        await coordinator.close()
        let knownSaved = await recorder.boundedAdditions(detached)
        XCTAssertEqual(knownSaved?.count, 64)
        // An unreadable row invalidates the inventory even if SQLite reads the entire table.
        XCTAssertTrue(change("UPDATE saved_from_app SET local_id = 'saved' || char(0) || 'tail';"))
        XCTAssertNil(store.savedFromAppIdentifiers())
        let malformed = await recorder.boundedAdditions(detached)
        XCTAssertNil(malformed?.count)
    }

    func testAReplacedGridCannotAuthorizeAnExcludedPhotoAfterWithdrawal() async throws {
        await coordinator.start()
        let batch = UUID()
        let pending = key("revoked")
        let info = PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "photo")
        recorder.collectPhotoCheck(batch, identifiers: [pending.identifier])
        await recorder.beginPhotoCheck(
            batch, additions: [.init(source: source("revoked"), revision: edit, resourceCount: 1)],
            metadata: [pending.identifier: info])
        let excluded = await coordinator.exclude([pending.localUID])
        XCTAssertTrue(excluded)
        await recorder.withdrawPhotoCheck(batch, missing: [pending.identifier])
        // The outstanding proof finishes. Its old catalog entry must not revive access.
        metadata.set(pending, info)
        await recorder.endPhotoCheck(batch)
        await coordinator.close()
        coordinator = makeCoordinator()
        await coordinator.start()
        let reopened = await coordinator.currentSnapshot()
        XCTAssertTrue(reopened.trashTiles.isEmpty)
        XCTAssertTrue(reopened.excludedTiles.isEmpty)
    }

    func testLimitedAccessCanChangeDuringAndAfterATrashConfirmation() async throws {
        actor Selection {
            var allowed = "first"
            var next: LookupGate?
            func hold(_ lookup: LookupGate) { next = lookup }
            func change(to name: String = "second") { allowed = name }
            func visible(_ ids: [String]) async -> Set<String> {
                let result = Set(ids).intersection([allowed, "pending-" + allowed])
                let lookup = next
                next = nil
                await lookup?.pass()
                return result
            }
        }
        let selection = Selection()
        await coordinator.close()
        coordinator = makeCoordinator(accessiblePhotos: { await selection.visible($0) })
        enqueue("pending-first", state: .discovered)
        enqueue("pending-second", state: .discovered)
        await coordinator.start()
        let first = key("first")
        let second = key("second")
        let info = PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "photo")
        let preview = PendingPhotoPreview(revision: revision, presentation: info)
        metadata.set(first, info)
        metadata.set(second, info)
        let deleted = await coordinator.exclude(
            [first.localUID, second.localUID], presented: [first: preview, second: preview])
        XCTAssertTrue(deleted)
        let before = await coordinator.currentSnapshot()
        XCTAssertTrue(before.trashTiles.isEmpty)
        XCTAssertEqual(before.excludedTiles.map(\.key), [first])
        XCTAssertEqual(tileIDs(before), ["pending-first"])
        await selection.change()
        await coordinator.noteLibraryChanged()
        let after = try await awaitSnapshot("the first photo left the selection") {
            !$0.excludedTiles.contains { $0.key == first }
        }
        XCTAssertTrue(after.trashTiles.isEmpty)
        XCTAssertEqual(after.excludedTiles.map(\.key), [second])
        XCTAssertEqual(tileIDs(after), ["pending-second"])
        XCTAssertEqual(queue.count(), 2)
        XCTAssertEqual(store.sourceState(for: first)?.desired, .excluded)
        XCTAssertEqual(store.sourceState(for: second)?.desired, .excluded)

        // A delete can learn about a revoked selection before a Photos notification arrives.
        await selection.change(to: "undo")
        let undo = key("undo")
        let batch = UUID()
        recorder.collectPhotoCheck(batch, identifiers: ["undo"])
        await recorder.beginPhotoCheck(
            batch, additions: [.init(source: source("undo"), revision: edit, resourceCount: 1)],
            metadata: ["undo": info])
        let visible = await coordinator.currentSnapshot()
        XCTAssertNotNil(visible.previews[undo])
        // The confirmation's older positive answer must not overwrite a newer revocation.
        let gate = LookupGate()
        defer { gate.open() }
        await selection.hold(gate)
        let grid = try XCTUnwrap(coordinator)
        let exclusion = Task { await grid.exclude([undo.localUID]) }
        await gate.entered()
        await selection.change()
        await coordinator.noteLibraryChanged()
        _ = try await awaitSnapshot("revoked during confirmation") { $0.previews[undo] == nil }
        gate.open()
        let removed = await exclusion.value
        XCTAssertTrue(removed)
        let hidden = await coordinator.currentSnapshot()
        XCTAssertFalse(hidden.excludedTiles.contains { $0.key == undo })
        XCTAssertFalse(hidden.trashTiles.contains { $0.key == undo })
        let restored = await coordinator.restore([undo.localUID])
        XCTAssertTrue(restored)
        let held = await coordinator.currentSnapshot()
        XCTAssertNil(held.previews[undo])
        XCTAssertFalse(tileIDs(held).contains("undo"))
        await selection.change(to: "undo")
        await coordinator.noteLibraryChanged()
        _ = try await awaitSnapshot("a fresh grant readmits the pending photo") { $0.previews[undo] != nil }
        await recorder.endPhotoCheck(batch)
    }

    func testRowsThatBecomeEligibleLaterNeedCurrentAccessAndRecoverAfterAThumbnailMiss() async throws {
        actor Selection {
            var allowed = false
            func grant() { allowed = true }
            func visible(_ ids: [String]) -> Set<String> { allowed ? Set(ids) : [] }
        }
        let selection = Selection()
        await coordinator.close()
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 1, accessiblePhotos: { await selection.visible($0) })
        let denied = key("denied")
        enqueue("denied", state: .discovered)
        enqueue("other", state: .discovered)
        await coordinator.start()
        let initial = await coordinator.currentSnapshot()
        XCTAssertTrue(initial.tiles.isEmpty)
        XCTAssertEqual(metadata.reads(of: denied), 0)
        queue.setChangeObserver(nil)
        _ = queue.removeSources(kind: .photoLibraryAsset, identifiers: ["other"])
        await coordinator.endPhotoCheck(UUID(), written: ["other"])
        let later = await coordinator.currentSnapshot()
        XCTAssertTrue(later.tiles.isEmpty)
        XCTAssertEqual(queue.count(), 1)
        await selection.grant()
        await coordinator.noteLibraryChanged()
        _ = try await awaitSnapshot("newly authorized") { $0.tiles.map(\.key) == [denied] }
        let returned = PhotoLibraryCatalogEntry(
            localIdentifier: denied.identifier, creationDate: date, modificationDate: date, pixelWidth: 10,
            pixelHeight: 10, durationSeconds: 0, mediaKind: .image, isLivePhoto: false, resources: [],
            contentFingerprint: 1, metadataRevision: 1, firstSeenAt: date, lastSeenAt: date)
        let writer = UUID()
        recorder.collectPhotoCheck(writer, identifiers: [denied.identifier])
        await recorder.beginPhotoCheck(writer, additions: [], metadata: [:])
        await coordinator.noteSourcesMissing([denied.localUID])
        _ = try await awaitSnapshot("the thumbnail lookup missed") { $0.tiles.isEmpty }
        await recorder.confirmPhotoAccess(writer, present: [returned])
        let stale = await coordinator.currentSnapshot()
        XCTAssertTrue(stale.tiles.isEmpty)
        await recorder.endPhotoCheck(writer)
        await recorder.confirmPhotoAccess(UUID(), present: [returned])
        let back = await coordinator.currentSnapshot()
        XCTAssertEqual(back.tiles.map(\.key), [denied])
        let removed = await coordinator.exclude([denied.localUID])
        XCTAssertTrue(removed)
        await coordinator.noteSourcesMissing([denied.localUID])
        _ = try await awaitSnapshot("the excluded thumbnail lookup missed") { $0.excludedTiles.isEmpty }
        await recorder.confirmPhotoAccess(UUID(), present: [returned])
        await coordinator.noteLibraryChanged()
        let excluded = try await awaitSnapshot("confirmed in Photos, still excluded") {
            $0.excludedTiles.map(\.key) == [denied]
        }
        XCTAssertTrue(excluded.trashTiles.isEmpty)
        XCTAssertTrue(excluded.tiles.isEmpty)
        XCTAssertEqual(store.sourceState(for: denied)?.desired, .excluded)
    }

    func testASettledTileWhoseHandoffIsAnotherDevicesCopyIsNotTrashed() async throws {
        let settled = key("settled")
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: settled, revision: edit, remote: PhotoUID(volumeID: "vol", nodeID: "other-device"),
                    kind: .deduplicated, createdAt: date), allowsExcluded: false), .recorded)
        enqueueEdit("settled", state: .alreadyBackedUp)
        metadata.set(settled, .init(captureTime: date, mediaType: "image/heic", displayName: "photo"))
        await coordinator.start()
        let visible = await coordinator.currentSnapshot()
        XCTAssertTrue(visible.tiles.contains { $0.key == settled })

        let deleted = await coordinator.exclude([settled.localUID])
        XCTAssertTrue(deleted)
        let state = try XCTUnwrap(store.sourceState(for: settled))
        XCTAssertNil(state.remote, "a copy that only another device uploaded must not be trashed")
        XCTAssertFalse(state.needsRemoteTrash)

        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: settled, revision: edit, remote: PhotoUID(volumeID: "vol", nodeID: "other-device"),
                    kind: .deduplicated, createdAt: date)),
            .recorded,
            "a duplicate result that arrives after exclusion must not gain trash authority")
        let lateState = try XCTUnwrap(store.sourceState(for: settled))
        XCTAssertNil(lateState.remote)
        XCTAssertFalse(lateState.needsRemoteTrash)

        let ownEarlier = PhotoUID(volumeID: "vol", nodeID: "own-earlier")
        let otherCopy = PhotoUID(volumeID: "vol", nodeID: "other-copy")
        let edited = key("edited-copy")
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: edited, revision: edit, remote: otherCopy, kind: .deduplicated, createdAt: date)),
            .recorded)
        let excluded = try store.seedLegacy(edited, .sent(ownEarlier), at: date)
        XCTAssertTrue(
            store.completeEffect(
                .remoteTrash, for: edited, generation: excluded.generation,
                remoteLinkID: ownEarlier.nodeID, at: date))
        let afterEarlierTrash = try XCTUnwrap(store.sourceState(for: edited))
        XCTAssertEqual(afterEarlierTrash.remote, ownEarlier)
        XCTAssertTrue(afterEarlierTrash.remoteTrashed)
        XCTAssertFalse(
            afterEarlierTrash.needsRemoteTrash, "a later deduplicated handoff must not become the next trash duty")
    }

    func testAFailedSavedFromAppReadDoesNotHidePhotoTiles() async throws {
        await coordinator.close()
        coordinator = makeCoordinator()
        enqueue("plain", state: .discovered)
        metadata.set(key("plain"), .init(captureTime: date, mediaType: "image/heic", displayName: "photo"))
        let failure = KeyedReadFailure(matching: "FROM saved_from_app")
        try failure.install(on: store)
        defer { failure.remove(from: store) }
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(snapshot.tiles.map(\.key), [key("plain")], "a failed read must not empty the grid")
        await coordinator.close()
    }

    func testANoteSourcesMissingPublishesAtOnce() async throws {
        await coordinator.close()
        coordinator = makeCoordinator(membershipInterval: .seconds(60))
        enqueue("gone", state: .discovered)
        enqueue("excluded", state: .discovered, captureOffset: 1)
        await coordinator.start()
        let before = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(before.tiles.map(\.key)), [key("gone"), key("excluded")])
        await coordinator.noteSourcesMissing([key("gone").localUID])
        let after = await coordinator.currentSnapshot()
        XCTAssertEqual(after.tiles.map(\.key), [key("excluded")], "the withdrawn photo leaves in the same publish")

        let removed = await coordinator.exclude([key("excluded").localUID])
        XCTAssertTrue(removed)
        let excluded = await coordinator.currentSnapshot()
        XCTAssertEqual(excluded.excludedTiles.map(\.key), [key("excluded")])
        await coordinator.noteSourcesMissing([key("excluded").localUID])
        let missing = await coordinator.currentSnapshot()
        XCTAssertTrue(missing.excludedTiles.isEmpty, "the excluded photo leaves in the same publish")
        await coordinator.close()
    }

    func testFewNewPhotosShowAtOnceBeforeTheirCheck() async throws {
        enqueue("a", state: .discovered)
        enqueue("b", state: .discovered, captureOffset: 1)
        enqueue("c", state: .checking, captureOffset: 2)
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ["a", "b", "c"], "a few new photos show together, each with an empty ring")
        XCTAssertTrue(snapshot.tiles.allSatisfy { $0.badge == .waiting })
    }

    func testUncheckedPhotoShowsOnceItsCheckPassed() async throws {
        await coordinator.close()
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 0)
        enqueue("fresh", state: .discovered)
        await coordinator.start()
        let initial = await coordinator.currentSnapshot()
        XCTAssertTrue(initial.tiles.isEmpty, "an unchecked photo of a large scan can be a copy of a Proton photo")

        recorder.recordUploadEvidence(source: source("fresh"), revision: revision)
        let snapshot = await waitForSnapshot("evidence admits the tile") { $0.tiles.count == 1 }
        let tile = try XCTUnwrap(snapshot.tiles.first)
        XCTAssertEqual(tile.item.uid, PhotoUID(localPending: .photoLibrary, identifier: "fresh"))
        XCTAssertEqual(tile.badge, .waiting)
        XCTAssertEqual(
            tile.item.captureTime.timeIntervalSince1970, 1_750_000_000,
            "the capture time is floored to whole seconds, as Proton stores it")
    }

    func testCheckedStatesShowWithoutStoredEvidence() async {
        enqueue("queued", state: .queuedForUpload)
        enqueue("dup", state: .alreadyBackedUp)
        enqueue("gone", state: .skippedRemoteDeletion)
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ["queued"])
    }

    /// A row that failed, was paused or was blocked before its duplicate check has no upload evidence. A coordinator
    /// that starts over such rows is a relaunch: the photos still show, each with the mark of its state.
    func testAPhotoParkedBeforeItsCheckShowsAfterARestart() async {
        enqueue("failed", state: .failed)
        enqueue("paused", state: .paused, captureOffset: 1)
        enqueue("draft", state: .blockedByDraft, captureOffset: 2)
        enqueue("permanent", state: .failedPermanent, captureOffset: 3)
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ["failed", "paused", "draft", "permanent"])
        XCTAssertEqual(snapshot.tiles.map(\.badge), [.waiting, .waiting, .waiting, .attention])
    }

    /// Parked photos keep their tiles when the unchecked photos reach the admission limit.
    func testParkedPhotosShowBesideAnUncheckedPhotoAtItsAdmissionLimit() async {
        await coordinator.close()
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 1)
        enqueue("new", state: .discovered)
        enqueue("stuck", state: .failed, captureOffset: 1)
        enqueue("refused", state: .failedPermanent, captureOffset: 2)
        await coordinator.start()
        let started = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(started), ["new", "stuck", "refused"])
        XCTAssertEqual(started.counts.parkedSources, 2)
        XCTAssertTrue(started.counts.parkedAdmitted)

        setState("refused", .dismissedFailure)
        enqueue("marker", state: .queuedForUpload, captureOffset: 3)
        let dismissed = await waitForSnapshot("the dismissal arrived") {
            $0.tiles.contains { $0.key.identifier == "marker" }
        }
        XCTAssertEqual(tileIDs(dismissed), ["new", "stuck", "marker"])
        XCTAssertEqual(dismissed.counts.parkedSources, 1)
        XCTAssertTrue(dismissed.counts.parkedAdmitted)
    }

    func testParkedPhotosStayVisibleAfterRestartAcrossAdmissionPages() async {
        let ids = (0..<65).map { "parked-\($0)" }
        for (index, id) in ids.enumerated() {
            enqueue(id, state: index.isMultiple(of: 2) ? .failed : .paused, captureOffset: Double(index))
        }
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ids)
        XCTAssertEqual(snapshot.counts.parkedSources, ids.count)
    }

    func testStartupBoundsParkedPhotoMetadataReadsAndKeepsTheNewest() async {
        let ids = (0..<501).map { "parked-\($0)" }
        for (index, id) in ids.enumerated() {
            enqueue(id, state: .paused, captureOffset: Double(index))
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: source(id), revision: revision, originalFilename: "photo.heic", state: .paused,
                        updatedAt: date.addingTimeInterval(Double(index)))))
        }
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()

        XCTAssertEqual(snapshot.tiles.count, 500)
        XCTAssertFalse(metadata.wasRequested(key(ids[0])))
        XCTAssertTrue(metadata.wasRequested(key(ids[500])))
    }

    /// A parked edit of a backed-up photo does not show beside its Proton photo after a restart: its earlier revision is
    /// read like the one of an unchecked edit.
    func testAParkedEditOfABackedUpPhotoStaysHiddenAfterARestart() async {
        enqueue("photo", state: .completed)
        enqueueEdit("photo", state: .failed)
        enqueue("marker", state: .failed, captureOffset: 1)
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ["marker"], "the earlier Proton photo represents the edit")
    }

    func testALowerParkedBurstRevisionDoesNotDuplicateItsBackedUpPhoto() async {
        await coordinator.close()
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 1)
        enqueue("burst", state: .paused)
        enqueueEdit("burst", state: .completed)
        enqueue("marker", state: .paused, captureOffset: 1)
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ["marker"])
    }

    func testPhotoSavedByTheAppNeverShows() async {
        enqueue("saved", state: .queuedForUpload)
        await coordinator.start()
        await coordinator.recordSavedFromApp(localIdentifier: "saved", remote: PhotoUID(volumeID: "v", nodeID: "n"))
        await waitForSnapshot("a saved photo leaves the grid") { $0.tiles.isEmpty }
    }

    func testInaccessiblePhotoNeverShows() async {
        enqueue("hidden", state: .queuedForUpload)
        metadata.remove(key("hidden"))
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertTrue(snapshot.tiles.isEmpty)
    }

    func testTilesFollowTimelineOrder() async {
        enqueue("late", state: .queuedForUpload, captureOffset: 60)
        enqueue("early", state: .queuedForUpload, captureOffset: -60)
        enqueue("middle", state: .queuedForUpload)
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ["early", "middle", "late"])

        enqueue("first", state: .queuedForUpload, captureOffset: -120)
        await waitForSnapshot("an incremental insert keeps the order") {
            $0.tiles.map(\.key.identifier) == ["first", "early", "middle", "late"]
        }
    }

    // MARK: - Progress and handoff

    func testProgressUpdatesOnlyTheProgressMap() async throws {
        enqueue("up", state: .uploading)
        await coordinator.start()
        let before = await coordinator.currentSnapshot()

        recorder.reportProgress(source: source("up"), revision: revision, step: 7)
        let during = await waitForSnapshot("the step arrives") { !$0.progress.isEmpty }
        XCTAssertEqual(during.membershipRevision, before.membershipRevision, "progress must not rebuild tiles")
        let tile = try XCTUnwrap(during.tiles.first)
        XCTAssertEqual(during.badge(for: tile), .uploading(step: 7))

        recorder.reportProgress(source: source("up"), revision: revision, step: nil)
        await waitForSnapshot("the progress ends") { $0.progress.isEmpty }
    }

    func testSettledSourceRetiresOnlyAfterItsProtonPhotoIsListed() async throws {
        enqueue("done", state: .uploading)
        await coordinator.start()
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-done")
        recorder.recordHandoff(source: source("done"), revision: revision, remote: remote, kind: .uploaded)
        setState("done", .completed)

        let settled = await waitForSnapshot("the tile shows the checkmark") { $0.tiles.first?.isSettled == true }
        XCTAssertEqual(settled.tiles.first?.badge, .done)
        XCTAssertEqual(settled.tiles.first?.handoff, remote)

        await noteListedSources([key("done")])
        await waitForSnapshot("the tile retires after the checkmark lingered") { $0.tiles.isEmpty }
        XCTAssertTrue(store.unacknowledgedHandoffs().isEmpty)
    }

    func testALateExcludedUploadWriteCannotChangeItsHandoff() throws {
        let sourceKey = key("late")
        let remote = PhotoUID(volumeID: "vol", nodeID: "upload")
        let upload = PendingHandoff(
            key: sourceKey, revision: revision, remote: remote, kind: .uploaded, createdAt: date)
        let exclusion = PendingExclusionRequest(key: sourceKey, presentation: nil)
        let before = try XCTUnwrap(store.exclude([exclusion], at: date)?.first)
        let connection = try storeConnection(try XCTUnwrap(store))
        XCTAssertEqual(
            connection.withLock {
                sqlite3_exec(
                    connection.database,
                    """
                    CREATE TRIGGER change_handoff AFTER INSERT ON handoff WHEN NEW.source_id='late' BEGIN
                        UPDATE handoff SET remote_link_id='unproven' WHERE source_id='late';
                    END;
                    """, nil, nil, nil)
            }, SQLITE_OK)

        XCTAssertEqual(store.recordHandoff(upload), .failed)
        XCTAssertEqual(store.handoffRead(for: sourceKey, revision: revision), .readable(nil))
        XCTAssertEqual(store.sourceState(for: sourceKey), before)
    }

    func testAListedOlderHandoffCannotAcknowledgeANewerSameLinkHandoff() throws {
        let sourceKey = key("photo")
        let remote = PhotoUID(volumeID: "vol", nodeID: "shared")
        let next = UploadBackupRevision(rawValue: revision.rawValue + 1)
        let first = PendingHandoff(
            key: sourceKey, revision: revision, remote: remote, kind: .deduplicated, createdAt: date)
        let second = PendingHandoff(
            key: sourceKey, revision: next, remote: remote, kind: .deduplicated, createdAt: date)
        XCTAssertEqual(store.recordHandoff(first), .recorded)
        XCTAssertEqual(store.recordHandoff(second), .recorded)
        let listed = PendingHandoffIdentity(key: sourceKey, revision: revision, remote: remote)

        XCTAssertEqual(store.acknowledgeListedHandoffs([listed]), [listed])
        XCTAssertEqual(store.unacknowledgedHandoffs(), [second])
    }

    func testAFoundHandoffCannotChangeAnEarlierSourcesTrashAuthority() async throws {
        let a = PendingHandoff(
            key: key("a"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "prior"),
            kind: .deduplicated, createdAt: date)
        let b = PendingHandoff(
            key: key("b"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "second"),
            kind: .deduplicated, createdAt: date)
        XCTAssertEqual(store.recordHandoff(a), .recorded)
        let connection = try storeConnection(try XCTUnwrap(store))
        XCTAssertEqual(
            connection.withLock {
                sqlite3_exec(
                    connection.database,
                    """
                    CREATE TRIGGER change_prior_handoff AFTER INSERT ON handoff WHEN NEW.source_id='b' BEGIN
                        UPDATE handoff SET kind='uploaded', remote_link_id='unproven' WHERE source_id='a';
                    END;
                    """, nil, nil, nil)
            }, SQLITE_OK)
        XCTAssertEqual(store.recordFoundHandoffs([a, b]), [.failed, .failed])
        XCTAssertEqual(
            connection.withLock {
                sqlite3_exec(connection.database, "DROP TRIGGER change_prior_handoff;", nil, nil, nil)
            }, SQLITE_OK)
        await coordinator.close()
        recorder.finish()
        store.close()
        store = try XCTUnwrap(PendingBackupManifestStore(url: storeURL))
        recorder = PendingBackupEventRecorder(store: store, now: { [date] in date })
        coordinator = makeCoordinator()
        XCTAssertEqual(store.handoffRead(for: a.key, revision: a.revision), .readable(a))
        XCTAssertEqual(store.handoffRead(for: b.key, revision: b.revision), .readable(nil))

        enqueue("a", state: .alreadyBackedUp)
        await coordinator.start()
        await coordinator.exclude([a.key.localUID])
        XCTAssertNil(try XCTUnwrap(store.sourceState(for: a.key)).remote)
    }

    func testReplayingAnAcknowledgedHandoffDoesNotPublishASecondTile() async throws {
        enqueue("done", state: .completed)
        let remote = PhotoUID(volumeID: "vol", nodeID: "listed")
        let handoff = PendingHandoff(
            key: key("done"), revision: revision, remote: remote, kind: .uploaded, createdAt: date)
        XCTAssertEqual(store.recordHandoff(handoff), .recorded)
        XCTAssertTrue(store.acknowledgeHandoffs([(handoff.key, handoff.revision)]))
        await coordinator.start()
        let before = await coordinator.currentSnapshot()
        XCTAssertTrue(before.tiles.isEmpty)

        let publications = recorder.recordedHandoffs
        XCTAssertEqual(
            recorder.recordHandoff(source: source("done"), revision: revision, remote: remote, kind: .uploaded),
            .recorded)
        XCTAssertEqual(recorder.recordedHandoffs, publications)
        XCTAssertTrue(store.unacknowledgedHandoffs().isEmpty)
        let after = await coordinator.currentSnapshot()
        XCTAssertTrue(after.tiles.isEmpty)
    }

    func testAListingOfAReplacedHandoffCannotAcknowledgeItsSuccessor() async throws {
        enqueue("changing", state: .completed)
        let first = PhotoUID(volumeID: "vol", nodeID: "first")
        let second = PhotoUID(volumeID: "vol", nodeID: "second")
        let recorded = PendingHandoff(
            key: key("changing"), revision: revision, remote: first, kind: .uploaded, createdAt: date)
        XCTAssertEqual(store.recordHandoff(recorded), .recorded)
        await coordinator.start()
        let listed = await coordinator.currentSnapshot()
        let original = try XCTUnwrap(listed.tiles.first)
        XCTAssertEqual(original.handoff, first)

        XCTAssertEqual(
            recorder.recordHandoff(source: source("changing"), revision: revision, remote: second, kind: .uploaded),
            .recorded)
        _ = try await awaitSnapshot("the replacement shows") { $0.tiles.first?.handoff == second }
        await coordinator.noteRemotePresence([try XCTUnwrap(PendingHandoffIdentity(original))])
        XCTAssertEqual(store.unacknowledgedHandoffs().map(\.remote), [second])
        let current = await coordinator.currentSnapshot()
        XCTAssertEqual(current.tiles.first?.handoff, second)
    }

    func testFinishingTheLingerDoesNotRemoveASameRevisionReplacement() async throws {
        let linger = LookupGate()
        await coordinator.close()
        coordinator = makeCoordinator(sleep: { duration in
            if duration == .milliseconds(20) { await linger.pass() }
        })
        defer { linger.open() }
        for id in ["changing", "unchanged"] {
            enqueue(id, state: .completed)
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: id),
                        kind: .uploaded, createdAt: date)),
                .recorded)
        }
        await coordinator.start()
        _ = try await awaitSnapshot("both settled tiles show") { $0.tiles.count == 2 }
        await noteListedSources([key("changing"), key("unchanged")])
        await linger.entered()

        let replacement = PhotoUID(volumeID: "vol", nodeID: "replacement")
        XCTAssertEqual(
            recorder.recordHandoff(
                source: source("changing"), revision: revision, remote: replacement, kind: .uploaded),
            .recorded)
        _ = try await awaitSnapshot("the replacement shows") { $0.tiles.contains { $0.handoff == replacement } }
        linger.open()

        let retired = try await awaitSnapshot("the unchanged handoff retires") {
            $0.tiles.allSatisfy { $0.key.identifier != "unchanged" }
        }
        XCTAssertEqual(retired.tiles.compactMap(\.handoff), [replacement])
        XCTAssertEqual(store.unacknowledgedHandoffs().map(\.remote), [replacement])
    }

    private func handoffIdentity(_ id: String, revision: UploadBackupRevision? = nil) -> PendingHandoffIdentity {
        PendingHandoffIdentity(
            key: key(id), revision: revision ?? self.revision, remote: PhotoUID(volumeID: "vol", nodeID: id))
    }

    func testAnAbsenceOfAReplacedHandoffDoesNotRecheckItsSuccessor() async throws {
        enqueue("proven", state: .alreadyBackedUp)
        let earlier = PhotoUID(volumeID: "vol", nodeID: "earlier")
        let current = PhotoUID(volumeID: "vol", nodeID: "current")
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("proven"), revision: revision, remote: earlier, kind: .deduplicated, createdAt: date)),
            .recorded)
        await coordinator.start()
        let oldListing = try await awaitSnapshot("the earlier handoff shows") { $0.tiles.first?.handoff == earlier }
        let tile = try XCTUnwrap(oldListing.tiles.first)
        XCTAssertEqual(
            recorder.recordHandoff(source: source("proven"), revision: revision, remote: current, kind: .deduplicated),
            .recorded)
        _ = try await awaitSnapshot("the new handoff shows") { $0.tiles.first?.handoff == current }

        await coordinator.noteRemoteAbsence(
            [try XCTUnwrap(PendingHandoffIdentity(tile))], listedSince: date.addingTimeInterval(1))

        XCTAssertTrue(effects.rechecked.isEmpty, "the earlier listing cannot recheck the new link")
    }

    func testAnAcknowledgementWriteFailureLetsTheNextListingRetireTheHandoff() async throws {
        await coordinator.close()
        let linger = LookupGate()
        defer { linger.open() }
        coordinator = makeCoordinator(sleep: { duration in
            if duration == .milliseconds(20) { await linger.pass() }
        })
        enqueue("proven", state: .alreadyBackedUp)
        let remote = PhotoUID(volumeID: "vol", nodeID: "proven")
        let handoff = PendingHandoff(
            key: key("proven"), revision: revision, remote: remote, kind: .deduplicated, createdAt: date)
        XCTAssertEqual(store.recordHandoff(handoff), .recorded)
        await coordinator.start()
        let settled = try await awaitSnapshot("the settled tile shows") { $0.tiles.first?.isSettled == true }
        let listed = try XCTUnwrap(settled.tiles.compactMap(PendingHandoffIdentity.init).first)
        let failure = try SQLiteStatementFaults(in: store!) { $0.contains("UPDATE handoff SET acknowledged=1") }
        defer { failure.stop() }

        await coordinator.noteRemotePresence([listed])
        XCTAssertGreaterThan(failure.firedCount, 0)
        XCTAssertEqual(store.unacknowledgedHandoffs(), [handoff])
        failure.stop()

        await coordinator.noteRemotePresence([listed])
        linger.open()
        _ = try await awaitSnapshot("the second listing retires the handoff") { $0.tiles.isEmpty }
        XCTAssertTrue(store.unacknowledgedHandoffs().isEmpty)
    }

    /// A photo settled by a proof of its Proton copy shows until the listing shows that copy. When a complete listing
    /// that started after the proof lacks it, Proton no longer has the photo: the row goes back to the duplicate check,
    /// once per photo in a session, and the photo keeps its tile while it waits.
    func testASettledPhotoThatALaterCompleteListingLacksGoesBackToItsCheck() async throws {
        enqueue("proven", state: .alreadyBackedUp)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("proven"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "proven"),
                    kind: .deduplicated, createdAt: date)),
            .recorded)
        await coordinator.start()
        await waitForSnapshot("the proven photo shows") { $0.tiles.first?.isSettled == true }

        await coordinator.noteRemoteAbsence([handoffIdentity("proven")], listedSince: date.addingTimeInterval(1))
        XCTAssertEqual(effects.rechecked.map(\.key), [key("proven")])
        XCTAssertEqual(effects.rechecked.first?.row.revision, revision)
        XCTAssertEqual(effects.rechecked.first?.remote, PhotoUID(volumeID: "vol", nodeID: "proven"))
        await coordinator.noteRemoteAbsence([handoffIdentity("proven")], listedSince: date.addingTimeInterval(2))
        XCTAssertEqual(effects.rechecked.count, 1, "a recheck that took effect runs once per session")
        await waitForSnapshot("the support report counts the reopen") { $0.counts.rechecksReopened == 1 }

        // The reopened row waits for its check, and the photo keeps its tile meanwhile.
        XCTAssertEqual(
            queue.reopenRestoredCompound(
                UploadBackupSyncQueueEntry(
                    source: source("proven"), revision: revision, originalFilename: "proven.heic",
                    state: .alreadyBackedUp, updatedAt: date),
                at: date),
            true)
        let waiting = await waitForSnapshot("the photo waits for its check") { $0.tiles.first?.isSettled == false }
        XCTAssertEqual(tileIDs(waiting), ["proven"])
        XCTAssertEqual(waiting.tiles.first?.badge, .waiting)

        // The check finds the photo in the Proton trash: the deletion rule keeps it out of the backup.
        setState("proven", .skippedRemoteDeletion)
        let skipped = await waitForSnapshot("the skipped photo leaves") { $0.tiles.isEmpty }
        XCTAssertEqual(skipped.counts.recheckEndedSkippedDeletion, 1)
        XCTAssertEqual(skipped.counts.recheckEndedBackedUp + skipped.counts.recheckEndedUploaded, 0)
    }

    /// Only a complete listing that started after the handoff proves that Proton lacks the photo. An older listing,
    /// another revision, an unsettled row and a photo without a tile put nothing back.
    func testAnAbsenceProvesNothingWithoutALaterListingOfASettledTile() async throws {
        enqueue("proven", state: .alreadyBackedUp)
        enqueue("uploading", state: .uploading, captureOffset: 1)
        enqueue("gone", state: .completed, captureOffset: 2)
        metadata.remove(key("gone"))
        for id in ["proven", "uploading", "gone"] {
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: id),
                        kind: .uploaded, createdAt: id == "gone" ? date.addingTimeInterval(-90) : date)),
                .recorded)
        }
        await coordinator.start()
        let started = await waitForSnapshot("the photos with metadata show") { $0.tiles.count == 2 }
        XCTAssertEqual(started.counts.oldestOpenHandoffAgeSeconds, 90)

        await coordinator.noteRemoteAbsence([handoffIdentity("proven")], listedSince: date)
        await coordinator.noteRemoteAbsence([handoffIdentity("proven")], listedSince: date.addingTimeInterval(-1))
        let other = UploadBackupRevision(rawValue: revision.rawValue + 1)
        await coordinator.noteRemoteAbsence(
            [handoffIdentity("proven", revision: other)], listedSince: date.addingTimeInterval(1))
        await coordinator.noteRemoteAbsence([handoffIdentity("uploading")], listedSince: date.addingTimeInterval(1))
        await coordinator.noteRemoteAbsence([handoffIdentity("gone")], listedSince: date.addingTimeInterval(1))
        XCTAssertTrue(effects.rechecked.isEmpty, "\(effects.rechecked.map(\.key.identifier))")
        let unchanged = await coordinator.currentSnapshot()
        XCTAssertEqual(unchanged.counts.rechecksReopened + unchanged.counts.rechecksNotDone, 0)

        await coordinator.close()
        await coordinator.noteRemoteAbsence([handoffIdentity("proven")], listedSince: date.addingTimeInterval(1))
        XCTAssertTrue(effects.rechecked.isEmpty, "a closed coordinator asks for nothing")
    }

    /// A complete listing can carry new evidence even after a direct lookup found the photo in Proton.
    func testARecheckThatCouldNotRunAsksAgainWithTheNextListing() async throws {
        enqueue("proven", state: .alreadyBackedUp)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("proven"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "proven"),
                    kind: .deduplicated, createdAt: date)),
            .recorded)
        await coordinator.start()
        await waitForSnapshot("the proven photo shows") { $0.tiles.first?.isSettled == true }
        let absent: Set = [handoffIdentity("proven")]

        effects.recheckOutcome = .notDone
        await coordinator.noteRemoteAbsence(absent, listedSince: date.addingTimeInterval(1))
        await coordinator.noteRemoteAbsence(absent, listedSince: date.addingTimeInterval(1))
        XCTAssertEqual(effects.rechecked.count, 1, "the same listing does not ask again")

        effects.recheckOutcome = .stillInProton
        await coordinator.noteRemoteAbsence(absent, listedSince: date.addingTimeInterval(2))
        XCTAssertEqual(effects.rechecked.count, 2, "the next listing asks again")
        effects.recheckOutcome = .reopened
        await coordinator.noteRemoteAbsence(absent, listedSince: date.addingTimeInterval(3))
        await coordinator.noteRemoteAbsence(absent, listedSince: date.addingTimeInterval(3))
        XCTAssertEqual(effects.rechecked.count, 3, "the latest absence must be checked")
        let counted = await coordinator.currentSnapshot()
        XCTAssertEqual(counted.counts.rechecksStillInProton, 1)
        XCTAssertEqual(counted.counts.rechecksNotDone, 1)
        XCTAssertEqual(counted.counts.rechecksReopened, 1)
    }

    /// A second complete listing does not start a second recheck of a photo while the first one runs: the two could run
    /// into each other, and the one that loses could give the manifest back the link that the other one forgot.
    func testASecondListingDoesNotRecheckAPhotoWhoseRecheckRuns() async throws {
        enqueue("proven", state: .alreadyBackedUp)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("proven"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "proven"),
                    kind: .deduplicated, createdAt: date)),
            .recorded)
        await coordinator.start()
        await waitForSnapshot("the proven photo shows") { $0.tiles.first?.isSettled == true }
        let absent: Set = [handoffIdentity("proven")]
        let gate = LookupGate()
        effects.recheckGate = gate
        effects.recheckOutcome = .notDone

        let running: PendingBackupCoordinator = coordinator
        let firstListing = date.addingTimeInterval(1)
        let first = Task { await running.noteRemoteAbsence(absent, listedSince: firstListing) }
        await gate.entered()
        await coordinator.noteRemoteAbsence(absent, listedSince: date.addingTimeInterval(2))
        XCTAssertEqual(effects.rechecked.count, 1, "the running recheck owns the photo")
        gate.open()
        await first.value

        await coordinator.noteRemoteAbsence(absent, listedSince: date.addingTimeInterval(2))
        XCTAssertEqual(effects.rechecked.count, 2, "once the recheck ended, the next listing asks again")
    }

    /// Watched folders are not checked again: their files have no catalog revision to reopen.
    func testAWatchedFolderFileIsNotCheckedAgain() async throws {
        await coordinator.close()
        coordinator = makeCoordinator(sourceKind: .fileURL)
        let file = UploadSourceIdentity(kind: .fileURL, identifier: "watched", resource: .primary)
        let fileKey = PendingSourceKey(file)
        metadata.set(
            fileKey, PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "w.heic"))
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: file, revision: revision, originalFilename: "w.heic", state: .completed, updatedAt: date)))
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: fileKey, revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "watched"),
                    kind: .uploaded, createdAt: date)),
            .recorded)
        await coordinator.start()
        await waitForSnapshot("the watched file shows") { $0.tiles.first?.isSettled == true }

        let absent = PendingHandoffIdentity(
            key: fileKey, revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "watched"))
        await coordinator.noteRemoteAbsence([absent], listedSince: date.addingTimeInterval(1))
        XCTAssertTrue(effects.rechecked.isEmpty)
    }

    func testSettledRowKeepsItsTileBeforeTheHandoffEventArrives() async throws {
        enqueue("done", state: .uploading)
        await coordinator.start()
        await waitForSnapshot("uploading") { $0.tiles.count == 1 }
        // The runner writes the handoff first; its event travels on another stream than the queue change.
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-done")
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(key: key("done"), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .recorded)
        setState("done", .completed)

        let settled = await waitForSnapshot("the tile keeps its place") { $0.tiles.first?.isSettled == true }
        XCTAssertEqual(tileIDs(settled), ["done"], "a settled row must never hide its tile for a moment")
        XCTAssertEqual(settled.tiles.first?.handoff, remote)
    }

    func testPhotoDeletedInApplePhotosLeavesTheGrid() async throws {
        enqueue("gone", state: .queuedForUpload)
        enqueue("kept", state: .queuedForUpload)
        await coordinator.start()
        await waitForSnapshot("both show") { $0.tiles.count == 2 }

        // The catalog still lists the photo: no pass ran since the deletion, for example while backup is paused.
        await coordinator.noteSourcesMissing([
            PhotoUID(localPending: .photoLibrary, identifier: "gone"), PhotoUID(volumeID: "vol", nodeID: "remote"),
        ])
        let snapshot = await waitForSnapshot("the deleted photo leaves") { $0.tiles.count == 1 }
        XCTAssertEqual(tileIDs(snapshot), ["kept"])
        XCTAssertEqual(snapshot.counts.inaccessibleSources, 1)
    }

    /// An upload whose newer revision was listed and acknowledged never returns after a restart, although its own
    /// handoff was never acknowledged.
    func testAnOlderHandoffWhoseNewerRevisionWasListedStaysHiddenAfterARestart() async throws {
        let older = revision
        let newer = UploadBackupRevision(rawValue: revision.rawValue + 1)
        enqueue("p", state: .completed)
        enqueue("marker", state: .queuedForUpload, captureOffset: 1)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("p"), revision: older, remote: PhotoUID(volumeID: "vol", nodeID: "older"),
                    kind: .uploaded, createdAt: date)),
            .recorded)
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("p"), revision: newer, originalFilename: "p.heic", state: .completed,
                    updatedAt: date)))
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("p"), revision: newer, remote: PhotoUID(volumeID: "vol", nodeID: "newer"),
                    kind: .uploaded, createdAt: date.addingTimeInterval(1))),
            .recorded)
        XCTAssertTrue(store.acknowledgeHandoffs([(key("p"), newer)]))

        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ["marker"], "the older upload must not show beside the listed photo")
    }

    /// A remote proof records its handoff before the queue row, and the catalog row comes last. A handoff read before
    /// both rows must not hide the photo for good: the tile shows once its rows arrived.
    func testAProofHandoffReadBeforeItsRowsShowsOnceTheRowsArrive() async throws {
        await coordinator.start()
        metadata.set(
            key("marker"),
            PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "marker.heic"))
        recorder.recordHandoff(
            source: source("proven"), revision: revision, remote: PhotoUID(volumeID: "", nodeID: "proven"),
            kind: .deduplicated)
        // The events arrive in order, so the marker's tile shows after the proven photo's handoff was read.
        recorder.recordHandoff(
            source: source("marker"), revision: revision, remote: PhotoUID(volumeID: "", nodeID: "marker"),
            kind: .deduplicated)
        try await awaitSnapshot("the handoffs were read") {
            $0.tiles.map(\.key.identifier) == ["marker"]
        }

        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("proven"), revision: revision, originalFilename: "proven.heic",
                    state: .alreadyBackedUp, updatedAt: date)))
        metadata.set(
            key("proven"),
            PendingPresentationMetadata(
                captureTime: date.addingTimeInterval(1), mediaType: "image/heic", displayName: "proven.heic"))
        await coordinator.noteLibraryChanged()
        try await awaitSnapshot("the proven photo shows") {
            Set($0.tiles.map(\.key.identifier)) == ["marker", "proven"]
        }
    }

    /// A change of metadata only (a favorite, an album) gives a new revision that the local check settles at once. It
    /// takes over the handoff of the earlier upload, so the photo still shows after a relaunch until its Proton photo is
    /// listed. Several such photos of one queue batch each take over their own handoff. A photo whose Proton photo was
    /// listed already gets no new handoff and no tile.
    func testARevisionThatTheLocalCheckSettlesStaysVisibleAfterARestart() async throws {
        let older = revision
        let newer = UploadBackupRevision(rawValue: revision.rawValue + 1)
        let edit = UploadBackupEditRevision.revision(UploadBackupRevision(rawValue: 1))
        let preflight = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        let snapshot = { (id: String, revision: UploadBackupRevision) in
            UploadBackupAssetSnapshot(
                source: self.source(id), revision: revision, editRevision: edit, resourceCount: 1,
                externalIdentity: nil)
        }
        for id in ["favorited", "starred", "listed"] {
            enqueue(id, state: .completed)
            try await preflight.markBackedUpBatch([snapshot(id, older)])
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: older, remote: PhotoUID(volumeID: "vol", nodeID: id), kind: .uploaded,
                        createdAt: date)),
                .recorded)
        }
        XCTAssertTrue(store.acknowledgeHandoffs([(key("listed"), older)]))
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: queue, events: recorder)
        let result = try await engine.enqueueBatch(
            ["favorited", "starred", "listed"].map {
                UploadBackupAssetCandidate(snapshot: snapshot($0, newer), originalFilename: "\($0).heic", byteCount: 1)
            })
        XCTAssertEqual(result.alreadyBackedUp, 3)
        guard case .readable(let takenOver?) = store.handoffRead(for: key("favorited"), revision: newer) else {
            return XCTFail("the local settle must take over the earlier handoff")
        }
        XCTAssertEqual(takenOver.kind, .uploaded)

        // A relaunch builds a new coordinator over the same stores.
        await coordinator.close()
        coordinator = makeCoordinator()
        await coordinator.start()
        let shown = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(tileIDs(shown)), ["favorited", "starred"])
        for tile in shown.tiles {
            XCTAssertEqual(tile.handoff, PhotoUID(volumeID: "vol", nodeID: tile.key.identifier))
            XCTAssertEqual(tile.revision, newer)
        }

        // A taken-over handoff supplies no authority to move its cloud photo.
        await coordinator.exclude([key("favorited").localUID])
        XCTAssertNil(try XCTUnwrap(store.sourceState(for: key("favorited"))).remote)
    }

    /// Once the Proton photo of a taken-over handoff is listed, the earlier handoff of that photo is done too. A relaunch
    /// then counts no open handoff and no settled row without one for a photo that shows correctly.
    func testAListedTakeoverLeavesNoOpenHandoffAfterARestart() async throws {
        try await assertListedTakeoverLeavesNoOpenHandoff(interrupted: false)
    }

    func testMetadataTakeoverSurvivesAnInterruptedQueueWrite() async throws {
        try await assertListedTakeoverLeavesNoOpenHandoff(interrupted: true)
    }

    private func assertListedTakeoverLeavesNoOpenHandoff(interrupted: Bool) async throws {
        let older = revision
        let newer = UploadBackupRevision(rawValue: revision.rawValue + 1)
        let preflight = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        let snapshot = { (revision: UploadBackupRevision) in
            UploadBackupAssetSnapshot(
                source: self.source("favorited"), revision: revision,
                editRevision: .revision(UploadBackupRevision(rawValue: 1)), resourceCount: 1, externalIdentity: nil)
        }
        enqueue("favorited", state: .completed)
        try await preflight.markBackedUpBatch([snapshot(older)])
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("favorited"), revision: older, remote: PhotoUID(volumeID: "vol", nodeID: "favorited"),
                    kind: .uploaded, createdAt: date)),
            .recorded)
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: queue, events: recorder)
        _ = try await engine.enqueueBatch(
            [UploadBackupAssetCandidate(snapshot: snapshot(newer), originalFilename: "favorited.heic", byteCount: 1)])
        if interrupted {
            XCTAssertTrue(queue.remove(source: source("favorited"), revision: newer))
        }
        let newest = UploadBackupRevision(rawValue: revision.rawValue + 2)
        _ = try await engine.enqueueBatch(
            [UploadBackupAssetCandidate(snapshot: snapshot(newest), originalFilename: "favorited.heic", byteCount: 1)])
        await coordinator.close()
        coordinator = makeCoordinator()
        await coordinator.start()
        let shown = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(shown), ["favorited"])
        XCTAssertEqual(shown.tiles.first?.revision, newest)

        await noteListedSources([key("favorited")])
        await coordinator.close()
        coordinator = makeCoordinator()
        await coordinator.start()

        let counts = await coordinator.currentSnapshot().counts
        XCTAssertEqual(counts.unacknowledgedHandoffs, 0)
        XCTAssertEqual(counts.settledWithoutHandoff, 0)
    }

    /// The backup checks Proton for a photo before it queues the row. A photo that the person excluded meanwhile gets no
    /// handoff and no row from that check, so no check moves its Proton photo to the trash. A change of metadata only that
    /// the local check settles takes no handoff over either.
    func testAPhotoExcludedWhileTheBackupChecksProtonGetsNoHandoffFromThatCheck() async throws {
        let older = revision
        let newer = UploadBackupRevision(rawValue: revision.rawValue + 1)
        let preflight = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        let identity = UploadBackupExternalIdentity(
            identifier: "cloud-proven", modificationDate: Date(timeIntervalSinceReferenceDate: 50))
        let proof = UploadRemoteAssetIndexRecord(
            externalIdentity: identity, resourceCount: 1, remoteLinkIDs: ["main-link"], hashKeyEpoch: "epoch")
        let snapshot = { (id: String, revision: UploadBackupRevision, identity: UploadBackupExternalIdentity?) in
            UploadBackupAssetSnapshot(
                source: self.source(id), revision: revision,
                editRevision: .revision(UploadBackupRevision(rawValue: 1)), resourceCount: 1, externalIdentity: identity
            )
        }
        enqueue("favorited", state: .completed)
        try await preflight.markBackedUpBatch([snapshot("favorited", older, nil)])
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("favorited"), revision: older, remote: PhotoUID(volumeID: "vol", nodeID: "favorited"),
                    kind: .uploaded, createdAt: date)),
            .recorded)
        // The engine read its exclusions before the person excluded both photos.
        XCTAssertNotNil(
            store.exclude(
                ["proven", "favorited"].map { PendingExclusionRequest(key: key($0), presentation: nil) },
                at: date))
        let engine = UploadBackupSyncEngine(
            preflight: preflight, queue: queue,
            remoteProofResolver: UploadBackupSyncQueueTests.RemoteProofResolver(proofs: [identity: proof]),
            events: recorder)

        _ = try await engine.enqueueBatch([
            UploadBackupAssetCandidate(
                snapshot: snapshot("proven", revision, identity), originalFilename: "proven.heic", byteCount: 1),
            UploadBackupAssetCandidate(
                snapshot: snapshot("favorited", newer, nil), originalFilename: "favorited.heic", byteCount: 1),
        ])

        XCTAssertNil(store.latestHandoffs(for: [key("proven")])[key("proven")])
        XCTAssertEqual(store.handoffRead(for: key("favorited"), revision: newer), .readable(nil))
        let states = store.sourceStatesRead().states.filter { [key("proven"), key("favorited")].contains($0.key) }
        XCTAssertEqual(states.count, 2)
        XCTAssertFalse(states.contains(where: \.needsRemoteTrash), "the check never moves a photo to the trash")
        XCTAssertNil(try queue.entry(for: source("proven"), revision: revision))
    }

    /// A photo deleted in Apple Photos while its checkmark lingers is no longer counted as hidden once its Proton photo
    /// retires the tile: nothing of the source is left.
    func testARetiredPhotoThatWasDeletedMeanwhileIsNoLongerCountedAsHidden() async throws {
        let linger = OpenGate()
        await coordinator.close()
        coordinator = makeCoordinator(sleep: { _ in await linger.wait() })
        for (id, offset) in [("gone", 0.0), ("kept", 1.0)] {
            metadata.set(
                key(id),
                PendingPresentationMetadata(
                    captureTime: date.addingTimeInterval(offset), mediaType: "image/heic", displayName: "\(id).heic"))
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: id),
                        kind: .uploaded, createdAt: date)),
                .recorded)
        }
        await coordinator.start()
        try await awaitSnapshot("both handoffs show") { $0.tiles.count == 2 }
        await noteListedSources([key("gone"), key("kept")])
        await coordinator.noteSourcesMissing([PhotoUID(localPending: .photoLibrary, identifier: "gone")])
        try await awaitSnapshot("the deleted photo is hidden") { $0.counts.inaccessibleSources == 1 }

        linger.open()

        let retired = try await awaitSnapshot("both tiles retired") { $0.tiles.isEmpty }
        XCTAssertEqual(retired.counts.inaccessibleSources, 0)
    }

    /// A catalog page or a library change that comes while the coordinator reads the catalog for a new queue row comes
    /// too early for that row. The row is read once more at once instead of waiting for the next page or library change.
    func testASignalDuringTheReadOfANewRowShowsItsPhoto() async throws {
        enqueue("excluded", state: .queuedForUpload, captureOffset: 2)
        await coordinator.start()
        let excludedNow = await coordinator.exclude([PhotoUID(localPending: .photoLibrary, identifier: "excluded")])
        XCTAssertTrue(excludedNow)
        let coordinator = self.coordinator!
        let metadata = self.metadata!
        let excluded = key("excluded")
        for (index, signal) in ["a catalog page", "a library change"].enumerated() {
            let late = key("late-\(index)")
            let marker = key("marker-\(index)")
            let excludedReads = metadata.reads(of: excluded)
            let libraryChecked = OpenGate()
            let row = PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "late.heic")
            metadata.fetchGate = {
                // The library change reads the excluded list after it took the sources to read again.
                if metadata.reads(of: excluded) > excludedReads { return libraryChecked.open() }
                guard metadata.reads(of: late) == 1 else { return }
                // The sync writes the catalog row and signals while the first read is on its way back.
                metadata.set(late, row)
                if index == 0 {
                    await coordinator.noteCatalogPageWritten()
                } else {
                    await coordinator.noteLibraryChanged()
                    await libraryChecked.wait()
                }
            }
            // The marker has its catalog row already; it shows with the same queue write.
            metadata.set(
                marker,
                PendingPresentationMetadata(
                    captureTime: date.addingTimeInterval(1), mediaType: "image/heic", displayName: "marker.heic"))
            XCTAssertTrue(
                queue.upsertBatch(
                    [late, marker].map {
                        UploadBackupSyncQueueEntry(
                            source: source($0.identifier), revision: revision,
                            originalFilename: "\($0.identifier).heic", state: .queuedForUpload, updatedAt: date)
                    }))

            // A row that waits for the next signal counts as a source without metadata; an overtaken read does not wait.
            let first = try await awaitSnapshot(signal) { $0.tiles.contains { $0.key == marker } }
            guard first.counts.sourcesWithoutMetadata == 0 else {
                XCTFail("the row waits for the next signal after \(signal)")
                continue
            }
            let shown = try await awaitSnapshot(signal) { $0.tiles.contains { $0.key == late } }
            XCTAssertEqual(shown.counts.sourcesWithoutMetadata, 0, signal)
        }
    }

    /// A handoff is taken over only when the source has exactly one settled row of another revision, and the handoff
    /// belongs to that row. An older unacknowledged handoff can outlive a newer acknowledged one and name a photo that
    /// an edit moved to the Proton trash; with two settled rows the revision values cannot tell which is newer; a
    /// revision that the check did not settle takes over nothing either, nor does a handoff whose row is not settled.
    func testAHandoffIsTakenOverOnlyFromTheOneSettledRowOfAnotherRevision() async throws {
        let first = revision
        let second = UploadBackupRevision(rawValue: revision.rawValue + 1)
        let third = UploadBackupRevision(rawValue: revision.rawValue + 2)
        let preflight = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        let snapshot = { (id: String, revision: UploadBackupRevision, edit: Int64) in
            UploadBackupAssetSnapshot(
                source: self.source(id), revision: revision,
                editRevision: .revision(UploadBackupRevision(rawValue: edit)), resourceCount: 1, externalIdentity: nil)
        }
        // "trashed": its first upload was replaced by an edit whose acknowledged handoff the store deleted later.
        enqueue("trashed", state: .completed)
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("trashed"), revision: second, originalFilename: "trashed.heic", state: .completed,
                    updatedAt: date)))
        try await preflight.markBackedUpBatch([snapshot("trashed", second, 2)])
        // "edited": its newest settled revision is the first one, but the new revision changed the content.
        enqueue("edited", state: .completed)
        try await preflight.markBackedUpBatch([snapshot("edited", first, 1)])
        // "burst": two settled rows, and the stale handoff belongs to the one whose hashed value sorts higher.
        let lowerSecond = UploadBackupRevision(rawValue: revision.rawValue - 1)
        enqueue("burst", state: .completed)
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("burst"), revision: lowerSecond, originalFilename: "burst.heic", state: .completed,
                    updatedAt: date)))
        try await preflight.markBackedUpBatch([snapshot("burst", lowerSecond, 2)])
        // "rescanned": a full scan meets its settled revision again; that revision keeps its own handoff.
        enqueue("rescanned", state: .completed)
        try await preflight.markBackedUpBatch([snapshot("rescanned", first, 1)])
        // "requeued": the row of its upload went back to the queue, so no settled row holds the handoff.
        enqueue("requeued", state: .queuedForUpload)
        try await preflight.markBackedUpBatch([snapshot("requeued", first, 1)])
        for id in ["trashed", "edited", "burst", "rescanned", "requeued"] {
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: first, remote: PhotoUID(volumeID: "vol", nodeID: id), kind: .uploaded,
                        createdAt: date)),
                .recorded)
        }
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: queue, events: recorder)
        _ = try await engine.enqueueBatch(
            [("trashed", Int64(2)), ("edited", Int64(3)), ("burst", Int64(2)), ("requeued", Int64(1))].map {
                UploadBackupAssetCandidate(
                    snapshot: snapshot($0.0, third, $0.1), originalFilename: "\($0.0).heic", byteCount: 1)
            } + [
                UploadBackupAssetCandidate(
                    snapshot: snapshot("rescanned", first, 1), originalFilename: "rescanned.heic", byteCount: 1)
            ])

        for id in ["trashed", "edited", "burst", "requeued"] {
            guard case .readable(nil) = store.handoffRead(for: key(id), revision: third) else {
                return XCTFail("\(id) must take over no handoff")
            }
        }
        guard case .readable(let rescanned?) = store.handoffRead(for: key("rescanned"), revision: first) else {
            return XCTFail("the rescanned revision keeps its handoff")
        }
        XCTAssertEqual(rescanned.kind, .uploaded, "a rescan does not record the handoff of its own revision again")
        await coordinator.close()
        coordinator = makeCoordinator()
        await coordinator.start()
        let shown = await coordinator.currentSnapshot()
        XCTAssertFalse(tileIDs(shown).contains("trashed"), "no tile beside the edited Proton photo")
    }

    func testPresenceMatchesTheAccountVolumeAliasWithoutAcknowledgingAnotherVolume() async throws {
        let source = source("alias")
        let key = PendingSourceKey(source)
        let current = revision
        let older = UploadBackupRevision(rawValue: revision.rawValue - 1)
        let foreign = UploadBackupRevision(rawValue: revision.rawValue - 2)
        enqueue("alias", state: .completed)
        for (revision, volume) in [(foreign, "foreign-volume"), (older, "photos-volume"), (current, "")] {
            XCTAssertEqual(
                store.recordHandoff(
                    .init(
                        key: key, revision: revision, remote: .init(volumeID: volume, nodeID: "shared-link"),
                        kind: .uploaded,
                        createdAt: date)), .recorded)
        }
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        let tile = try XCTUnwrap(snapshot.tiles.first { $0.key == key })
        let listed = try XCTUnwrap(PendingHandoffIdentity(tile))

        await coordinator.noteRemotePresence([listed])

        XCTAssertEqual(store.unacknowledgedHandoffs().map(\.revision), [foreign])
    }

    func testRescanDoesNotInheritAnOlderLinkAfterTheSettledEditWasListed() async throws {
        let source = source("edited")
        let revisions = (0...2).map { UploadBackupRevision(rawValue: revision.rawValue + Int64($0)) }
        let destination = revisions[2]
        for (index, revision) in revisions.enumerated() {
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: source, revision: revision, originalFilename: "edit.heic", state: .completed,
                        updatedAt: date)))
            if index < 2 {
                XCTAssertEqual(
                    store.recordHandoff(
                        .init(
                            key: PendingSourceKey(source), revision: revision,
                            remote: .init(volumeID: "vol", nodeID: "old"),
                            kind: .uploaded, createdAt: date)), .recorded)
            }
        }
        let snapshot = UploadBackupAssetSnapshot(
            source: source, revision: destination, editRevision: .revision(destination), resourceCount: 1,
            externalIdentity: nil)
        let preflight = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        try await preflight.markBackedUpBatch([snapshot])
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: queue, events: recorder)

        _ = try await engine.enqueue(.init(snapshot: snapshot, originalFilename: "edit.heic"))

        XCTAssertNil(store.handoffRead(for: PendingSourceKey(source), revision: destination).handoff)
    }

    func testUnreadableHandoffForASettledPhotoDoesNotBlockAnotherPhoto() async throws {
        let settled = UploadBackupAssetSnapshot(
            source: source("settled"), revision: revision, editRevision: .revision(revision), resourceCount: 1,
            externalIdentity: nil)
        let fresh = UploadBackupAssetSnapshot(
            source: source("fresh"), revision: revision, editRevision: .revision(revision), resourceCount: 1,
            externalIdentity: nil)
        let preflight = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        try await preflight.markBackedUpBatch([settled])
        let connection = try storeConnection(try XCTUnwrap(store))
        connection.withLock {
            XCTAssertEqual(
                sqlite3_exec(
                    connection.database,
                    "INSERT INTO handoff VALUES('photoLibraryAsset','settled',1,'vol','link','futureKind',0,0);",
                    nil, nil, nil), SQLITE_OK)
        }
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: queue, events: recorder)

        _ = try await engine.enqueueBatch([settled, fresh].map { .init(snapshot: $0, originalFilename: "photo.heic") })

        XCTAssertEqual(try queue.entry(for: fresh.source, revision: revision)?.state, .discovered)
        XCTAssertNil(store.handoffRead(for: PendingSourceKey(settled.source), revision: revision).handoff)
    }

    func testHandoffInheritanceRejectsADifferentOrAcknowledgedPredecessor() throws {
        let sourceKey = key("edited")
        let remote = PhotoUID(volumeID: "vol", nodeID: "current")
        let next = UploadBackupRevision(rawValue: revision.rawValue + 1)
        let prior = PendingHandoff(
            key: sourceKey, revision: revision, remote: remote, kind: .deduplicated, createdAt: date)
        let inherited = PendingHandoff(
            key: sourceKey, revision: next, remote: remote, kind: .deduplicated, createdAt: date)
        let required = [sourceKey: Set([revision])]

        let different = PendingHandoff(
            key: sourceKey, revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "earlier"),
            kind: .deduplicated, createdAt: date)
        XCTAssertEqual(store.recordHandoff(different), .recorded)
        XCTAssertNil(store.recordVerifiedFoundHandoffs([inherited], inheriting: required).first ?? nil)

        XCTAssertEqual(store.recordHandoff(prior), .recorded)
        let listed = PendingHandoffIdentity(key: sourceKey, revision: revision, remote: remote)
        XCTAssertEqual(store.acknowledgeListedHandoffs([listed]), [listed])
        XCTAssertNil(store.recordVerifiedFoundHandoffs([inherited], inheriting: required).first ?? nil)
        XCTAssertEqual(store.handoffRead(for: sourceKey, revision: next), .readable(nil))
    }

    /// Accepted limit: a queue write that fails after a remote proof recorded its handoff leaves that handoff without
    /// a row. After a relaunch the photo shows again when the next pass writes its row.
    func testAPhotoWhoseQueueWriteFailedShowsAgainWhenTheNextPassWritesItsRow() async throws {
        enqueue("p", state: .completed)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("p"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "p"), kind: .uploaded,
                    createdAt: date)),
            .recorded)
        let identity = UploadBackupExternalIdentity(
            identifier: "cloud-p", modificationDate: Date(timeIntervalSinceReferenceDate: 50))
        let proof = UploadRemoteAssetIndexRecord(
            externalIdentity: identity, resourceCount: 1, remoteLinkIDs: ["proven-link"], hashKeyEpoch: "epoch")
        let engine = UploadBackupSyncEngine(
            preflight: UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false)), queue: queue,
            remoteProofResolver: UploadBackupSyncQueueTests.RemoteProofResolver(proofs: [identity: proof]),
            events: recorder)
        let newer = UploadBackupAssetSnapshot(
            source: source("p"), revision: UploadBackupRevision(rawValue: revision.rawValue + 1),
            editRevision: .unavailable, resourceCount: 1, externalIdentity: identity)
        let connection = try storeConnection(try XCTUnwrap(queue))
        let denial = connection.withLock {
            SQLiteAuthorization(onLockedConnection: connection) { action, table, _ in
                (action == SQLITE_INSERT || action == SQLITE_UPDATE) && table == "backup_sync_queue"
                    ? SQLITE_DENY : SQLITE_OK
            }
        }
        do {
            _ = try await engine.enqueueBatch([
                UploadBackupAssetCandidate(snapshot: newer, originalFilename: "p.heic", byteCount: 1)
            ])
            XCTFail("the queue write must fail")
        } catch {}
        connection.withLock { SQLiteAuthorization.remove(denial, fromLockedConnection: connection) }

        // A relaunch opens the stores again.
        await coordinator.close()
        queue.close()
        queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(UploadBackupSyncQueueManifestStore.databaseFileName)))
        coordinator = makeCoordinator()
        await coordinator.start()
        let hidden = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(hidden), [], "revision values do not tell that the handoff without a row is newer")

        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("p"), revision: newer.revision, originalFilename: "p.heic", state: .alreadyBackedUp,
                    updatedAt: date)))
        let shown = try await awaitSnapshot("the next pass wrote the row") { !$0.tiles.isEmpty }
        XCTAssertEqual(shown.tiles.first?.handoff, PhotoUID(volumeID: "", nodeID: "proven-link"))
    }

    /// Revision values do not order the revisions of a photo (a burst main has a hashed revision): after a relaunch an
    /// older upload never shows beside the newer one, whether the newer revision's value sorts lower or higher.
    func testAnOlderUploadDoesNotReturnAfterARestartInEitherRevisionOrder() async throws {
        for (id, step) in [("lower", Int64(-1)), ("higher", Int64(1))] {
            let newer = UploadBackupRevision(rawValue: revision.rawValue + step)
            metadata.set(
                key(id), PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: id))
            XCTAssertTrue(
                queue.upsert(
                    UploadBackupSyncQueueEntry(
                        source: source(id), revision: newer, originalFilename: "\(id).heic", state: .completed,
                        updatedAt: date)))
            for (revision, node, offset) in [(revision, "older", 0.0), (newer, "newer", 1.0)] {
                XCTAssertEqual(
                    store.recordHandoff(
                        PendingHandoff(
                            key: key(id), revision: revision,
                            remote: PhotoUID(volumeID: "vol", nodeID: "\(id)-\(node)"), kind: .uploaded,
                            createdAt: date.addingTimeInterval(offset))),
                    .recorded)
            }
            XCTAssertTrue(store.acknowledgeHandoffs([(key(id), newer)]))
        }
        enqueue("marker", state: .queuedForUpload, captureOffset: 1)

        await coordinator.start()
        let shown = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(shown), ["marker"])
    }

    func testAnUnknownRowReadLeavesHandoffTakeoverForRetry() async throws {
        let older = revision
        let edit = UploadBackupEditRevision.revision(UploadBackupRevision(rawValue: 1))
        let preflight = UploadBackupPreflightIndex(store: MemoryBackupStateStore(removesRecords: false))
        let snapshot = { (revision: UploadBackupRevision) in
            UploadBackupAssetSnapshot(
                source: self.source("p"), revision: revision, editRevision: edit, resourceCount: 1,
                externalIdentity: nil)
        }
        enqueue("p", state: .completed)
        try await preflight.markBackedUpBatch([snapshot(older)])
        recorder.recordHandoff(
            source: source("p"), revision: older, remote: PhotoUID(volumeID: "vol", nodeID: "p"), kind: .uploaded)
        // The spy forwards every queue call except the row read, which answers unknown.
        let unknownRows = SpyQueueStore(inner: try XCTUnwrap(queue), log: BackupEventLog())
        unknownRows.unknownSourceRows = true
        let engine = UploadBackupSyncEngine(preflight: preflight, queue: unknownRows, events: recorder)
        let newer = UploadBackupRevision(rawValue: revision.rawValue + 1)

        let candidate = UploadBackupAssetCandidate(snapshot: snapshot(newer), originalFilename: "p.heic", byteCount: 1)
        do {
            _ = try await engine.enqueueBatch([candidate])
            XCTFail("The catalog must retry when the queue cannot prove the handoff's history")
        } catch is SQLiteStoreUnknownReadError {}

        XCTAssertNil(try queue.entry(for: source("p"), revision: newer))
        XCTAssertEqual(store.handoffRead(for: key("p"), revision: newer), .readable(nil))
        unknownRows.unknownSourceRows = false

        let unreadable = try SQLiteReadInterrupt(
            in: try XCTUnwrap(store), matching: "FROM handoff WHERE source_kind=? AND source_id=? AND revision_us=?")
        do {
            _ = try await engine.enqueueBatch([candidate])
            XCTFail("An unreadable predecessor must leave the catalog batch runnable")
        } catch {
            XCTAssertEqual(error as? UploadError, .internalFailure(.pendingHandoffNotSaved))
        }
        unreadable.stop()
        XCTAssertTrue(unreadable.fired)
        XCTAssertNil(try queue.entry(for: source("p"), revision: newer))

        let connection = try storeConnection(try XCTUnwrap(store))
        XCTAssertEqual(
            connection.withLock {
                sqlite3_exec(
                    connection.database,
                    """
                    CREATE TRIGGER refuse_takeover BEFORE INSERT ON handoff BEGIN
                        SELECT RAISE(ABORT, 'takeover is unavailable');
                    END;
                    """, nil, nil, nil)
            }, SQLITE_OK)
        do {
            _ = try await engine.enqueueBatch([candidate])
            XCTFail("A failed handoff write must leave the catalog batch runnable")
        } catch {
            XCTAssertEqual(error as? UploadError, .internalFailure(.pendingHandoffNotSaved))
        }
        XCTAssertNil(try queue.entry(for: source("p"), revision: newer))
        XCTAssertEqual(store.handoffRead(for: key("p"), revision: newer), .readable(nil))
        XCTAssertEqual(
            connection.withLock {
                sqlite3_exec(connection.database, "DROP TRIGGER refuse_takeover;", nil, nil, nil)
            }, SQLITE_OK)

        let result = try await engine.enqueueBatch([candidate])
        XCTAssertEqual(result.alreadyBackedUp, 1)
        XCTAssertEqual(store.handoffRead(for: key("p"), revision: newer).handoff?.remote.nodeID, "p")
    }

    /// A queue row whose catalog row is missing leaves the catalog re-read when it settles without a handoff: it can no
    /// longer show.
    func testARowThatSettlesWithoutAHandoffLeavesTheCatalogReread() async throws {
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("late"), revision: revision, originalFilename: "late.heic",
                    state: .queuedForUpload, updatedAt: date)))
        enqueue("marker", state: .queuedForUpload, captureOffset: 1)
        await coordinator.start()
        let started = await coordinator.currentSnapshot()
        XCTAssertEqual(started.counts.sourcesWithoutMetadata, 1)

        setState("late", .alreadyBackedUp)
        // The marker's new badge makes the coordinator publish after the settle.
        setState("marker", .failedPermanent)
        try await awaitSnapshot("the settled row leaves the re-read") {
            $0.counts.sourcesWithoutMetadata == 0
        }
    }

    /// A queue row whose catalog row is missing leaves the catalog re-read when the person excludes the photo.
    func testAnExcludedPhotoLeavesTheCatalogReread() async throws {
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("late"), revision: revision, originalFilename: "late.heic",
                    state: .queuedForUpload, updatedAt: date)))
        await coordinator.start()
        let started = await coordinator.currentSnapshot()
        XCTAssertEqual(started.counts.sourcesWithoutMetadata, 1)

        let excluded = await coordinator.exclude([PhotoUID(localPending: .photoLibrary, identifier: "late")])
        XCTAssertTrue(excluded)
        try await awaitSnapshot("the excluded photo leaves the re-read") {
            $0.counts.sourcesWithoutMetadata == 0
        }
    }

    /// A page of the full scan reads again only the queue rows whose catalog row was missing; the excluded list waits
    /// for the library change at the end of the pass.
    func testACatalogPageReadsOnlyTheMissingCatalogRows() async throws {
        enqueue("excluded", state: .queuedForUpload, captureOffset: 1)
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("late"), revision: revision, originalFilename: "late.heic",
                    state: .queuedForUpload, updatedAt: date)))
        await coordinator.start()
        let excluded = await coordinator.exclude([PhotoUID(localPending: .photoLibrary, identifier: "excluded")])
        XCTAssertTrue(excluded)
        let excludedReads = metadata.reads(of: key("excluded"))

        metadata.set(
            key("late"),
            PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "late.heic"))
        await coordinator.noteCatalogPageWritten()
        try await awaitSnapshot("the late photo shows") { $0.tiles.map(\.key.identifier) == ["late"] }
        XCTAssertEqual(metadata.reads(of: key("excluded")), excludedReads, "the excluded list is not read per page")
    }

    /// Only a handoff is left of a photo that the catalog no longer lists: it is not read again at every library
    /// change. A queue row without its catalog row is.
    func testAHandoffWithoutARowWhosePhotoLeftTheCatalogIsNotReadAgain() async throws {
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("gone"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "gone"),
                    kind: .uploaded, createdAt: date)),
            .recorded)
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("late"), revision: revision, originalFilename: "late.heic",
                    state: .queuedForUpload, updatedAt: date)))
        await coordinator.start()
        let readsBefore = metadata.reads(of: key("gone"))
        XCTAssertGreaterThan(readsBefore, 0)

        metadata.set(
            key("late"),
            PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "late.heic"))
        await coordinator.noteLibraryChanged()
        let snapshot = try await awaitSnapshot("the late photo shows") {
            $0.tiles.map(\.key.identifier) == ["late"]
        }

        XCTAssertEqual(metadata.reads(of: key("gone")), readsBefore)
        XCTAssertEqual(snapshot.counts.inaccessibleSources, 1)
    }

    /// An unchecked row whose catalog row has not come yet is a photo of the running scan: it counts toward the
    /// admission limit, so a large scan cannot slip past the limit before the catalog lists its photos.
    func testAnUncheckedRowWithoutACatalogRowCountsTowardTheAdmissionLimit() async throws {
        await coordinator.close()
        coordinator = makeCoordinator(uncheckedAdmissionLimit: 1)
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("late"), revision: revision, originalFilename: "late.heic", state: .discovered,
                    updatedAt: date)))
        await coordinator.start()
        let started = await coordinator.currentSnapshot()
        XCTAssertEqual(started.counts.sourcesWithoutMetadata, 1, "the admitted photo was read and is not listed yet")

        metadata.set(
            key("listed"),
            PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "listed.heic"))
        metadata.set(
            key("marker"),
            PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "marker.heic"))
        XCTAssertTrue(
            queue.upsertBatch(
                [("listed", UploadBackupSyncQueueState.discovered), ("marker", .queuedForUpload)].map {
                    UploadBackupSyncQueueEntry(
                        source: source($0.0), revision: revision, originalFilename: "\($0.0).heic", state: $0.1,
                        updatedAt: date)
                }))
        let held = try await awaitSnapshot("the queue change arrived") {
            $0.tiles.map(\.key.identifier) == ["marker"]
        }
        XCTAssertEqual(tileIDs(held), ["marker"], "two unchecked photos are above the limit of one")

        setState("late", .queuedForUpload)
        try await awaitSnapshot("one unchecked photo is within the limit") {
            Set($0.tiles.map(\.key.identifier)) == ["listed", "marker"]
        }
    }

    /// A row without its catalog row leaves the support count when the queue removes the row.
    func testARemovedRowLeavesTheSourcesWithoutMetadata() async throws {
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("late"), revision: revision, originalFilename: "late.heic",
                    state: .queuedForUpload, updatedAt: date)))
        enqueue("marker", state: .queuedForUpload, captureOffset: 1)
        await coordinator.start()
        let started = await coordinator.currentSnapshot()
        XCTAssertEqual(started.counts.sourcesWithoutMetadata, 1)

        XCTAssertEqual(queue.removeSources(kind: .photoLibraryAsset, identifiers: ["late"]), 1)
        // The marker's new badge makes the coordinator publish after the removal.
        setState("marker", .failedPermanent)
        try await awaitSnapshot("the queue change arrived") { $0.counts.sourcesWithoutMetadata == 0 }
    }

    /// The catalog sync writes the queue row before the catalog row, so the first metadata read can miss a new
    /// photo. That miss is not final: the photo shows after the next library change.
    func testANewPhotoWhoseCatalogRowCameLateShowsAfterALibraryChange() async throws {
        await coordinator.start()
        metadata.set(
            key("marker"),
            PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "marker.heic"))
        let entries = ["late", "marker"].map {
            UploadBackupSyncQueueEntry(
                source: source($0), revision: revision, originalFilename: "\($0).heic", state: .queuedForUpload,
                updatedAt: date)
        }
        XCTAssertTrue(queue.upsertBatch(entries))
        let early = try await awaitSnapshot("the photo with a catalog row shows") {
            $0.tiles.map(\.key.identifier) == ["marker"]
        }
        XCTAssertEqual(early.counts.sourcesWithoutMetadata, 1)

        // The catalog row arrives without another queue write; only the library change reports it.
        metadata.set(
            key("late"),
            PendingPresentationMetadata(
                captureTime: date.addingTimeInterval(1), mediaType: "image/heic", displayName: "late.heic"))
        await coordinator.noteLibraryChanged()
        let late = try await awaitSnapshot("the late photo shows") {
            Set($0.tiles.map(\.key.identifier)) == ["late", "marker"]
        }
        XCTAssertEqual(late.counts.sourcesWithoutMetadata, 0)
    }

    /// A row that settles without a handoff drops its tile before the Proton photo is listed; the support report
    /// counts it.
    func testARowSettledWithoutAHandoffIsCounted() async throws {
        enqueue("found", state: .queuedForUpload)
        // The retry of this failed row below sends a full queue reload.
        enqueue("retried", state: .failed, captureOffset: 1)
        await coordinator.start()
        try await awaitSnapshot("both photos show") { $0.tiles.count == 2 }
        setState("found", .alreadyBackedUp)
        let snapshot = try await awaitSnapshot("the tile leaves") { $0.tiles.map(\.key.identifier) == ["retried"] }
        XCTAssertEqual(snapshot.counts.settledWithoutHandoff, 1)
        XCTAssertEqual(snapshot.counts.tilesDroppedAtSettle, 1)

        // A full queue reload drops settled rows from memory, and their count with them. The queue reports the
        // marker after the reload, so the snapshot that shows the marker is one after the reload.
        XCTAssertGreaterThan(queue.requeueFailed(updatedAt: date), 0)
        enqueue("marker", state: .queuedForUpload, captureOffset: 2)
        let reloaded = try await awaitSnapshot("the reload ran") {
            $0.tiles.map(\.key.identifier) == ["retried", "marker"]
        }
        XCTAssertEqual(reloaded.counts.settledWithoutHandoff, 0)
    }

    /// A newer revision that settles without a handoff must not hide the photo whose earlier revision was uploaded:
    /// the tile stays until the Proton photo is listed.
    func testANewerRevisionSettledWithoutAHandoffKeepsTheTileOfTheEarlierUpload() async throws {
        enqueue("photo", state: .uploading)
        await coordinator.start()
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-photo")
        recorder.recordHandoff(source: source("photo"), revision: revision, remote: remote, kind: .uploaded)
        XCTAssertEqual(recorder.recordedHandoffs, 1)
        setState("photo", .completed)
        try await awaitSnapshot("the upload settled") { $0.tiles.first?.isSettled == true }

        // While the edit uploads, its own tile shows, not the earlier upload.
        let edited = UploadBackupRevision(rawValue: revision.rawValue + 1)
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("photo"), revision: edited, originalFilename: "photo.heic", state: .uploading,
                    updatedAt: date)))
        try await awaitSnapshot("the edit uploads") {
            $0.tiles.first?.revision == edited && $0.tiles.first?.isSettled == false
        }

        metadata.set(
            key("marker"),
            PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "marker.heic"))
        XCTAssertTrue(
            queue.updateState(
                source: source("photo"), revision: edited, state: .alreadyBackedUp, attempts: nil, lastError: nil,
                updatedAt: date))
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: source("marker"), revision: revision, originalFilename: "marker.heic",
                    state: .queuedForUpload, updatedAt: date)))
        let snapshot = try await awaitSnapshot("the queue change arrived") {
            $0.tiles.map(\.key.identifier).contains("marker")
        }
        let tile = try XCTUnwrap(snapshot.tiles.first { $0.key == key("photo") }, "the uploaded photo must stay")
        XCTAssertEqual(tile.handoff, remote)
        XCTAssertEqual(tile.revision, revision)
        XCTAssertEqual(snapshot.counts.tilesHeldByEarlierHandoff, 1)
        XCTAssertEqual(snapshot.counts.unacknowledgedHandoffs, 1)
        XCTAssertEqual(snapshot.counts.settledWithoutHandoff, 0)

        await noteListedSources([key("photo")])
        let retired = try await awaitSnapshot("the tile retires once the Proton photo is listed") {
            $0.tiles.map(\.key.identifier) == ["marker"]
        }
        XCTAssertEqual(retired.counts.tilesHeldByEarlierHandoff, 0)
        XCTAssertEqual(retired.counts.tilesDroppedAtSettle, 0, "a listed Proton photo is no drop")
    }

    func testUnlistedHandoffSurvivesARestart() async throws {
        enqueue("done", state: .uploading)
        await coordinator.start()
        recorder.recordHandoff(
            source: source("done"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "l"), kind: .uploaded)
        setState("done", .completed)
        await waitForSnapshot("settled") { $0.tiles.first?.isSettled == true }
        await coordinator.close()
        recorder.finish()

        // A relaunch builds a new recorder and coordinator over the same stores.
        recorder = PendingBackupEventRecorder(
            store: store, replacementLedger: .shared(accountDataDirectory: directory), now: { [date] in date })
        coordinator = makeCoordinator()
        await coordinator.start()
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(tileIDs(snapshot), ["done"], "a completed photo whose Proton photo is not listed stays")
    }

    // MARK: - Delete and restore

    func testRemoveFromBackupShowsOnlyTheExcludedListAndKeepsTheOldShortcutAcrossRestart() async throws {
        enqueue("pick", state: .queuedForUpload)
        let legacy = key("prior")
        let info = PendingPresentationMetadata(captureTime: date, mediaType: "image/heic", displayName: "photo")
        try store.seedLegacy(legacy, .shortcut, at: date, presentation: info, queue: false)
        metadata.set(legacy, info)
        let uid = key("pick").localUID
        await coordinator.start()

        let excluded = await coordinator.exclude([uid])
        XCTAssertTrue(excluded)
        for reopen in [false, true] {
            if reopen {
                await coordinator.close()
                coordinator = makeCoordinator()
                await coordinator.start()
            }
            let snapshot = await coordinator.currentSnapshot()
            XCTAssertTrue(snapshot.tiles.isEmpty)
            XCTAssertEqual(snapshot.trashTiles.map(\.key), [legacy])
            XCTAssertEqual(Set(snapshot.excludedTiles.map(\.key)), [legacy, key("pick")])
            XCTAssertEqual(store.sourceState(for: key("pick"))?.listedInTrash, false)
        }
        XCTAssertEqual(effects.removed, [["pick"]])
        XCTAssertEqual(store.sourceState(for: key("pick"))?.needsQueueSync, false)
        let restored = await coordinator.restore([uid])
        XCTAssertTrue(restored)
        XCTAssertEqual(effects.returned, [[key("pick")]])
        XCTAssertNil(store.sourceState(for: key("pick")))
        let old = await coordinator.restore([legacy.localUID])
        XCTAssertTrue(old)
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertTrue(snapshot.trashTiles.isEmpty)
        XCTAssertTrue(snapshot.excludedTiles.isEmpty)
        XCTAssertTrue(effects.restored.isEmpty)
    }

    func testRemovingCommittedAndRacingUploadsFromBackupKeepsBothCloudPhotos() async throws {
        for id in ["sent", "race"] { enqueue(id, state: .uploading) }
        await coordinator.start()
        let sent = PhotoUID(volumeID: "vol", nodeID: "link-sent")
        let late = PhotoUID(volumeID: "vol", nodeID: "late")
        recorder.recordHandoff(source: source("sent"), revision: revision, remote: sent, kind: .uploaded)
        _ = try await awaitSnapshot("handoff known") { $0.tiles.contains { $0.handoff == sent } }

        let saved = await coordinator.exclude([key("sent").localUID, key("race").localUID])
        XCTAssertTrue(saved)
        XCTAssertEqual(recorder.recordFoundHandoff(source: source("race"), revision: revision, remote: late), .failed)
        let outcome = recorder.recordHandoff(source: source("race"), revision: revision, remote: late, kind: .uploaded)
        XCTAssertEqual(outcome, .recorded)
        XCTAssertFalse(try XCTUnwrap(store.sourceState(for: key("race"))).needsRemoteTrash)

        await coordinator.close()
        coordinator = makeCoordinator()
        await coordinator.start()
        XCTAssertTrue(effects.restored.isEmpty)
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertTrue(snapshot.trashTiles.isEmpty)
        XCTAssertTrue(snapshot.tiles.isEmpty)
        XCTAssertEqual(Set(snapshot.excludedTiles.map(\.key)), [key("sent"), key("race")])
        XCTAssertEqual(Set(store.unacknowledgedHandoffs().map(\.remote)), [sent, late])
        for id in ["race", "sent"] {
            let state = try XCTUnwrap(store.sourceState(for: key(id)))
            XCTAssertNil(state.remote)
            XCTAssertFalse(state.needsRemoteTrash)
            XCTAssertFalse(state.remoteTrashed)
        }
        let undo = await coordinator.restore([key("race").localUID, key("sent").localUID])
        XCTAssertTrue(undo)
        XCTAssertTrue(effects.restored.isEmpty)
        XCTAssertEqual(effects.returned, [[key("race"), key("sent")]])
    }

    func testRestartEndsUnsentAndActiveOldMovesAndDefersOnlyTheUnverifiedResponse() async throws {
        await coordinator.close()
        let relations = FakeChecker()
        effects.volumeID = "vol"
        let active = PhotoUID(volumeID: "vol", nodeID: "restored-elsewhere")
        let lost = PhotoUID(volumeID: "vol", nodeID: "unknown")
        let removed = PhotoUID(volumeID: "vol", nodeID: "removed")
        for remote in [active, lost, removed] {
            try store.seedLegacy(key(remote.nodeID), .sent(remote), at: date, queue: false)
            let handoff = PendingHandoff(
                key: key(remote.nodeID), revision: revision, remote: remote, kind: .uploaded, createdAt: date)
            _ = store.recordHandoff(handoff)
        }
        try store.seedLegacy(key("unsent"), .unsent(active), at: date, queue: false)
        relations.linkVisibilityByID = [
            active.nodeID: .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true),
            removed.nodeID: .init(
                isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, trashTime: 1234),
            lost.nodeID: .init(isActive: true, mainPhotoLinkID: nil, hasExplicitPhotoState: false),
        ]
        coordinator = makeCoordinator(relations: relations)
        await coordinator.start()

        XCTAssertTrue(effects.restored.isEmpty)
        XCTAssertEqual(try rawCount("SELECT COUNT(*) FROM remote_operation;"), 1)
        XCTAssertNil(try XCTUnwrap(store.sourceState(for: key("unsent"))).remote)
        let kept = try XCTUnwrap(store.sourceState(for: key(active.nodeID)))
        XCTAssertFalse(kept.needsRemoteTrash)
        XCTAssertFalse(kept.remoteTrashed)
        XCTAssertNil(kept.remoteOperation)
        let deferred = try XCTUnwrap(store.sourceState(for: key(lost.nodeID)))
        XCTAssertEqual(deferred.remoteOperation, .remoteTrash)
        XCTAssertTrue(deferred.needsRemoteTrash)
        XCTAssertGreaterThan(deferred.nextAttemptAt, date)
        let former = try XCTUnwrap(store.sourceState(for: key(removed.nodeID)))
        XCTAssertTrue(former.remoteTrashed)
        XCTAssertFalse(former.needsRemoteTrash)
        XCTAssertNil(former.remoteOperation)
        await coordinator.restore([former.key.localUID])
        XCTAssertEqual(effects.restored, [[removed]])
    }

    func testPriorMoveRequiresOwnVolumeAndExplicitEvidenceAcrossRestarts() async throws {
        await coordinator.close()
        let relations = FakeChecker()
        for id in ["gone", "draft", "active", "foreign"] {
            let uid = PhotoUID(volumeID: id == "foreign" ? "other" : "vol", nodeID: id)
            try store.seedLegacy(key(id), .sent(uid), at: date, queue: false)
        }
        relations.linkVisibilityByID["draft"] = .init(
            isActive: false, mainPhotoLinkID: nil, hasExplicitState: true, isExplicitDraft: true)
        relations.linkVisibilityByID["active"] = .init(isActive: true, mainPhotoLinkID: nil, hasExplicitState: true)
        relations.linkVisibilityByID["gone"] = .some(nil)
        effects.volumeID = "other"
        coordinator = makeCoordinator(relations: relations)
        await coordinator.start()
        XCTAssertEqual(relations.linkVisibilityCallCount, 0)
        XCTAssertEqual(try rawCount("SELECT COUNT(*) FROM remote_operation;"), 4)
        await coordinator.close()
        effects.volumeID = "vol"
        var next = try XCTUnwrap(store.nextEffectDate())
        coordinator = makeCoordinator(relations: relations, clock: ResultWriteClock(next))
        await coordinator.start()
        for id in ["foreign", "active"] {
            let state = try XCTUnwrap(store.sourceState(for: key(id)))
            XCTAssertNil(state.remote)
            XCTAssertFalse(state.needsRemoteTrash)
            XCTAssertFalse(state.remoteTrashed)
        }
        XCTAssertEqual(try rawCount("SELECT COUNT(*) FROM remote_operation;"), 2)
        await coordinator.close()
        next = try XCTUnwrap(store.nextEffectDate())
        relations.deletionMetadata = .init(states: [:], complete: true)
        coordinator = makeCoordinator(relations: relations, clock: ResultWriteClock(next))
        await coordinator.start()
        XCTAssertEqual(try rawCount("SELECT COUNT(*) FROM remote_operation;"), 1)
        XCTAssertTrue(try XCTUnwrap(store.sourceState(for: key("draft"))).needsRemoteTrash)
        XCTAssertNil(try XCTUnwrap(store.sourceState(for: key("gone"))).remote)
        XCTAssertTrue(effects.restored.isEmpty)
    }

    func testFailedRemovalStaysDueAndRetries() async throws {
        enqueue("stuck", state: .queuedForUpload)
        effects.removeSucceeds = false
        await coordinator.start()
        await coordinator.exclude([PhotoUID(localPending: .photoLibrary, identifier: "stuck")])
        let state = try XCTUnwrap(store.sourceState(for: key("stuck")))
        XCTAssertTrue(state.needsQueueSync, "a failed removal must never be forgotten")
        XCTAssertEqual(state.attempts, 1)
    }

    func testTrashListRemovalKeepsThePhotoExcluded() async throws {
        let uid = key("bin").localUID
        try shortcut("bin")
        await coordinator.start()
        let before = await coordinator.currentSnapshot()
        XCTAssertEqual(before.trashTiles.map(\.item.uid), [uid])

        let removed = await coordinator.removeFromTrashList([uid])
        XCTAssertTrue(removed)
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertTrue(snapshot.trashTiles.isEmpty)
        XCTAssertEqual(snapshot.excludedTiles.map(\.item.uid), [uid])
    }

    // MARK: - Excluded list follows the library

    /// The person excludes two photos, opens the excluded list, deletes both photos in Apple Photos, and returns to
    /// the app. Both leave the list without a relaunch; a photo that still exists stays.
    func testPhotosDeletedInApplePhotosLeaveTheExcludedListAfterALibraryChange() async throws {
        for (offset, id) in ["first", "second", "kept"].enumerated() {
            enqueue(id, state: .queuedForUpload, captureOffset: TimeInterval(offset))
        }
        await coordinator.start()
        let uids = ["first", "second", "kept"].map { PhotoUID(localPending: .photoLibrary, identifier: $0) }
        await coordinator.exclude(uids)
        var snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(Set(snapshot.excludedTiles.map(\.item.uid)), Set(uids))

        metadata.remove(key("first"))
        metadata.remove(key("second"))
        await coordinator.noteLibraryChanged()

        let kept = PhotoUID(localPending: .photoLibrary, identifier: "kept")
        snapshot = await waitForSnapshot("the deleted photos leave the excluded list") {
            $0.excludedTiles.map(\.item.uid) == [kept]
        }
        XCTAssertTrue(snapshot.trashTiles.isEmpty)
    }

    /// While backup is paused no pass updates the catalog, so the catalog still lists a photo deleted in Apple
    /// Photos. The thumbnail loader reports it gone; the photo leaves the list and an activation does not return it.
    func testAnExcludedPhotoReportedMissingLeavesTheListWhileTheCatalogStillListsIt() async throws {
        enqueue("gone", state: .queuedForUpload)
        enqueue("kept", state: .queuedForUpload, captureOffset: 1)
        await coordinator.start()
        let gone = PhotoUID(localPending: .photoLibrary, identifier: "gone")
        let kept = PhotoUID(localPending: .photoLibrary, identifier: "kept")
        await coordinator.exclude([gone, kept])

        await coordinator.noteSourcesMissing([gone])

        var snapshot = await waitForSnapshot("the missing photo leaves the excluded list") {
            $0.excludedTiles.map(\.item.uid) == [kept]
        }
        XCTAssertTrue(snapshot.trashTiles.isEmpty)
        let readsBefore = metadata.reads(of: key("gone"))
        await coordinator.noteLibraryChanged()
        let deadline = ContinuousClock.now + .seconds(5)
        while metadata.reads(of: key("gone")) == readsBefore, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(100))
        snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(snapshot.excludedTiles.map(\.item.uid), [kept], "the stale catalog must not return the photo")
    }

    func testAPhotoExcludedDuringACheckKeepsItsEntry() async throws {
        enqueue("first", state: .queuedForUpload)
        enqueue("second", state: .queuedForUpload, captureOffset: 1)
        await coordinator.start()
        let first = PhotoUID(localPending: .photoLibrary, identifier: "first")
        let second = PhotoUID(localPending: .photoLibrary, identifier: "second")
        await coordinator.exclude([first])
        let gate = LookupGate()
        metadata.fetchGate = { await gate.pass() }

        await coordinator.noteLibraryChanged()
        await gate.entered()
        await coordinator.exclude([second])
        gate.open()

        // The check publishes only a changed list, so the test waits for it to end.
        try await Task.sleep(for: .milliseconds(200))
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(
            Set(snapshot.excludedTiles.map(\.item.uid)), [first, second],
            "a check that started before the exclusion must not drop the photo")
    }

    // MARK: - Deferred actions

    func testFavoriteOnAPendingPhotoAppliesAfterItsProtonPhotoIsListed() async throws {
        enqueue("fav", state: .uploading)
        await coordinator.start()
        let uid = PhotoUID(localPending: .photoLibrary, identifier: "fav")
        let stored = await coordinator.setFavorite([uid], favorite: true)
        XCTAssertTrue(stored)
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertEqual(snapshot.favoriteIntents[uid], true, "the heart shows at once")

        recorder.recordHandoff(
            source: source("fav"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "fav-link"),
            kind: .uploaded)
        await waitForSnapshot("handoff known") { $0.tiles.first?.handoff != nil }
        await noteListedSources([key("fav")])

        XCTAssertEqual(effects.favorites, [PhotoUID(volumeID: "vol", nodeID: "fav-link")])
        XCTAssertTrue(store.actions().isEmpty)
    }

    func testActionRunsAfterTheCommitWithoutWaitingForTheGrid() async throws {
        enqueue("quiet", state: .uploading)
        await coordinator.start()
        let uid = PhotoUID(localPending: .photoLibrary, identifier: "quiet")
        _ = await coordinator.setFavorite([uid], favorite: true)
        recorder.recordHandoff(
            source: source("quiet"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "q"),
            kind: .uploaded)

        let deadline = ContinuousClock.now + .seconds(5)
        while effects.favorites.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(effects.favorites, [PhotoUID(volumeID: "vol", nodeID: "q")])
    }

    func testRestoreResumesAnActionThatWaitedWhileExcluded() async throws {
        enqueue("paused", state: .uploading)
        await coordinator.start()
        recorder.recordHandoff(
            source: source("paused"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "p"),
            kind: .uploaded)
        await waitForSnapshot("handoff known") { $0.tiles.first?.handoff != nil }
        let uid = PhotoUID(localPending: .photoLibrary, identifier: "paused")
        await coordinator.exclude([uid])
        _ = await coordinator.setFavorite([uid], favorite: true)
        XCTAssertTrue(effects.favorites.isEmpty, "an excluded photo receives no deferred action")

        await coordinator.restore([uid])
        XCTAssertEqual(effects.favorites, [PhotoUID(volumeID: "vol", nodeID: "p")])
    }

    func testRestoreBringsTheProtonPhotoBackBeforeTheBackupSeesIt() async throws {
        enqueue("back", state: .uploading)
        let uid = key("back").localUID
        try store.seedLegacy(key("back"), .removed(earlier), at: date, queue: false)
        await coordinator.start()

        await coordinator.restore([uid])
        XCTAssertEqual(effects.order.suffix(2), ["restore", "return"])
    }

    @discardableResult
    private func startPendingEditWithoutHandoff() async throws -> EditReplacementJournalFileStore {
        await coordinator.close()
        let journal = try makeJournalCoordinator()
        try journal.addSuperseded(earlier, for: source("p"))
        enqueue("p", state: .completed)
        enqueueEdit("p", state: .uploading)
        XCTAssertTrue(store.latestHandoffs(for: [key("p")]).isEmpty)
        recorder.recordUploadEvidence(source: source("p"), revision: edit, replaces: [earlier])
        await coordinator.start()
        await waitForSnapshot("the edit hides the earlier upload") { [earlier, edit] in
            $0.tiles.first?.revision == edit && $0.tiles.first?.replaces == [earlier]
        }
        return journal
    }

    func testAnEarlierUploadReturnsToTheLibraryWhenTheUnfinishedEditIsExcluded() async throws {
        let journal = try await startPendingEditWithoutHandoff()
        let before = journal.entry(for: source("p"))
        let saved = await coordinator.exclude([key("p").localUID])
        XCTAssertTrue(saved)
        let snapshot = await coordinator.currentSnapshot()
        XCTAssertTrue(snapshot.tiles.isEmpty)
        XCTAssertTrue(snapshot.trashTiles.isEmpty)
        XCTAssertEqual(snapshot.excludedTiles.map(\.key), [key("p")])
        XCTAssertEqual(journal.entry(for: source("p")), before)
        XCTAssertFalse(try XCTUnwrap(store.sourceState(for: key("p"))).needsRemoteTrash)
        XCTAssertTrue(effects.restored.isEmpty)
    }

    func testARestoreDuringTheAccessCheckOfAnExclusionStands() async throws {
        await coordinator.close()
        let gate = LookupGate()
        coordinator = makeCoordinator(accessiblePhotos: { ids in
            if ids.contains("p"), ids.contains("withdrawn") { await gate.pass() }
            return Set(ids)
        })
        enqueue("p", state: .uploading)
        await coordinator.start()
        let coordinator: PendingBackupCoordinator = self.coordinator
        let uid = key("p").localUID
        let batch = await preview(["new", "found", "interrupted", "withdrawn"])
        let waiting = key("new").localUID
        let lost = key("withdrawn")
        let selection = [waiting, lost.localUID, uid, key("found").localUID, key("interrupted").localUID]
        let held = Task { await coordinator.exclude(selection) }
        guard await gate.entered(within: .seconds(5)) else {
            _ = await held.value
            return XCTFail("the access check must hold the original selection")
        }
        defer { gate.open() }
        await coordinator.withdrawPhotoCheck(batch, missing: [lost.identifier])
        let withdrawn = await coordinator.currentSnapshot()
        XCTAssertFalse(withdrawn.tiles.contains { $0.key == lost })

        // The runner finishes our upload while the edit needs a lookup. The other two proofs
        // find someone else's copies. Only one of their catalog writes finishes.
        let uploaded = PhotoUID(volumeID: "vol", nodeID: "own-upload")
        enqueueEdit("new", state: .completed)
        for id in ["found", "interrupted"] {
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: edit, remote: PhotoUID(volumeID: "vol", nodeID: id),
                        kind: .deduplicated, createdAt: date), allowsExcluded: false), .recorded)
            enqueueEdit(id, state: .alreadyBackedUp)
        }
        await coordinator.endPhotoCheck(batch, written: ["new", "found"])
        await coordinator.endPhotoCheck(batch)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key("new"), revision: edit, remote: uploaded,
                    kind: .uploaded, createdAt: date)), .recorded)
        let deleted = await coordinator.exclude([uid])
        XCTAssertTrue(deleted)
        let restored = await coordinator.restore([uid])
        XCTAssertTrue(restored)
        gate.open()
        let heldResult = await held.value

        XCTAssertTrue(heldResult)
        XCTAssertNotEqual(store.sourceState(for: key("p"))?.desired, .excluded, "the restore is the last decision")
        XCTAssertEqual(store.sourceState(for: lost)?.desired, .excluded)
        let after = await coordinator.currentSnapshot()
        XCTAssertFalse(after.trashTiles.contains { $0.key == lost })
        XCTAssertFalse(after.excludedTiles.contains { $0.key == lost })
        for id in ["found", "interrupted"] {
            let state = try XCTUnwrap(store.sourceState(for: key(id)))
            XCTAssertEqual(state.desired, .excluded)
            XCTAssertNil(state.remote, "selection order cannot authorize trash for a found copy")
            XCTAssertFalse(state.needsRemoteTrash)
        }
        let committed = try XCTUnwrap(store.sourceState(for: key("new")))
        XCTAssertNil(committed.remote)
        XCTAssertFalse(committed.needsRemoteTrash)
        XCTAssertEqual(store.handoffs(forRemoteLinkIDs: [uploaded.nodeID]).map(\.key), [key("new")])
        XCTAssertTrue(effects.restored.isEmpty)
    }

    func testClosingDuringTheAccessCheckCancelsAnExclusion() async throws {
        await coordinator.close()
        let gate = LookupGate()
        let held = makeCoordinator(accessiblePhotos: { ids in
            await gate.pass()
            return Set(ids)
        })
        let uid = key("cancel").localUID
        let save = Task { await held.exclude([uid]) }
        guard await gate.entered(within: .seconds(5)) else {
            _ = await save.value
            return XCTFail("exclusion must wait for access")
        }
        await held.close()
        gate.open()
        let saved = await save.value
        XCTAssertFalse(saved)
        XCTAssertNil(store.sourceState(for: key("cancel")))
    }

    func testRetryableActionFailureKeepsTheAction() async throws {
        enqueue("album", state: .uploading)
        effects.albumResult = .retry
        let gate = LookupGate()
        effects.albumGate = gate
        defer { gate.open() }
        await coordinator.start()
        _ = await coordinator.addToAlbum([PhotoUID(localPending: .photoLibrary, identifier: "album")], albumID: "a1")
        recorder.recordHandoff(
            source: source("album"), revision: revision, remote: PhotoUID(volumeID: "vol", nodeID: "x"),
            kind: .uploaded)
        await waitForSnapshot("handoff known") { $0.tiles.first?.handoff != nil }
        await noteListedSources([key("album")])

        // The dispatch of the action parks inside the album effect while the handoff publish
        // already shows the tile badge, so the badge cannot prove the retry write. The gate
        // parks the dispatch there: the wait ends on the dispatch itself, not on the badge or
        // on a deadline.
        await gate.entered()
        XCTAssertEqual(try XCTUnwrap(store.actions().first).attempts, 0, "the handoff badge does not write the attempt")
        let revisionBeforeWrite = await coordinator.currentSnapshot().membershipRevision
        gate.open()
        // The dispatch writes the result and marks the lists dirty, so the next membership publish after the
        // write is the first one that bumps the revision again. The wait ends on that publish.
        _ = try await publishedSnapshot(
            "the retry write publishes",
            after: {},
            where: { $0.membershipRevision > revisionBeforeWrite })
        let action = try XCTUnwrap(store.actions().first)
        XCTAssertFalse(action.failed)
        XCTAssertEqual(action.attempts, 1)
    }

    // MARK: - Unreadable source states (#770)

    /// An undecodable due row next to healthy rows. The coordinator retries with backoff instead of every second, and
    /// a repair and a reopen preserve the queue effect of the unreadable source.
    func testAnUndecodableDueStateRetriesWithBackoffAndItsQueueRemovalSurvivesARepair() async throws {
        for id in ["good", "bad"] {
            try store.seedLegacy(key(id), .unsent(earlier), at: date)
        }
        try setDesired("invalid", of: "bad")
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5), unreadableRetryLimit: .seconds(120),
            sleep: { duration in
                delays.append(duration)
                // The first two retries return at once, so the test sees the next delays; the third one waits.
                if duration >= .seconds(60), delays.values.filter({ $0 >= .seconds(60) }).count <= 2 { return }
                try await Task.sleep(for: .seconds(3600))
            })

        await coordinator.start()

        let deadline = ContinuousClock.now + .seconds(5)
        while delays.values.filter({ $0 >= .seconds(60) }).count < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(
            delays.values.filter { $0 >= .seconds(60) }, [.seconds(60), .seconds(120), .seconds(120)],
            "an unreadable row retries after a minute, doubling up to the limit")
        XCTAssertFalse(delays.values.contains(.seconds(1)), "an unreadable row must not retry every second")
        XCTAssertEqual(effects.removed, [["good"]])
        XCTAssertNil(try XCTUnwrap(store.sourceState(for: key("good"))).remote)

        await coordinator.close()
        try setDesired("excluded", of: "bad")
        try reopenStore()
        coordinator = makeCoordinator()
        await coordinator.start()

        XCTAssertEqual(effects.removed, [["good"], ["bad"]])
        XCTAssertNil(try XCTUnwrap(store.sourceState(for: key("bad"))).remote)
    }

    /// The state of an excluded source cannot be read. Its favorite action must wait, not run as if nothing were owed.
    func testAnActionWaitsWhileItsSourceStateCannotBeRead() async throws {
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-fav")
        XCTAssertNotNil(store.exclude([PendingExclusionRequest(key: key("fav"), presentation: nil)], at: date))
        XCTAssertNotEqual(
            store.recordHandoff(
                PendingHandoff(key: key("fav"), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .failed)
        XCTAssertTrue(store.setFavoriteIntent(key("fav"), favorite: true, at: date))
        try setDesired("invalid", of: "fav")
        await coordinator.close()
        coordinator = makeCoordinator()

        await coordinator.start()

        XCTAssertTrue(effects.favorites.isEmpty, "an unreadable state is no permission to act")
        XCTAssertEqual(store.actions().filter { $0.key == key("fav") && !$0.failed }.count, 1, "the action stays owed")

        await coordinator.close()
        try setDesired("included", of: "fav")
        try reopenStore()
        coordinator = makeCoordinator()
        await coordinator.start()
        XCTAssertEqual(effects.favorites, [remote], "after the repair the owed action runs")
    }

    /// The load at start cannot read one state, so a source without any state is unknown, too: its favorite waits.
    /// After a repair in the same session, the next retry reads every state again and the favorite runs.
    func testARepairedStateIsReadAgainByTheNextRetry() async throws {
        XCTAssertNotNil(
            store.exclude(
                [PendingExclusionRequest(key: key("bad"), presentation: nil)], at: date))
        XCTAssertTrue(
            setColumns(
                "desired='invalid', needs_queue_sync=0", of: "bad",
                at: directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)))
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-free")
        XCTAssertNotEqual(
            store.recordHandoff(
                PendingHandoff(key: key("free"), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .failed)
        XCTAssertTrue(store.setFavoriteIntent(key("free"), favorite: true, at: date))
        let retry = OpenGate()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                if duration >= .seconds(60) { await retry.wait() } else { try await Task.sleep(for: duration) }
            })
        await coordinator.start()
        XCTAssertEqual(effects.favorites, [remote], "a readable rowless source acts while another state is unreadable")

        try setDesired("excluded", of: "bad")
        retry.open()

        let deadline = ContinuousClock.now + .seconds(5)
        while effects.favorites.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(effects.favorites, [remote], "the retry reads every state again and runs the owed action")
    }

    /// The source returns to the backup, and its state becomes unreadable while the return runs. Its last known state
    /// would allow the favorite, but the current one is unknown, so the favorite waits until a read succeeds.
    func testAnActionWaitsWhenItsStateBecomesUnreadableAfterAnEffect() async throws {
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-back")
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: key("back"), presentation: nil)], at: date))
        XCTAssertNotNil(store.include([key("back")], at: date))
        XCTAssertNotEqual(
            store.recordHandoff(
                PendingHandoff(key: key("back"), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .failed)
        XCTAssertTrue(store.setFavoriteIntent(key("back"), favorite: true, at: date))
        let url = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        effects.onReturn = { [store = store!] in
            XCTAssertTrue(Self.setColumns("desired='invalid'", of: "back", at: url, serializedBy: store))
        }
        let retry = OpenGate()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                if duration >= .seconds(60) { await retry.wait() } else { try await Task.sleep(for: duration) }
            })

        await coordinator.start()

        XCTAssertEqual(effects.returned, [[key("back")]])
        XCTAssertTrue(
            effects.favorites.isEmpty, "the last known state is no permission while the current one is unknown")

        // The repaired state owes no further effect, so only the retry of the unreadable source reads it again.
        XCTAssertTrue(
            setColumns(
                "desired='included', needs_queue_sync=0", of: "back",
                at: directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)))
        retry.open()
        let deadline = ContinuousClock.now + .seconds(5)
        while effects.favorites.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(effects.favorites, [remote], "once the state reads again, the owed action runs")
    }

    /// Every state read at start. A due row becomes undecodable later; the next reconcile also backs off.
    func testADueRowThatBecomesUnreadableLaterRetriesWithBackoff() async throws {
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                delays.append(duration)
                try await Task.sleep(for: .seconds(3600))
            })
        await coordinator.start()
        let request = PendingExclusionRequest(key: key("late"), presentation: nil)
        XCTAssertNotNil(store.exclude([request], at: date))
        try setDesired("invalid", of: "late")

        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])

        let deadline = ContinuousClock.now + .seconds(5)
        while !delays.values.contains(.seconds(60)), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(delays.values.contains(.seconds(60)), "a due row that cannot be read retries after a minute")
        XCTAssertFalse(delays.values.contains(.seconds(1)))
    }

    func testAnUnpersistedRestoreIsNotDispatchedAgainInTheSamePass() async throws {
        try oweRestore("s", remote: .init(volumeID: "vol", nodeID: "b"))
        let url = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        XCTAssertTrue(setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 500)", of: "s", at: url))
        let gate = OpenGate()
        defer { gate.open() }
        let retryGate = OpenGate()
        defer { retryGate.open() }
        let dispatch = LookupGate()
        defer { dispatch.open() }
        effects.restoreGate = dispatch
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                delays.append(duration)
                if duration == .seconds(500) {
                    await gate.wait()
                } else if duration == .seconds(60) {
                    await retryGate.wait()
                } else {
                    try await Task.sleep(for: .seconds(3600))
                }
            })
        await coordinator.start()
        try await pollWhileFalse { delays.values.contains(.seconds(500)) }
        XCTAssertTrue(delays.values.contains(.seconds(500)), "the initial retry is held before the fault")
        // The store now owes photo B. Its queue completion must succeed before the read fault starts.
        XCTAssertTrue(setColumns("next_attempt_at=\(date.timeIntervalSince1970)", of: "s", at: url))
        gate.open()
        guard await dispatch.entered(within: .seconds(5)) else {
            XCTFail("photo B never reached the restore gate")
            await coordinator.close()
            return
        }
        let restoring = try XCTUnwrap(store.sourceState(for: key("s")))
        XCTAssertEqual(restoring.remoteOperation, .remoteRestore)
        let failure = KeyedReadFailure()
        try failure.install(on: store)
        defer { failure.remove(from: store) }
        dispatch.open()
        try await pollWhileFalse { delays.values.contains(.seconds(60)) }
        XCTAssertTrue(delays.values.contains(.seconds(60)), "the rejected restore completion starts the backoff")
        retryGate.open()
        try await pollWhileFalse { delays.values.contains(.seconds(120)) }
        XCTAssertTrue(
            delays.values.contains(.seconds(120)), "the next pass retries persistence and doubles the backoff")
        XCTAssertGreaterThan(failure.count, 0)
        XCTAssertEqual(effects.restored.joined().filter { $0.nodeID == "b" }.count, 1, "photo B is sent once")
        XCTAssertTrue(delays.values.contains(.seconds(60)), "the source waits for the backoff")
        await coordinator.close()
        failure.remove(from: store)
    }

    /// The load at start was complete. A later due read cannot read another source's row, so it may have left out
    /// this source's current state too: its favorite waits until a complete read, then runs once.
    func testAnActionWaitsWhileALaterDueReadIsIncomplete() async throws {
        let url = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        XCTAssertNotNil(store.exclude([.init(key: key("bad"), presentation: nil)], at: date))
        XCTAssertTrue(setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 5000)", of: "bad", at: url))
        // A known included state, so only the incomplete due read can hold the favorite.
        includedLater("fav")
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-fav")
        XCTAssertNotEqual(
            store.recordHandoff(
                PendingHandoff(key: key("fav"), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .failed)
        let retry = OpenGate()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                if duration == .seconds(60) { await retry.wait() } else { try await Task.sleep(for: .seconds(3600)) }
            })
        await coordinator.start()
        XCTAssertTrue(
            setColumns("desired='invalid', next_attempt_at=\(date.timeIntervalSince1970)", of: "bad", at: url))
        XCTAssertTrue(store.setFavoriteIntent(key("fav"), favorite: true, at: date))

        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])

        XCTAssertTrue(effects.favorites.isEmpty, "an incomplete due read is no permission to act")
        XCTAssertTrue(setColumns("desired='excluded'", of: "bad", at: url))
        retry.open()
        let deadline = ContinuousClock.now + .seconds(5)
        while effects.favorites.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(effects.favorites, [remote], "after a complete read the action runs once")
    }

    /// The same incomplete due read decoded this source's own row, so its favorite may still run.
    func testAnIncompleteDueReadStillLetsTheSourcesItDecodedAct() async throws {
        let url = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        let later = date.timeIntervalSince1970 + 5000
        XCTAssertNotNil(store.exclude([.init(key: key("bad"), presentation: nil)], at: date))
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: key("fav"), presentation: nil)], at: date))
        XCTAssertNotNil(store.include([key("fav")], at: date))
        XCTAssertTrue(setColumns("next_attempt_at=\(later)", of: "bad", at: url))
        XCTAssertTrue(setColumns("next_attempt_at=\(later)", of: "fav", at: url))
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-fav")
        XCTAssertNotEqual(
            store.recordHandoff(
                PendingHandoff(key: key("fav"), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .failed)
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5), sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        await coordinator.start()
        let now = date.timeIntervalSince1970
        XCTAssertTrue(setColumns("desired='invalid', next_attempt_at=\(now)", of: "bad", at: url))
        XCTAssertTrue(setColumns("next_attempt_at=\(now)", of: "fav", at: url))
        XCTAssertTrue(store.setFavoriteIntent(key("fav"), favorite: true, at: date))
        keepStateAfterReturn("fav")

        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])

        XCTAssertEqual(effects.returned, [[key("fav")]], "the due read decoded the source")
        XCTAssertEqual(effects.favorites, [remote], "a source that the incomplete read decoded may act")
    }

    /// While one row cannot be read, a readable row keeps its own retry time instead of waiting for the backoff.
    func testAReadableRetryKeepsItsTimeWhileAnotherRowIsUnreadable() async throws {
        let url = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        let requests = ["healthy", "bad"].map {
            PendingExclusionRequest(key: key($0), presentation: nil)
        }
        XCTAssertNotNil(store.exclude(requests, at: date))
        XCTAssertTrue(setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 90)", of: "healthy", at: url))
        try setDesired("invalid", of: "bad")
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                delays.append(duration)
                if delays.values.count == 1 { return }
                try await Task.sleep(for: .seconds(3600))
            })

        await coordinator.start()

        let deadline = ContinuousClock.now + .seconds(5)
        while delays.values.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(
            delays.values, [.seconds(60), .seconds(90)], "the backoff is 120 s, the readable row is due at 90 s")
    }

    /// A second incomplete load keeps the last known state of a source that it could not list, so a restore from the
    /// Proton trash still finds the deleted source.
    func testASecondIncompleteLoadKeepsTheLastKnownStates() async throws {
        for id in ["kept", "bad"] {
            try store.seedLegacy(key(id), .removed(.init(volumeID: "vol", nodeID: "link-\(id)")), at: date)
        }
        try setDesired("invalid", of: "bad")
        let gate = OpenGate()
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                delays.append(duration)
                if delays.values.filter({ $0 >= .seconds(60) }).count == 1 {
                    await gate.wait()
                } else {
                    try await Task.sleep(for: .seconds(3600))
                }
            })
        await coordinator.start()
        XCTAssertEqual(effects.removed, [["kept"]])
        let failure = SourceListFailure(transient: true)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        gate.open()

        let deadline = ContinuousClock.now + .seconds(5)
        while delays.values.filter({ $0 >= .seconds(60) }).count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(failure.denied, "the second load must fail")
        failure.remove(from: store)
        await coordinator.restoreSources(ofRemote: [PhotoUID(volumeID: "vol", nodeID: "link-kept")])
        XCTAssertTrue(effects.restored.isEmpty, "Proton already restored the photo")
        XCTAssertEqual(
            effects.returned, [[key("kept")]], "the last known state returns the deleted source to backup")
    }

    func testAZeroRetryDelayStillWaitsASecond() {
        XCTAssertEqual(
            PendingBackupCoordinator.Configuration(unreadableRetryDelay: .zero).unreadableRetryDelay, .seconds(1))
    }

    /// Once every read succeeds again, the next unreadable episode in the same session starts at the base delay.
    func testABackoffStartsAgainAfterTheStatesReadAgain() async throws {
        let url = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        let requests = ["first", "second"].map {
            PendingExclusionRequest(key: key($0), presentation: nil)
        }
        XCTAssertNotNil(store.exclude(requests, at: date))
        XCTAssertTrue(setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 100_000)", of: "second", at: url))
        try setDesired("invalid", of: "first")
        let gate = OpenGate()
        let healed = OpenGate()
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                let backoff = duration >= .seconds(60) && duration <= .seconds(1800)
                // Without a backoff, the timer waits for the far date of the second source.
                if duration > .seconds(1800) { healed.open() }
                if backoff { delays.append(duration) }
                if backoff, delays.values.count == 1 { return }
                if backoff, delays.values.count == 2 {
                    await gate.wait()
                } else {
                    try await Task.sleep(for: .seconds(3600))
                }
            })
        await coordinator.start()
        var deadline = ContinuousClock.now + .seconds(5)
        while delays.values.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }

        try setDesired("excluded", of: "first")
        gate.open()
        await healed.wait()
        XCTAssertTrue(
            setColumns("desired='invalid', next_attempt_at=\(date.timeIntervalSince1970)", of: "second", at: url))
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])

        deadline = ContinuousClock.now + .seconds(5)
        while delays.values.count < 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(
            delays.values, [.seconds(60), .seconds(120), .seconds(60)], "a new episode starts at one minute")
    }

    // MARK: - Rejected result writes (#770 D3)

    func testAConfirmedRestoreWhoseCompletionCannotBeWrittenIsSentOnce() async throws {
        try await rejectedWrite(.restoreCompletion, repeatedWaits: true)
    }

    func testADoneFavoriteWhoseCompletionCannotBeWrittenIsSentOnce() async throws {
        try await rejectedWrite(.actionCompletion, repeatedWaits: true)
    }

    func testAFailedFavoriteWhoseFailureCannotBeWrittenIsNotSentAgain() async throws {
        try await rejectedWrite(.actionFailure)
    }

    func testARetryOfAnActionThatCannotBeWrittenWaitsForTheBackoff() async throws {
        try await rejectedWrite(.actionRetry)
    }

    func testAnUnansweredRestoreWhoseRetryCannotBeWrittenWaitsForTheBackoff() async throws {
        try await rejectedWrite(.restoreRetry)
    }

    func testADeferWithoutAVolumeThatCannotBeWrittenWaitsForTheBackoff() async throws {
        try await rejectedWrite(.noVolume)
    }

    func testABeginThatCannotBeWrittenSendsNothing() async throws {
        try await rejectedWrite(.begin)
    }

    func testAQueueRemovalWhoseCompletionCannotBeWrittenRunsOnce() async throws {
        try await rejectedWrite(.queueCompletion)
    }

    func testAQueueRemovalWhoseRetryCannotBeWrittenWaitsForTheBackoff() async throws {
        try await rejectedWrite(.queueRetry)
    }

    func testAnActionDeferWithoutAVolumeThatCannotBeWrittenWaitsForTheBackoff() async throws {
        try await rejectedWrite(.actionNoVolume)
    }

    func testAQueueCompletionSurvivesRepeatedRejectedWrites() async throws {
        try await rejectedWrite(.queueCompletion, repeatedWaits: true)
    }

    func testASavedQueueCompletionEndsTheWriteBackoff() async throws {
        try await savedCompletionEndsBackoff(.queueCompletion)
    }

    func testASavedFavoriteCompletionEndsTheWriteBackoff() async throws {
        try await savedCompletionEndsBackoff(.actionCompletion)
    }

    private func savedCompletionEndsBackoff(_ rejected: RejectedWrite) async throws {
        let (failure, clock, _) = try prepareRejectedWrite(rejected)
        defer { failure.remove(from: store) }
        defer { clock.releaseAll() }
        if rejected.isQueue {
            failure.remove(from: store)
            includedLater("later")
            try failure.install(on: store)
        }
        try await startRejectedWriteClock(clock)
        XCTAssertTrue(failure.denied)
        XCTAssertEqual(clock.waits, [.seconds(60)])
        failure.remove(from: store)
        clock.advance(by: .seconds(60))
        try await pollWhileFalse { clock.waits.count >= 2 }
        try await settle()
        XCTAssertEqual(clock.waits, [.seconds(60), .seconds(4940)], "a saved result leaves only ordinary future work")
        if rejected.isQueue {
            XCTAssertEqual(store.sourceState(for: key("write"))?.needsQueueSync, false)
            XCTAssertEqual(effects.removed, [["write"]])
        } else {
            XCTAssertTrue(store.actions().isEmpty)
            XCTAssertEqual(effects.favorites.count, 1)
        }
    }

    func testASavedRestoreRetryDispatchesOnlyAtItsPersistedDate() async throws {
        try await savedRetryDispatchesAtItsDate(.restoreRetry)
    }

    func testASavedFavoriteRetryDispatchesOnlyAtItsPersistedDate() async throws {
        try await savedRetryDispatchesAtItsDate(.actionRetry)
    }

    private func savedRetryDispatchesAtItsDate(_ rejected: RejectedWrite) async throws {
        let (failure, clock, _) = try prepareRejectedWrite(rejected)
        defer { failure.remove(from: store) }
        defer { clock.releaseAll() }
        try await startRejectedWriteClock(clock)
        XCTAssertTrue(failure.denied)
        XCTAssertEqual(clock.waits, [.seconds(60)])
        failure.remove(from: store)
        clock.advance(by: .seconds(60))
        try await pollWhileFalse {
            rejected.isAction
                ? store.actions().first?.attempts == 1
                : store.sourceState(for: key("write"))?.attempts == 1
        }
        try await settle()
        let next =
            rejected.isAction
            ? store.actions().first?.nextAttemptAt
            : store.sourceState(for: key("write"))?.nextAttemptAt
        XCTAssertEqual(next, date.addingTimeInterval(120))
        XCTAssertEqual(rejected.isAction ? effects.favorites.count : effects.restored.joined().count, 1)
        XCTAssertTrue(clock.waits.dropFirst().contains(.seconds(60)), "the persisted date registers an ordinary retry")
        effects.favoriteResult = .done
        effects.restoreRetry = []
        clock.advance(by: .seconds(59))
        try await settle()
        XCTAssertEqual(rejected.isAction ? effects.favorites.count : effects.restored.joined().count, 1)
        clock.advance(by: .seconds(1))
        try await pollWhileFalse {
            rejected.isAction ? effects.favorites.count == 2 : effects.restored.joined().count == 2
        }
        try await settle()
        XCTAssertEqual(rejected.isAction ? effects.favorites.count : effects.restored.joined().count, 2)
        if rejected.isAction {
            XCTAssertTrue(store.actions().isEmpty)
        } else {
            XCTAssertEqual(store.sourceStateRead(for: key("write")), .readable(nil))
        }
    }

    func testAnOlderPendingQueueCompletionKeepsTheNewGenerationOwed() async throws {
        try await newerEffectSurvivesPendingCompletion(.queueCompletion)
    }

    func testAnOlderPendingRestoreCompletionKeepsTheNewRemoteOwed() async throws {
        try await newerEffectSurvivesPendingCompletion(.restoreCompletion)
    }

    private func newerEffectSurvivesPendingCompletion(_ rejected: RejectedWrite) async throws {
        let (failure, clock, _) = try prepareRejectedWrite(rejected)
        defer { failure.remove(from: store) }
        defer { clock.releaseAll() }
        try await startRejectedWriteClock(clock)
        XCTAssertTrue(failure.denied)
        XCTAssertEqual(clock.waits, [.seconds(60)])
        let original = try XCTUnwrap(store.sourceState(for: key("write")))
        failure.remove(from: store)
        let laterRemote = rejected.isQueue ? nil : PhotoUID(volumeID: "vol", nodeID: "new-link")
        if let laterRemote {
            try oweRestore("write", remote: laterRemote)
        } else {
            XCTAssertNotNil(
                store.exclude([.init(key: key("write"), presentation: nil)], at: date.addingTimeInterval(1)))
        }
        let newer = try XCTUnwrap(store.sourceState(for: key("write")))
        XCTAssertGreaterThan(newer.generation, original.generation)
        XCTAssertTrue(
            setColumns(
                "next_attempt_at=\(date.timeIntervalSince1970 + 600)"
                    + (rejected.isQueue ? "" : ", needs_queue_sync=0"),
                of: "write", at: storeURL))
        clock.advance(by: .seconds(60))
        try await pollWhileFalse { clock.waits.count >= 2 }
        try await settle()
        let kept = try XCTUnwrap(store.sourceState(for: key("write")))
        XCTAssertEqual(kept.generation, newer.generation)
        XCTAssertEqual(kept.remote, laterRemote)
        XCTAssertTrue(
            rejected.isQueue ? kept.needsQueueSync : kept.needsRemoteRestore,
            "the old completion cannot settle the newer decision")
        XCTAssertEqual(kept.remoteTrashed, !rejected.isQueue)
        XCTAssertNil(kept.remoteOperation)
        XCTAssertEqual(clock.waits, [.seconds(60), .seconds(540)])
        XCTAssertEqual(rejected.isQueue ? effects.removed.count : effects.restored.joined().count, 1)
        clock.advance(by: .seconds(540))
        try await pollWhileFalse {
            rejected.isQueue ? effects.removed.count == 2 : effects.restored.joined().count == 2
        }
        try await settle()
        XCTAssertEqual(rejected.isQueue ? effects.removed.count : effects.restored.joined().count, 2)
        if rejected.isQueue {
            XCTAssertEqual(store.sourceState(for: key("write"))?.needsQueueSync, false)
        } else {
            XCTAssertEqual(store.sourceStateRead(for: key("write")), .readable(nil))
            XCTAssertEqual(effects.restored.last, [try XCTUnwrap(laterRemote)])
        }
    }

    func testANewerFavoriteDateCanRunWhileAnOlderCompletionWaits() async throws {
        try await newerFavoriteSurvivesPendingCompletion(favorite: true, offset: 1)
    }

    private func newerFavoriteSurvivesPendingCompletion(favorite: Bool, offset: Int64) async throws {
        let (failure, clock, _) = try prepareRejectedWrite(.actionCompletion)
        defer { failure.remove(from: store) }
        defer { clock.releaseAll() }
        try await startRejectedWriteClock(clock)
        XCTAssertTrue(failure.denied)
        XCTAssertEqual(clock.waits, [.seconds(60)])
        clock.advance(by: .seconds(offset))
        let stored = await coordinator.setFavorite(
            [PhotoUID(localPending: .photoLibrary, identifier: "write")], favorite: favorite)
        XCTAssertTrue(stored)
        try await settle()
        XCTAssertEqual(effects.favoriteValues, [true, favorite], "a distinct newer SQL action identity can run")
        let action = try XCTUnwrap(store.actions().first)
        XCTAssertEqual(action.desired, favorite)
        XCTAssertEqual(action.createdAt, date.addingTimeInterval(Double(offset)))
        XCTAssertEqual(clock.waits, [.seconds(60)], "neither unsaved action registers a one-second timer")
        failure.remove(from: store)
        clock.advance(by: .seconds(60 - offset))
        try await pollWhileFalse { store.actions().isEmpty && clock.waits.count >= 2 }
        try await settle()
        XCTAssertTrue(store.actions().isEmpty)
        XCTAssertEqual(effects.favoriteValues, [true, favorite], "repair saves both results without another request")
        XCTAssertEqual(clock.waits, [.seconds(60), .seconds(4940)])
    }

    func testAHealthyOtherKeyKeepsItsEarlierRetryBesideAnUnsavedResult() async throws {
        try await pendingFutureDateKeepsItsBackoff(healthyOther: true)
    }

    private func pendingFutureDateKeepsItsBackoff(healthyOther: Bool) async throws {
        let (failure, clock, _) = try prepareRejectedWrite(.queueCompletion)
        defer { failure.remove(from: store) }
        defer { clock.releaseAll() }
        effects.onRemove = { [storeURL, date, store = store!] in
            XCTAssertTrue(
                Self.setColumns(
                    "next_attempt_at=\(date.timeIntervalSince1970 + 10)", of: "write", at: storeURL,
                    serializedBy: store))
        }
        let healthyRemote = PhotoUID(volumeID: "vol", nodeID: "healthy-link")
        if healthyOther {
            failure.remove(from: store)
            try oweRestore("healthy", remote: healthyRemote)
            XCTAssertTrue(
                setColumns(
                    "needs_queue_sync=0, next_attempt_at=\(date.timeIntervalSince1970 + 30)",
                    of: "healthy", at: storeURL))
            try failure.install(on: store)
        }
        try await startRejectedWriteClock(clock)
        XCTAssertTrue(failure.denied)
        XCTAssertEqual(store.sourceState(for: key("write"))?.nextAttemptAt, date.addingTimeInterval(10))
        XCTAssertEqual(effects.removed, [["write"]])
        XCTAssertEqual(
            clock.waits, [healthyOther ? .seconds(30) : .seconds(60)],
            "only another readable key may shorten the degraded backoff")
        if healthyOther {
            clock.advance(by: .seconds(30))
            try await pollWhileFalse { effects.restored.joined().contains(healthyRemote) && clock.waits.count >= 2 }
            try await settle()
            XCTAssertEqual(Array(effects.restored.joined()), [healthyRemote])
            XCTAssertEqual(effects.removed, [["write"]], "the unsaved key does not dispatch again")
            XCTAssertEqual(clock.waits, [.seconds(30), .seconds(120)])
        }
    }

    private func startRejectedWriteClock(_ clock: ResultWriteClock) async throws {
        await coordinator.close()
        coordinator = makeCoordinator(clock: clock, sleep: { try await clock.sleep($0) })
        await coordinator.start()
        try await pollWhileFalse { !clock.waits.isEmpty }
        try await settle()
        XCTAssertFalse(clock.waits.isEmpty, "a real timer must register before its delay is checked")
    }

    private enum RejectedWrite {
        case restoreCompletion, actionCompletion, actionFailure, actionRetry, restoreRetry, noVolume, begin
        case queueCompletion, queueRetry, actionNoVolume

        var isAction: Bool {
            switch self {
            case .actionCompletion, .actionFailure, .actionRetry, .actionNoVolume: true
            default: false
            }
        }

        var isQueue: Bool { self == .queueCompletion || self == .queueRetry }

        var deniedAction: Int32 { self == .actionCompletion ? SQLITE_DELETE : SQLITE_UPDATE }

        var deniedColumn: String? {
            switch self {
            case .queueCompletion: "needs_queue_sync"
            case .restoreCompletion: "remote_trashed"
            case .actionCompletion: nil
            case .actionFailure: "failed"
            case .actionRetry, .restoreRetry, .noVolume, .queueRetry, .actionNoVolume: "attempts"
            case .begin: "remote_op"
            }
        }
    }

    private func oweRestore(_ id: String, remote: PhotoUID) throws {
        try store.seedLegacy(key(id), .removed(remote), at: date)
        XCTAssertNotNil(store.include([key(id)], at: date))
        XCTAssertTrue(setColumns("needs_queue_sync=0", of: id, at: storeURL))
    }

    private func prepareRejectedWrite(
        _ rejected: RejectedWrite
    ) throws -> (SourceListFailure, ResultWriteClock, PhotoUID) {
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-write")
        if rejected.isAction {
            includedLater("write")
            XCTAssertNotEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key("write"), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
                .failed)
            XCTAssertTrue(store.setFavoriteIntent(key("write"), favorite: true, at: date))
        } else if rejected.isQueue {
            XCTAssertNotNil(store.exclude([.init(key: key("write"), presentation: nil)], at: date))
        } else {
            try oweRestore("write", remote: remote)
        }
        if rejected == .restoreRetry { effects.restoreRetry = [remote] }
        if rejected == .noVolume || rejected == .actionNoVolume { effects.volumeID = nil }
        if rejected == .queueRetry { effects.removeSucceeds = false }
        if rejected == .actionFailure { effects.favoriteResult = .permanentFailure }
        if rejected == .actionRetry { effects.favoriteResult = .retry }
        let failure = SourceListFailure(
            table: rejected.isAction ? "pending_action" : "source_state", untilRemoved: true,
            action: rejected.deniedAction, column: rejected.deniedColumn, transient: true)
        try failure.install(on: store)
        return (failure, ResultWriteClock(date), remote)
    }

    private func rejectedWrite(
        _ rejected: RejectedWrite, repeatedWaits: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let (failure, clock, _) = try prepareRejectedWrite(rejected)
        defer { failure.remove(from: store) }
        defer { clock.releaseAll() }
        await coordinator.close()
        coordinator = makeCoordinator(clock: clock, sleep: { try await clock.sleep($0) })
        await coordinator.start()
        try await pollWhileFalse { !clock.waits.isEmpty }
        XCTAssertTrue(failure.denied, "the real result write must be rejected", file: file, line: line)

        let expected: [Duration] =
            repeatedWaits
            ? [
                .seconds(60), .seconds(120), .seconds(240), .seconds(480), .seconds(960), .seconds(1800),
                // An unsaved action result keeps its source_state, so the key's real next effect date stays
                // visible (#909): the fixture parks it at +5000, and the ladder above consumed 3660 of that.
                rejected == .actionCompletion ? .seconds(1340) : .seconds(1800),
            ]
            : [.seconds(60)]
        for (index, delay) in expected.enumerated() {
            try await pollWhileFalse { clock.waits.count > index }
            XCTAssertEqual(
                Array(clock.waits.prefix(index + 1)), Array(expected.prefix(index + 1)),
                "a rejected result waits for the degraded backoff", file: file, line: line)
            guard clock.waits.count > index, clock.waits[index] == delay else { return }
            let sent =
                rejected.isAction
                ? effects.favorites.count
                : rejected.isQueue ? effects.removed.count : effects.restored.joined().count
            XCTAssertEqual(
                sent, rejected == .noVolume || rejected == .begin || rejected == .actionNoVolume ? 0 : 1,
                "an unsaved result is not sent again", file: file, line: line)
            if index + 1 < expected.count { clock.advance(by: delay) }
        }

        failure.remove(from: store)
        effects.volumeID = "photos-volume"
        clock.advance(by: expected.last!)
        try await pollWhileFalse {
            if rejected.isAction {
                let actions = store.actions()
                switch rejected {
                case .actionCompletion: return actions.isEmpty
                case .actionFailure: return actions.first?.failed == true
                default: return actions.first?.attempts == 1
                }
            }
            let state = store.sourceState(for: key("write"))
            if rejected == .restoreRetry || rejected == .noVolume || rejected == .queueRetry {
                return state?.attempts == 1
            }
            return rejected.isQueue ? state?.needsQueueSync == false : state == nil
        }
        if rejected.isAction {
            let actions = store.actions()
            switch rejected {
            case .actionCompletion:
                XCTAssertTrue(actions.isEmpty, "the saved completion removes the action", file: file, line: line)
            case .actionFailure:
                XCTAssertEqual(actions.first?.failed, true, "the saved failure stays final", file: file, line: line)
            default:
                XCTAssertEqual(actions.first?.attempts, 1, "the retry time is saved", file: file, line: line)
            }
            XCTAssertEqual(
                effects.favorites.count, rejected == .actionNoVolume ? 0 : 1,
                "repair saves the result without another request", file: file, line: line)
        } else {
            let state = store.sourceState(for: key("write"))
            if rejected == .restoreRetry || rejected == .noVolume || rejected == .queueRetry {
                XCTAssertEqual(state?.attempts, 1, "the retry time is saved", file: file, line: line)
                XCTAssertGreaterThan(state?.nextAttemptAt ?? .distantPast, clock.now, file: file, line: line)
            } else {
                if rejected.isQueue {
                    XCTAssertEqual(state?.needsQueueSync, false, "the completion is saved", file: file, line: line)
                } else {
                    XCTAssertEqual(store.sourceStateRead(for: key("write")), .readable(nil), file: file, line: line)
                }
            }
            XCTAssertEqual(
                rejected.isQueue ? effects.removed.count : effects.restored.joined().count,
                rejected == .noVolume ? 0 : 1,
                "repair saves the result before another request", file: file, line: line)
        }
        await coordinator.close()
    }

    /// Advances only when the test requests it. Every registered wait has its own gate.
    private final class ResultWriteClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        private enum WaitState { case live, fired, cancelled }
        private var recorded: [(duration: Duration, state: WaitState)] = []
        private var sleeping: [(due: Date, gate: OpenGate, index: Int)] = []
        private var registrationWaiters: [(duration: Duration, gate: OpenGate)] = []
        var now: Date { lock.withLock { value } }
        var waits: [Duration] { lock.withLock { recorded.map(\.duration) } }
        /// Only the waits that can still fire: neither cancelled by their timer task nor already
        /// released by `advance` or `releaseAll`.
        var liveWaits: [Duration] {
            lock.withLock { recorded.filter { $0.state == .live }.map(\.duration) }
        }

        init(_ date: Date) { value = date }

        /// Returns once a live wait of `duration` exists: at once when one is already live, otherwise when `sleep`
        /// registers it. A timer task registers its wait only when it starts, after the call that scheduled it.
        func waitForLiveWait(_ duration: Duration) async {
            let gate = OpenGate()
            let live = lock.withLock { () -> Bool in
                if recorded.contains(where: { $0.duration == duration && $0.state == .live }) { return true }
                registrationWaiters.append((duration, gate))
                return false
            }
            if !live { await gate.wait() }
        }

        func sleep(_ duration: Duration) async throws {
            let gate = OpenGate()
            let (index, registered) = lock.withLock { () -> (Int, [OpenGate]) in
                recorded.append((duration, .live))
                let parts = duration.components
                let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                sleeping.append((value.addingTimeInterval(seconds), gate, recorded.count - 1))
                let registered = registrationWaiters.filter { $0.duration == duration }.map(\.gate)
                registrationWaiters.removeAll { $0.duration == duration }
                return (recorded.count - 1, registered)
            }
            registered.forEach { $0.open() }
            await withTaskCancellationHandler {
                await gate.wait()
            } onCancel: {
                lock.withLock {
                    if recorded[index].state == .live { recorded[index].state = .cancelled }
                    sleeping.removeAll { $0.index == index }
                }
                gate.open()
            }
            try Task.checkCancellation()
        }

        func advance(by duration: Duration, wakingTimers: Bool = true) {
            let due = lock.withLock { () -> [OpenGate] in
                let parts = duration.components
                value = value.addingTimeInterval(Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
                guard wakingTimers else { return [] }
                let due = sleeping.filter { $0.due <= value }
                sleeping.removeAll { $0.due <= value }
                due.forEach { recorded[$0.index].state = .fired }
                return due.map(\.gate)
            }
            due.forEach { $0.open() }
        }

        func releaseAll() {
            let gates = lock.withLock {
                defer {
                    sleeping.removeAll()
                    registrationWaiters.removeAll()
                }
                sleeping.forEach { recorded[$0.index].state = .fired }
                return sleeping.map(\.gate) + registrationWaiters.map(\.gate)
            }
            gates.forEach { $0.open() }
        }
    }

    // MARK: - Unreadable source states, round 2 (#770)

    private func favoriteFixture(_ id: String) -> PhotoUID {
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-\(id)")
        XCTAssertNotEqual(
            store.recordHandoff(
                PendingHandoff(key: key(id), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .failed)
        return remote
    }

    private var storeURL: URL { directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName) }

    /// An included source with a queue sync that is due only later.
    private func includedLater(_ id: String) {
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: key(id), presentation: nil)], at: date))
        XCTAssertNotNil(store.include([key(id)], at: date))
        XCTAssertTrue(setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 5000)", of: id, at: storeURL))
    }

    /// An excluded source with a deferred queue removal.
    private func excludedLater(_ id: String) {
        XCTAssertNotNil(store.exclude([.init(key: key(id), presentation: nil)], at: date))
        XCTAssertTrue(setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 5000)", of: id, at: storeURL))
    }

    /// A newer decision lands while the source returns to the backup, so the store keeps its included state with a
    /// queue sync that is due only later: the source keeps a known state after the pass.
    private func keepStateAfterReturn(_ id: String) {
        let later = date.timeIntervalSince1970 + 5000
        effects.onReturn = { [storeURL, store = store!] in
            XCTAssertTrue(
                PendingBackupCoordinatorTests.setColumns(
                    "generation=generation+1, next_attempt_at=\(later)", of: id, at: storeURL, serializedBy: store))
        }
    }

    private func restartIdle() async {
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5), sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        await coordinator.start()
    }

    /// The start load could not read one row. A later incomplete load no longer decodes a source either; its last
    /// known "included" state is kept for timing, but it must not let an owed favorite run.
    func testAStaleStateFromAnIncompleteLoadDoesNotAuthorizeAnAction() async throws {
        excludedLater("bad")
        includedLater("k")
        let remote = favoriteFixture("k")
        try setDesired("invalid", of: "bad")
        await restartIdle()
        XCTAssertTrue(setColumns("desired='invalid'", of: "k", at: storeURL))
        XCTAssertTrue(store.setFavoriteIntent(key("k"), favorite: true, at: date))

        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])

        XCTAssertTrue(effects.favorites.isEmpty, "a stale state from an incomplete load is no permission to act")
        XCTAssertEqual(store.actions().filter { $0.key == key("k") && !$0.failed }.count, 1, "the action stays owed")
        try setDesired("excluded", of: "bad")
        XCTAssertTrue(setColumns("desired='included'", of: "k", at: storeURL))
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "again")])
        XCTAssertEqual(effects.favorites, [remote], "after a complete load the action runs")
    }

    /// A source that the incomplete load decoded may still act.
    func testASourceThatAnIncompleteLoadDecodedStillActs() async throws {
        excludedLater("bad")
        includedLater("k")
        try setDesired("invalid", of: "bad")
        await restartIdle()
        let remote = favoriteFixture("k")
        XCTAssertTrue(store.setFavoriteIntent(key("k"), favorite: true, at: date))

        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])

        XCTAssertEqual(effects.favorites, [remote])
    }

    /// While a pass waits for a remote effect, an action request must already see that this pass's due read was
    /// incomplete; the permission of the earlier, complete pass no longer applies.
    func testAnActionDuringAPassUsesThatPassesDueRead() async throws {
        excludedLater("x")
        excludedLater("bad")
        // A known included state, so only the due read of the running pass can hold the favorite.
        includedLater("y")
        let remote = favoriteFixture("y")
        await restartIdle()
        let gate = LookupGate()
        effects.removalGate = gate
        let now = date.timeIntervalSince1970
        XCTAssertTrue(setColumns("next_attempt_at=\(now)", of: "x", at: storeURL))
        XCTAssertTrue(setColumns("desired='invalid', next_attempt_at=\(now)", of: "bad", at: storeURL))
        let running = try XCTUnwrap(coordinator)
        let pass = Task { await running.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")]) }
        guard await gate.entered(within: .seconds(5)) else {
            XCTFail("the queue removal of the running pass never reached the gate")
            _ = await pass.value
            return
        }

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "y")], favorite: true)

        XCTAssertTrue(effects.favorites.isEmpty, "the running pass's incomplete due read already holds the action")
        try setDesired("excluded", of: "bad")
        gate.open()
        _ = await pass.value
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "again")])
        XCTAssertEqual(effects.favorites, [remote], "after a complete read the action runs")
    }

    func testAZeroOrNegativeRetryLimitStillWaitsASecond() async throws {
        excludedLater("bad")
        XCTAssertTrue(
            setColumns("desired='invalid', next_attempt_at=\(date.timeIntervalSince1970)", of: "bad", at: storeURL)
        )
        for limit in [Duration.zero, .seconds(-5)] {
            let delays = DelayLog()
            await coordinator.close()
            // A decode failure stays recorded on the open store; each coordinator starts on a fresh connection.
            try reopenStore()
            coordinator = makeCoordinator(
                checkmarkDuration: .seconds(5), unreadableRetryLimit: limit,
                sleep: { duration in
                    delays.append(duration)
                    if delays.values.count < 3 { return }
                    try await Task.sleep(for: .seconds(3600))
                })
            await coordinator.start()
            let deadline = ContinuousClock.now + .seconds(5)
            while delays.values.count < 3, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(delays.values.prefix(3).count, 3, "\(limit)")
            XCTAssertTrue(delays.values.prefix(3).allSatisfy { $0 >= .seconds(1) }, "limit \(limit): \(delays.values)")
        }
    }

    /// A limit below the first retry delay caps the first wait as well.
    func testARetryLimitBelowTheFirstDelayCapsTheFirstWait() async throws {
        excludedLater("bad")
        XCTAssertTrue(
            setColumns("desired='invalid', next_attempt_at=\(date.timeIntervalSince1970)", of: "bad", at: storeURL)
        )
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5), unreadableRetryLimit: .seconds(30),
            sleep: { duration in
                delays.append(duration)
                try await Task.sleep(for: .seconds(3600))
            })
        await coordinator.start()
        let deadline = ContinuousClock.now + .seconds(5)
        while delays.values.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(delays.values.first, .seconds(30))
    }

    /// The doubling stops at the limit. Near the largest Duration, a doubled wait would overflow; the wait stays at the
    /// limit instead.
    func testABackoffNearTheLargestDurationStaysAtTheLimit() async throws {
        excludedLater("bad")
        XCTAssertTrue(
            setColumns("desired='invalid', next_attempt_at=\(date.timeIntervalSince1970)", of: "bad", at: storeURL)
        )
        // Above half of the largest Duration, so that twice this limit overflows.
        let limit = Duration.seconds(Int64.max) * 10
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5), unreadableRetryDelay: limit, unreadableRetryLimit: limit,
            sleep: { duration in
                guard duration >= .seconds(60) else { return try await Task.sleep(for: .seconds(3600)) }
                delays.append(duration)
                if delays.values.count < 3 { return }
                try await Task.sleep(for: .seconds(3600))
            })
        await coordinator.start()
        let deadline = ContinuousClock.now + .seconds(5)
        while delays.values.count < 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(delays.values.prefix(3), [limit, limit, limit])
    }

    /// A readable row whose retry date already passed does not shorten the wait to a second.
    func testAReadableStateWithAPastRetryDateKeepsTheBackoff() async throws {
        excludedLater("bad")
        includedLater("stuck")
        let now = date.timeIntervalSince1970
        XCTAssertTrue(setColumns("desired='invalid', next_attempt_at=\(now)", of: "bad", at: storeURL))
        // A restore without a Proton photo is never sent, so this readable row stays due with a past date.
        XCTAssertTrue(
            setColumns(
                "needs_queue_sync=0, needs_remote_restore=1, remote_volume_id=NULL, remote_link_id=NULL, "
                    + "next_attempt_at=\(now - 10)", of: "stuck", at: storeURL))
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                delays.append(duration)
                try await Task.sleep(for: .seconds(3600))
            })
        await coordinator.start()
        let deadline = ContinuousClock.now + .seconds(5)
        while delays.values.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(delays.values.first, .seconds(60))
    }

    /// A complete load forgets the state of a source that left the store, so its action may run again.
    func testACompleteLoadForgetsStatesThatLeftTheStore() async throws {
        excludedLater("bad")
        excludedLater("k")
        try setDesired("invalid", of: "bad")
        await restartIdle()
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "DELETE FROM source_state WHERE source_id='k';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        try setDesired("excluded", of: "bad")
        let remote = favoriteFixture("k")
        XCTAssertTrue(store.setFavoriteIntent(key("k"), favorite: true, at: date))

        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])

        XCTAssertEqual(effects.favorites, [remote], "the complete load no longer knows the old exclusion")
    }

    /// The permission of an incomplete due read belongs to its own pass. A source decoded one pass earlier but no
    /// longer due is not decoded in the next incomplete pass, so its action waits.
    func testTheDecodedSourcesOfAnEarlierPassDoNotCarryOver() async throws {
        excludedLater("bad")
        includedLater("y")
        await restartIdle()
        let now = date.timeIntervalSince1970
        XCTAssertTrue(setColumns("desired='invalid', next_attempt_at=\(now)", of: "bad", at: storeURL))
        XCTAssertTrue(setColumns("next_attempt_at=\(now)", of: "y", at: storeURL))
        keepStateAfterReturn("y")
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "first")])
        XCTAssertEqual(effects.returned, [[key("y")]], "the first incomplete pass decoded the source")
        _ = favoriteFixture("y")
        XCTAssertTrue(store.setFavoriteIntent(key("y"), favorite: true, at: date))

        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "second")])

        XCTAssertTrue(effects.favorites.isEmpty, "the next incomplete pass did not decode the source")
    }

    // MARK: - Unreadable source states, round 3 (#770)

    /// An excluded source whose queue sync is due now, with a favorite that waits for it.
    private func excludedWithFavorite(_ id: String) -> PhotoUID {
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: key(id), presentation: nil)], at: date))
        let remote = favoriteFixture(id)
        XCTAssertTrue(store.setFavoriteIntent(key(id), favorite: true, at: date))
        return remote
    }

    /// Breaks the key of a source row, so a keyed read finds nothing while the full reads fail to decode it.
    private func breakKeyWhileItLeavesTheBackup(_ id: String) {
        effects.onRemove = { [storeURL, store = store!] in
            XCTAssertTrue(
                Self.setColumns("source_kind='broken'", of: id, at: storeURL, serializedBy: store))
        }
    }

    private func sourceRows(_ id: String) -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            return -1
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM source_state WHERE source_id='\(id)';"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : -1
    }

    /// The incomplete load and the first due reads decoded the excluded source. While its queue sync runs, its key
    /// stops decoding: the keyed reread finds no row, and the next due read is incomplete. The absent answer is no
    /// permission: the favorite waits, stays owed, and the damaged row stays.
    func testAnAbsentRereadOfADamagedRowAfterAnIncompleteLoadIsNoPermission() async throws {
        excludedLater("bad")
        try setDesired("invalid", of: "bad")
        _ = excludedWithFavorite("k")
        breakKeyWhileItLeavesTheBackup("k")

        await restartIdle()

        XCTAssertEqual(effects.removed, [["k"]], "the queue sync ran while the key broke")
        XCTAssertTrue(effects.favorites.isEmpty, "an absent reread is no permission while a read is incomplete")
        XCTAssertEqual(store.actions().filter { $0.key == key("k") && !$0.failed }.count, 1, "the action stays owed")
        XCTAssertEqual(sourceRows("k"), 1, "the damaged row is still stored")
    }

    /// The same damage after a complete load: the incomplete due read alone already makes the absent answer
    /// unreliable.
    func testAnAbsentRereadOfADamagedRowWhileADueReadIsIncompleteIsNoPermission() async throws {
        _ = excludedWithFavorite("k")
        breakKeyWhileItLeavesTheBackup("k")

        await restartIdle()

        XCTAssertEqual(effects.removed, [["k"]], "the queue sync ran while the key broke")
        XCTAssertTrue(effects.favorites.isEmpty, "an absent reread is no permission while a due read is incomplete")
        XCTAssertEqual(store.actions().filter { $0.key == key("k") && !$0.failed }.count, 1, "the action stays owed")
    }

    /// After an incomplete load that decoded the source, its key stops decoding and a keyed reread finds no row.
    /// The due reads stay complete, because the source owes nothing yet; the incomplete load alone holds the favorite.
    func testAnAbsentRereadAfterAnIncompleteLoadIsNoPermission() async throws {
        excludedLater("bad")
        try setDesired("invalid", of: "bad")
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: key("k"), presentation: nil)], at: date))
        XCTAssertTrue(setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 5000)", of: "k", at: storeURL))
        await restartIdle()
        XCTAssertTrue(setColumns("source_kind='broken'", of: "k", at: storeURL))
        let uid = PhotoUID(localPending: .photoLibrary, identifier: "k")
        let unlisted = await coordinator.removeFromTrashList([uid])
        XCTAssertTrue(unlisted, "the keyed reread answers absent")
        _ = favoriteFixture("k")

        _ = await coordinator.setFavorite([uid], favorite: true)

        XCTAssertTrue(effects.favorites.isEmpty, "an absent reread is no permission after an incomplete load")
        XCTAssertEqual(store.actions().filter { $0.key == key("k") && !$0.failed }.count, 1, "the action stays owed")
    }

    /// Counter-test: after complete reads, a source whose row really left the store reads as absent and acts.
    func testAnAbsentRereadAfterCompleteReadsStillActs() async throws {
        let remote = excludedWithFavorite("k")
        effects.onRemove = { [storeURL] in
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            XCTAssertEqual(
                sqlite3_exec(handle, "DELETE FROM source_state WHERE source_id='k';", nil, nil, nil), SQLITE_OK)
            sqlite3_close(handle)
        }

        await restartIdle()

        XCTAssertEqual(effects.removed, [["k"]])
        XCTAssertEqual(effects.favorites, [remote], "a healthy absent source after complete reads acts")
    }

    /// An action that arrives while a pass waits for a remote effect sees the sources that this pass decoded, not
    /// those of the earlier incomplete pass.
    func testAReentrantActionDoesNotUseTheDecodedSourcesOfAnEarlierPass() async throws {
        excludedLater("bad")
        excludedLater("x")
        includedLater("y")
        await restartIdle()
        let now = date.timeIntervalSince1970
        XCTAssertTrue(setColumns("desired='invalid', next_attempt_at=\(now)", of: "bad", at: storeURL))
        XCTAssertTrue(setColumns("next_attempt_at=\(now)", of: "y", at: storeURL))
        keepStateAfterReturn("y")
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "first")])
        XCTAssertEqual(effects.returned, [[key("y")]], "the first incomplete pass decoded the source")
        let remote = favoriteFixture("y")
        let gate = LookupGate()
        effects.removalGate = gate
        XCTAssertTrue(setColumns("next_attempt_at=\(now)", of: "x", at: storeURL))
        let running = try XCTUnwrap(coordinator)
        let pass = Task { await running.restore([PhotoUID(localPending: .photoLibrary, identifier: "second")]) }
        guard await gate.entered(within: .seconds(5)) else {
            XCTFail("the queue removal of the second pass never reached the gate")
            _ = await pass.value
            return
        }

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "y")], favorite: true)

        XCTAssertTrue(effects.favorites.isEmpty, "the earlier pass's decoded sources are no permission")
        try setDesired("excluded", of: "bad")
        gate.open()
        _ = await pass.value
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "again")])
        XCTAssertEqual(effects.favorites, [remote], "after a complete read the action runs")
    }

    // MARK: - Unreadable handoffs and actions (#770 part 2)

    /// The read of the latest handoff of one source, as `runDueActions`, `scheduleActionTimer` and the delete of an
    /// edit run it.
    private static let latestHandoffRead = "ORDER BY created_at DESC, revision_us DESC LIMIT 1"

    /// Runs one statement through a second SQLite connection and reports whether it changed exactly one row.
    private func change(_ sql: String) -> Bool {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            return false
        }
        defer { sqlite3_close(db) }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK && sqlite3_changes(db) == 1
    }

    /// A coordinator that records every wait it requests. Its first backoff wait (60 s to 30 min) waits for `retry`;
    /// every other wait sleeps for an hour.
    private func restartWithBackoffLog(_ delays: DelayLog, firstRetry retry: OpenGate) async {
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                delays.append(duration)
                if Self.backoffs(delays.values).count == 1, Self.isBackoff(duration) {
                    await retry.wait()
                } else {
                    try await Task.sleep(for: .seconds(3600))
                }
            })
        await coordinator.start()
    }

    private static func isBackoff(_ duration: Duration) -> Bool {
        duration >= .seconds(60) && duration <= .seconds(1800)
    }

    /// The backoff waits among the recorded waits; a healthy wait for a far retry time is longer.
    private static func backoffs(_ waits: [Duration]) -> [Duration] { waits.filter(isBackoff) }

    /// No wait shorter than the first backoff: an unreadable action never retries every second.
    private func assertNoShortWait(_ delays: DelayLog, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(
            delays.values.contains { $0 < .seconds(60) }, "short waits: \(delays.values)", file: file, line: line)
    }

    /// How long exact and negative checks of the recorded waits give a timer task to record. A timer records its wait
    /// when its task starts, after the call that scheduled it returned. A negative check observes only this bounded
    /// window: a wrong timer that registers later is missed (a false pass, never a false failure).
    private static let settleWindow = Duration.milliseconds(300)

    private func settle() async throws {
        try await Task.sleep(for: Self.settleWindow)
    }

    /// The handoff of a pending photo is stored, but its read fails. The favorite neither waits for a handoff event
    /// that never comes nor runs: it stays owed, unchanged, and the reconcile backoff tries again. A second request
    /// meanwhile keeps the wait. Once the read succeeds, the favorite runs and the backoff ends.
    func testAnActionRunsAfterItsHandoffCouldNotBeRead() async throws {
        includedLater("k")
        let remote = favoriteFixture("k")
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        let failure = KeyedReadFailure(matching: Self.latestHandoffRead)
        try failure.install(on: store)
        defer { failure.remove(from: store) }
        let uid = PhotoUID(localPending: .photoLibrary, identifier: "k")

        _ = await coordinator.setFavorite([uid], favorite: true)
        _ = await coordinator.setFavorite([uid], favorite: true)

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        XCTAssertGreaterThan(failure.count, 0)
        XCTAssertTrue(effects.favorites.isEmpty, "an unreadable handoff is no Proton photo to act on")
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "one degraded wait; a second request keeps it")
        assertNoShortWait(delays)
        let owed = store.actions().filter { $0.key == key("k") }
        XCTAssertEqual(owed.count, 1, "the action is neither completed nor removed")
        XCTAssertEqual(owed.first?.attempts, 0)
        XCTAssertEqual(owed.first?.failed, false, "the action is not failed")
        failure.remove(from: store)
        retry.open()
        try await pollWhileFalse { !effects.favorites.isEmpty }
        XCTAssertEqual(effects.favorites, [remote], "the retry reads the handoff and runs the owed action")
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])
        try await settle()
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "after every read succeeds, the backoff ends")
        assertNoShortWait(delays)
    }

    /// The handoff row does not decode. Its favorite is retried by the backoff, not left to an event.
    func testAnActionWhoseHandoffDoesNotDecodeIsRetried() async throws {
        includedLater("k")
        let remote = favoriteFixture("k")
        XCTAssertTrue(change("UPDATE handoff SET kind='broken' WHERE source_id='k';"))
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        XCTAssertTrue(effects.favorites.isEmpty)
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "an undecodable handoff is retried after a minute")
        assertNoShortWait(delays)
        XCTAssertTrue(change("UPDATE handoff SET kind='uploaded' WHERE source_id='k';"))
        retry.open()
        try await pollWhileFalse { !effects.favorites.isEmpty }
        XCTAssertEqual(effects.favorites, [remote])
    }

    /// Counter-test: a source without any handoff still waits for its handoff event, without a timer or a backoff.
    func testAnActionWithoutAHandoffStillWaitsForItsEvent() async throws {
        includedLater("k")
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])
        try await settle()

        XCTAssertTrue(Self.backoffs(delays.values).isEmpty, "a confirmed absent handoff starts no backoff")
        assertNoShortWait(delays)
        XCTAssertTrue(effects.favorites.isEmpty)
        let remote = PhotoUID(volumeID: "vol", nodeID: "link-k")
        recorder.recordHandoff(source: source("k"), revision: revision, remote: remote, kind: .uploaded)
        try await pollWhileFalse { !effects.favorites.isEmpty }
        XCTAssertEqual(effects.favorites, [remote], "the handoff event starts the action")
        retry.open()
    }

    /// Every read of the pending actions fails at start. The owed favorite is retried by the backoff; once the reads
    /// succeed it runs, and the backoff ends.
    func testAnActionRunsAfterTheActionListCouldNotBeRead() async throws {
        includedLater("k")
        let remote = favoriteFixture("k")
        XCTAssertTrue(store.setFavoriteIntent(key("k"), favorite: true, at: date))
        let failure = SourceListFailure(table: "pending_action", untilRemoved: true, transient: true)
        try failure.install(on: store)
        defer { failure.remove(from: store) }
        let delays = DelayLog()
        let retry = OpenGate()

        await restartWithBackoffLog(delays, firstRetry: retry)

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        XCTAssertTrue(failure.denied)
        XCTAssertTrue(effects.favorites.isEmpty)
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "an unreadable action list waits a minute")
        assertNoShortWait(delays)
        failure.remove(from: store)
        retry.open()
        try await pollWhileFalse { !effects.favorites.isEmpty }
        XCTAssertEqual(effects.favorites, [remote])
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])
        try await settle()
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "after every read succeeds, the backoff ends")
        assertNoShortWait(delays)
    }

    /// One action row does not decode. A healthy action runs in the same pass, and the retries stay bounded.
    func testAnUndecodableActionRowDoesNotHoldTheOthers() async throws {
        includedLater("good")
        includedLater("bad")
        let remote = favoriteFixture("good")
        _ = favoriteFixture("bad")
        XCTAssertTrue(store.setFavoriteIntent(key("good"), favorite: true, at: date))
        XCTAssertTrue(store.setFavoriteIntent(key("bad"), favorite: true, at: date))
        XCTAssertTrue(change("UPDATE pending_action SET kind='broken' WHERE source_id='bad';"))
        let delays = DelayLog()
        await coordinator.close()
        coordinator = makeCoordinator(
            checkmarkDuration: .seconds(5),
            sleep: { duration in
                guard duration >= .seconds(1), duration <= .seconds(1800) else {
                    return try await Task.sleep(for: .seconds(3600))
                }
                delays.append(duration)
                if delays.values.count < 2 { return }
                try await Task.sleep(for: .seconds(3600))
            })

        await coordinator.start()

        try await pollWhileFalse { delays.values.count >= 2 }
        XCTAssertEqual(effects.favorites, [remote], "the healthy action runs in the same pass")
        XCTAssertEqual(delays.values.prefix(2), [.seconds(60), .seconds(120)], "the retries back off")
        XCTAssertFalse(delays.values.contains(.seconds(1)), "an undecodable action row never retries every second")
    }

    func testExcludingAnEditNeedsNoHandoffLookupAndKeepsTheEarlierUpload() async throws {
        let journal = try await startPendingEditWithoutHandoff()
        let before = journal.entry(for: source("p"))
        let failure = KeyedReadFailure(matching: Self.latestHandoffRead)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        await coordinator.exclude([key("p").localUID])

        failure.remove(from: store)
        XCTAssertEqual(failure.count, 0, "an exclusion needs no remote lookup")
        let state = try XCTUnwrap(store.sourceState(for: key("p")))
        XCTAssertEqual(state.desired, .excluded, "the delete is stored")
        XCTAssertNil(state.remote)
        XCTAssertEqual(journal.entry(for: source("p")), before)
    }

    /// An album action whose handoff cannot be read is not sent, so a permanent failure of the album write can never
    /// mark it failed.
    func testAnActionWithAnUnreadableHandoffIsNeverFailed() async throws {
        includedLater("k")
        _ = favoriteFixture("k")
        effects.albumResult = .permanentFailure
        await restartIdle()
        let failure = KeyedReadFailure(matching: Self.latestHandoffRead)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        _ = await coordinator.addToAlbum([PhotoUID(localPending: .photoLibrary, identifier: "k")], albumID: "album")
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])

        failure.remove(from: store)
        let owed = store.actions().filter { $0.key == key("k") && $0.kind == .addToAlbum }
        XCTAssertEqual(owed.count, 1)
        XCTAssertEqual(owed.first?.failed, false, "an action with an unreadable handoff is not failed")
        XCTAssertEqual(owed.first?.attempts, 0)
    }

    // MARK: - Unreadable handoffs and actions, round 1 (#770 part 2)

    /// The filtered read of the due actions. Only `runDueActions` runs it.
    private static let dueActionRead = "failed=0 AND next_attempt_at <= ?"

    /// The read of the due actions fails while the full list that schedules the timer still reads. The overdue
    /// favorite must wait for the backoff, never for a one-second timer.
    func testAFailedDueActionReadRetriesWithTheBackoff() async throws {
        includedLater("k")
        let remote = favoriteFixture("k")
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        let failure = KeyedReadFailure(matching: Self.dueActionRead)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        XCTAssertGreaterThan(failure.count, 0)
        XCTAssertTrue(effects.favorites.isEmpty)
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "a failed due read waits for the backoff")
        assertNoShortWait(delays)
        failure.remove(from: store)
        retry.open()
        try await pollWhileFalse { !effects.favorites.isEmpty }
        XCTAssertEqual(effects.favorites, [remote])
    }

    /// Only the handoff read of the dispatch fails; the read that schedules the timer succeeds. The failure the
    /// dispatch saw still counts: the favorite waits for the backoff, not for a one-second timer.
    func testAFailedDispatchHandoffReadIsNotHiddenByTheSchedulingRead() async throws {
        includedLater("k")
        let remote = favoriteFixture("k")
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        let failure = KeyedReadFailure(matching: Self.latestHandoffRead, limit: 1)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        failure.remove(from: store)
        XCTAssertEqual(failure.count, 1, "only the dispatch read failed")
        XCTAssertTrue(effects.favorites.isEmpty)
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)])
        assertNoShortWait(delays)
        retry.open()
        try await pollWhileFalse { !effects.favorites.isEmpty }
        XCTAssertEqual(effects.favorites, [remote])
    }

    /// After an episode, a clean read of a person action outside a reconcile ends the backoff, so the next failure
    /// starts at one minute again.
    func testACleanActionReadOutsideAPassEndsTheBackoff() async throws {
        for id in ["k", "k2", "k3"] {
            includedLater(id)
            _ = favoriteFixture(id)
        }
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        let failure = KeyedReadFailure(matching: Self.latestHandoffRead)
        try failure.install(on: store)
        defer { failure.remove(from: store) }
        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)
        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        failure.remove(from: store)

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k2")], favorite: true)
        XCTAssertEqual(effects.favorites.count, 2, "the clean pass runs both favorites")
        let again = KeyedReadFailure(matching: Self.latestHandoffRead)
        try again.install(on: store)
        defer { again.remove(from: store) }
        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k3")], favorite: true)
        try await pollWhileFalse { Self.backoffs(delays.values).count >= 2 }
        try await settle()
        again.remove(from: store)

        XCTAssertEqual(
            Self.backoffs(delays.values), [.seconds(60), .seconds(60)], "a new failure starts at one minute again")
        assertNoShortWait(delays)
        retry.open()
    }

    func testExcludingAnEditKeepsBothTheHiddenPhotoAndItsCommittedUpload() async throws {
        let journal = try await startPendingEditWithoutHandoff()
        let before = journal.entry(for: source("p"))
        let own = PhotoUID(volumeID: "vol", nodeID: "own-commit")
        let handoff = PendingHandoff(key: key("p"), revision: edit, remote: own, kind: .uploaded, createdAt: date)
        XCTAssertEqual(store.recordHandoff(handoff), .recorded)

        await coordinator.exclude([key("p").localUID])

        XCTAssertTrue(effects.restored.isEmpty)
        let state = try XCTUnwrap(store.sourceState(for: key("p")))
        XCTAssertEqual(state.desired, .excluded)
        XCTAssertFalse(state.needsRemoteTrash)
        XCTAssertNil(state.remote)
        XCTAssertEqual(journal.entry(for: source("p")), before)
        XCTAssertEqual(store.handoffRead(for: key("p"), revision: edit), .readable(handoff))
    }

    /// One due read per pass: the pass that reads the action also runs it, even when a second read of the due
    /// actions in the same pass would fail.
    func testOneDueReadPerPassRunsTheAction() async throws {
        includedLater("k")
        let remote = favoriteFixture("k")
        await restartIdle()
        let failure = KeyedReadFailure(matching: Self.dueActionRead, skip: 1, limit: 1)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)

        failure.remove(from: store)
        XCTAssertEqual(effects.favorites, [remote], "the pass runs the action it read")
        XCTAssertEqual(failure.count, 0, "the pass reads the due actions once")
    }

    /// A transient failure of the latest handoff read retries the favorite through the backoff.
    func testATransientHandoffReadFailureIsRetried() async throws {
        includedLater("k")
        let remote = favoriteFixture("k")
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        let failure = SourceListFailure(table: "handoff", untilRemoved: true, transient: true)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        XCTAssertTrue(failure.denied)
        XCTAssertTrue(effects.favorites.isEmpty)
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)])
        assertNoShortWait(delays)
        failure.remove(from: store)
        retry.open()
        try await pollWhileFalse { !effects.favorites.isEmpty }
        XCTAssertEqual(effects.favorites, [remote])
    }

    /// An action that is due only later has an unreadable handoff. Only the read that schedules the timer sees it;
    /// it still starts the backoff, so the action is not left without any wake-up.
    func testAnUnreadableHandoffOfAnActionDueLaterIsRetried() async throws {
        includedLater("k")
        _ = favoriteFixture("k")
        XCTAssertTrue(store.setFavoriteIntent(key("k"), favorite: true, at: date))
        // Due far later, so its own timer is no backoff wait.
        let later = date.timeIntervalSince1970 + 5000
        XCTAssertTrue(change("UPDATE pending_action SET next_attempt_at=\(later) WHERE source_id='k';"))
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        let failure = KeyedReadFailure(matching: Self.latestHandoffRead)
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        // A pass with no due action: only the read that schedules the timer reads the handoff.
        _ = await coordinator.restore([PhotoUID(localPending: .photoLibrary, identifier: "other")])
        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()

        failure.remove(from: store)
        XCTAssertGreaterThan(failure.count, 0)
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "the unreadable handoff starts the backoff")
        assertNoShortWait(delays)
        retry.open()
    }

    /// An undecodable action row is due only later. Only the full list read sees it; it still starts the backoff.
    func testAnUndecodableActionRowDueLaterIsRetried() async throws {
        includedLater("bad")
        XCTAssertTrue(store.setFavoriteIntent(key("bad"), favorite: true, at: date))
        XCTAssertTrue(
            change(
                "UPDATE pending_action SET kind='broken', next_attempt_at=\(date.timeIntervalSince1970 + 90) "
                    + "WHERE source_id='bad';"))
        let delays = DelayLog()
        let retry = OpenGate()

        await restartWithBackoffLog(delays, firstRetry: retry)

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "the incomplete list starts the backoff")
        assertNoShortWait(delays)
        retry.open()
    }

    /// While a source state cannot be read, a clean read of the actions keeps the wait of that state: it neither ends
    /// the backoff nor doubles it.
    func testACleanActionReadKeepsTheWaitOfAnUnreadableState() async throws {
        excludedLater("bad")
        XCTAssertTrue(
            setColumns("desired='invalid', next_attempt_at=\(date.timeIntervalSince1970)", of: "bad", at: storeURL)
        )
        includedLater("k")
        _ = favoriteFixture("k")
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)

        try await settle()
        XCTAssertTrue(effects.favorites.isEmpty, "the incomplete due read still holds the action (#770 part 1)")
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "the wait of the unreadable state stays")
        assertNoShortWait(delays)
        retry.open()
    }

    // MARK: - Unreadable handoffs and actions, round 2 (#770 part 2)

    /// Runs a call of `runDueActions` with two passes: the first pass sends the favorite of "b" and waits at the gate;
    /// `between` runs while it waits, then a second request makes the call read again.
    private func runTwoPassCall(between: () throws -> Void) async throws {
        let gate = LookupGate()
        effects.favoriteGate = gate
        let running = try XCTUnwrap(coordinator)
        let first = PhotoUID(localPending: .photoLibrary, identifier: "b")
        let call = Task { await running.setFavorite([first], favorite: true) }
        guard await gate.entered(within: .seconds(5)) else {
            XCTFail("the first pass never sent its favorite")
            _ = await call.value
            return
        }
        try between()
        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "a")], favorite: true)
        gate.open()
        _ = await call.value
    }

    /// The first pass of one call cannot read the handoff of "a"; the second pass of the same call reads it and runs
    /// the favorite. The failure of the first pass still counts for this call, so the reads are tried again later.
    func testAFailedHandoffReadOfAnEarlierPassInTheSameCallStillCounts() async throws {
        for id in ["a", "b"] {
            includedLater(id)
            _ = favoriteFixture(id)
        }
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        XCTAssertTrue(change("UPDATE handoff SET kind='broken' WHERE source_id='a';"))
        XCTAssertTrue(store.setFavoriteIntent(key("a"), favorite: true, at: date))

        try await runTwoPassCall {
            XCTAssertTrue(self.change("UPDATE handoff SET kind='uploaded' WHERE source_id='a';"))
        }

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        XCTAssertEqual(Set(effects.favorites.map(\.nodeID)), ["link-a", "link-b"], "the second pass runs the favorite")
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "the failed read of the first pass counts")
        assertNoShortWait(delays)
        retry.open()
    }

    /// The first pass of one call cannot decode a due action; the second pass decodes it. The incomplete read of the
    /// first pass still counts for this call.
    func testAnIncompleteDueReadOfAnEarlierPassInTheSameCallStillCounts() async throws {
        for id in ["a", "b"] {
            includedLater(id)
            _ = favoriteFixture(id)
        }
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        XCTAssertTrue(store.setFavoriteIntent(key("a"), favorite: true, at: date))
        XCTAssertTrue(change("UPDATE pending_action SET kind='broken' WHERE source_id='a';"))

        try await runTwoPassCall {
            XCTAssertTrue(self.change("UPDATE pending_action SET kind='favorite' WHERE source_id='a';"))
        }

        try await pollWhileFalse { !Self.backoffs(delays.values).isEmpty }
        try await settle()
        XCTAssertEqual(Set(effects.favorites.map(\.nodeID)), ["link-a", "link-b"])
        XCTAssertEqual(Self.backoffs(delays.values), [.seconds(60)], "the incomplete read of the first pass counts")
        assertNoShortWait(delays)
        retry.open()
    }

    /// Outside an episode, a clean action read leaves a healthy reconcile timer as it is.
    func testACleanActionReadDoesNotRescheduleAHealthyTimer() async throws {
        includedLater("k")
        let remote = favoriteFixture("k")
        let delays = DelayLog()
        let retry = OpenGate()
        await restartWithBackoffLog(delays, firstRetry: retry)
        try await pollWhileFalse { delays.values.contains(.seconds(5000)) }

        _ = await coordinator.setFavorite([PhotoUID(localPending: .photoLibrary, identifier: "k")], favorite: true)
        try await settle()

        XCTAssertEqual(effects.favorites, [remote])
        XCTAssertEqual(delays.values.filter { $0 == .seconds(5000) }.count, 1, "the healthy timer is not set again")
        XCTAssertTrue(Self.backoffs(delays.values).isEmpty)
        retry.open()
    }

    private func setDesired(_ value: String, of id: String) throws {
        XCTAssertTrue(setColumns("desired='\(value)'", of: id, at: storeURL))
    }

    @discardableResult
    private func setColumns(_ assignments: String, of id: String, at url: URL) -> Bool {
        Self.setColumns(assignments, of: id, at: url, serializedBy: store)
    }

    /// Waits for the store connection's lock before writing a deliberate fault through a second connection.
    @discardableResult
    private static func setColumns(
        _ assignments: String, of id: String, at url: URL, serializedBy store: PendingBackupManifestStore
    ) -> Bool {
        guard let connection = try? storeConnection(store) else { return false }
        return connection.withLock {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db = handle else {
                sqlite3_close(handle)
                return false
            }
            defer { sqlite3_close(db) }
            return sqlite3_exec(db, "UPDATE source_state SET \(assignments) WHERE source_id='\(id)';", nil, nil, nil)
                == SQLITE_OK && sqlite3_changes(db) == 1
        }
    }

    /// A decode failure stays recorded for the open connection; a repair is seen after a reopen.
    private func reopenStore() throws {
        recorder.finish()
        store.close()
        let url = directory.appendingPathComponent(PendingBackupManifestStore.databaseFileName)
        store = try XCTUnwrap(PendingBackupManifestStore(url: url))
        recorder = PendingBackupEventRecorder(
            store: store, replacementLedger: .shared(accountDataDirectory: directory), now: { [date] in date })
    }

    /// Interrupts every read whose SQL contains `fragment` on the store's own connection, as a failing disk read would.
    /// The default is the keyed read of a source state.
    private final class KeyedReadFailure: @unchecked Sendable {
        private let lock = NSLock()
        private var interrupted = 0
        private let fragment: String
        private let armAfter: String?
        private var armed: Bool
        private var skip: Int
        private var limit: Int
        var count: Int { lock.withLock { interrupted } }

        /// Lets the first `skip` matching reads pass, then interrupts at most `limit` of them.
        init(
            matching fragment: String = "FROM source_state WHERE source_kind=? AND source_id=?", skip: Int = 0,
            limit: Int = .max, armAfter: String? = nil
        ) {
            self.fragment = fragment
            self.armAfter = armAfter
            self.armed = armAfter == nil
            self.skip = skip
            self.limit = limit
        }

        func install(on store: PendingBackupManifestStore) throws {
            let connection = try storeConnection(store)
            connection.withLock {
                _ = sqlite3_trace_v2(
                    connection.database, UInt32(SQLITE_TRACE_STMT),
                    { _, context, pointer, _ in
                        guard let context, let pointer else { return 0 }
                        let statement = OpaquePointer(pointer)
                        let failure = Unmanaged<KeyedReadFailure>.fromOpaque(context).takeUnretainedValue()
                        guard let sql = sqlite3_sql(statement).map({ String(cString: $0) }) else { return 0 }
                        if let armAfter = failure.armAfter, sql.contains(armAfter) {
                            failure.lock.withLock { failure.armed = true }
                        }
                        guard sql.contains(failure.fragment) else { return 0 }
                        let interrupts = failure.lock.withLock { () -> Bool in
                            guard failure.armed else { return false }
                            if failure.skip > 0 {
                                failure.skip -= 1
                                return false
                            }
                            guard failure.limit > 0 else { return false }
                            failure.limit -= 1
                            failure.interrupted += 1
                            return true
                        }
                        if interrupts { sqlite3_interrupt(sqlite3_db_handle(statement)) }
                        return 0
                    }, Unmanaged.passUnretained(self).toOpaque())
            }
        }

        func remove(from store: PendingBackupManifestStore) {
            guard let connection = try? storeConnection(store) else { return }
            connection.withLock { _ = sqlite3_trace_v2(connection.database, 0, nil, nil) }
        }

        /// Matching reads answer again from now on, as a recovered disk would: the remaining
        /// budget drops to zero, so no read is interrupted again.
        func recover() {
            lock.withLock { limit = 0 }
        }
    }

    /// Fails the selected SQL operation, once or until removal. Transient recovery tests use SQLITE_INTERRUPT;
    /// the default SQLITE_AUTH is a lasting failure and never claims that removing the fault recovers the connection.
    private final class SourceListFailure: @unchecked Sendable {
        private let lock = NSLock()
        private var authorization: SQLiteAuthorization?
        private var done = false
        private let table: String
        private let untilRemoved: Bool
        private let action: Int32
        private let column: String?
        private let transient: Bool
        private var interruptNextOperation = false
        var denied: Bool { lock.withLock { done } }

        init(
            table: String = "source_state", untilRemoved: Bool = false,
            action: Int32 = SQLITE_READ, column: String? = nil, transient: Bool = false
        ) {
            self.table = table
            self.untilRemoved = untilRemoved
            self.action = action
            self.column = column
            self.transient = transient
        }

        func install(on store: PendingBackupManifestStore) throws {
            let connection = try storeConnection(store)
            connection.withLock {
                if transient {
                    sqlite3_progress_handler(
                        connection.database, 1,
                        { context in
                            guard let context else { return 0 }
                            let failure = Unmanaged<SourceListFailure>.fromOpaque(context).takeUnretainedValue()
                            return failure.lock.withLock {
                                guard failure.interruptNextOperation else { return 0 }
                                failure.interruptNextOperation = false
                                failure.done = true
                                return 1
                            }
                        }, Unmanaged.passUnretained(self).toOpaque())
                }
                authorization = SQLiteAuthorization(onLockedConnection: connection) {
                    [unowned self] action, table, column in
                    guard action == self.action, table == self.table,
                        self.column == nil || column == self.column
                    else { return SQLITE_OK }
                    return self.lock.withLock {
                        guard !self.done || self.untilRemoved else { return SQLITE_OK }
                        if self.transient {
                            self.interruptNextOperation = true
                            return SQLITE_OK
                        }
                        self.done = true
                        return SQLITE_DENY
                    }
                }
            }
        }

        func remove(from store: PendingBackupManifestStore) {
            guard let connection = try? storeConnection(store) else { return }
            connection.withLock {
                SQLiteAuthorization.remove(authorization, fromLockedConnection: connection)
                if transient {
                    sqlite3_progress_handler(connection.database, 0, nil, nil)
                    XCTAssertTrue(
                        connection.failuresAreTransient, "the recovery fixture must not inject lasting errors")
                }
                authorization = nil
            }
        }
    }

    private final class DelayLog: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Duration] = []
        var values: [Duration] { lock.withLock { recorded } }
        func append(_ duration: Duration) { lock.withLock { recorded.append(duration) } }
    }
}

/// Holds every waiter until `open()`; afterwards `wait()` returns at once.
final class OpenGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
    }

    func open() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            defer { waiters.removeAll() }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }
}

private final class FakePendingMetadata: PendingSourceMetadataProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [PendingSourceKey: PendingPresentationMetadata] = [:]
    private var requested = Set<PendingSourceKey>()
    private var readCounts: [PendingSourceKey: Int] = [:]
    private var gate: (@Sendable () async -> Void)?

    /// Runs after a read took its answer and before it returns.
    var fetchGate: (@Sendable () async -> Void)? {
        get { lock.withLock { gate } }
        set { lock.withLock { gate = newValue } }
    }

    func reads(of key: PendingSourceKey) -> Int {
        lock.withLock { readCounts[key, default: 0] }
    }

    func wasRequested(_ key: PendingSourceKey) -> Bool {
        lock.withLock { requested.contains(key) }
    }

    func set(_ key: PendingSourceKey, _ value: PendingPresentationMetadata) {
        lock.withLock { values[key] = value }
    }

    func remove(_ key: PendingSourceKey) {
        _ = lock.withLock { values.removeValue(forKey: key) }
    }

    func metadata(for keys: [PendingSourceKey]) async -> [PendingSourceKey: PendingPresentationMetadata] {
        let (answer, gate) = lock.withLock {
            requested.formUnion(keys)
            for key in Set(keys) { readCounts[key, default: 0] += 1 }
            return (values.filter { keys.contains($0.key) }, gate)
        }
        await gate?()
        return answer
    }
}

private final class FakePendingEffects: PendingBackupEffects, @unchecked Sendable {
    private let lock = NSLock()
    private var _removed: [[String]] = []
    private var _returned: [[PendingSourceKey]] = []
    private var _restored: [[PhotoUID]] = []
    private var _favorites: [PhotoUID] = []
    private var _favoriteValues: [Bool] = []
    private var _removeSucceeds = true
    private var _albumResult = PendingEffectResult.done
    private var _favoriteResult = PendingEffectResult.done
    private var _volumeID: String? = "photos-volume"
    private var _restoreRetry = Set<PhotoUID>()
    private var _order: [String] = []

    var order: [String] { lock.withLock { _order } }

    var removed: [[String]] { lock.withLock { _removed } }
    var returned: [[PendingSourceKey]] { lock.withLock { _returned } }
    var restored: [[PhotoUID]] { lock.withLock { _restored } }
    var favorites: [PhotoUID] { lock.withLock { _favorites } }
    var favoriteValues: [Bool] { lock.withLock { _favoriteValues } }
    var removeSucceeds: Bool {
        get { lock.withLock { _removeSucceeds } }
        set { lock.withLock { _removeSucceeds = newValue } }
    }
    var albumResult: PendingEffectResult {
        get { lock.withLock { _albumResult } }
        set { lock.withLock { _albumResult = newValue } }
    }
    var favoriteResult: PendingEffectResult {
        get { lock.withLock { _favoriteResult } }
        set { lock.withLock { _favoriteResult = newValue } }
    }
    var volumeID: String? {
        get { lock.withLock { _volumeID } }
        set { lock.withLock { _volumeID = newValue } }
    }
    var restoreRetry: Set<PhotoUID> {
        get { lock.withLock { _restoreRetry } }
        set { lock.withLock { _restoreRetry = newValue } }
    }
    var removalGate: LookupGate? {
        get { lock.withLock { _removalGate } }
        set { lock.withLock { _removalGate = newValue } }
    }
    private var _removalGate: LookupGate?

    /// Runs once during the next removal from the backup, before the coordinator records its result.
    var onRemove: (@Sendable () -> Void)? {
        get { lock.withLock { _onRemove } }
        set { lock.withLock { _onRemove = newValue } }
    }
    private var _onRemove: (@Sendable () -> Void)?

    func removeFromBackup(kind: UploadSourceIdentity.Kind, identifiers: [String]) async -> Bool {
        let (hook, succeeds) = lock.withLock {
            _removed.append(identifiers.sorted())
            defer { _onRemove = nil }
            return (_onRemove, _removeSucceeds)
        }
        await removalGate?.pass()
        hook?()
        return succeeds
    }

    /// Runs once during the next return to the backup, before the coordinator records its result.
    var onReturn: (@Sendable () -> Void)? {
        get { lock.withLock { _onReturn } }
        set { lock.withLock { _onReturn = newValue } }
    }
    private var _onReturn: (@Sendable () -> Void)?

    func returnToBackup(_ keys: [PendingSourceKey]) async -> Set<PendingSourceKey> {
        let hook = lock.withLock {
            _returned.append(keys.sorted())
            _order.append("return")
            defer { _onReturn = nil }
            return _onReturn
        }
        hook?()
        return Set(keys)
    }

    var typedReturnOverride: [PendingSourceKey: PendingBackupReturnOutcome]? {
        get { lock.withLock { _typedReturnOverride } }
        set { lock.withLock { _typedReturnOverride = newValue } }
    }
    private var _typedReturnOverride: [PendingSourceKey: PendingBackupReturnOutcome]?

    func returnToBackup(_ states: [PendingSourceState]) async -> [PendingSourceKey: PendingBackupReturnOutcome] {
        let returned = await returnToBackup(states.map(\.key))
        if let override = typedReturnOverride { return override }
        return Dictionary(
            uniqueKeysWithValues: states.map { ($0.key, returned.contains($0.key) ? .completed : .unreadable) })
    }

    /// Runs once at the next volume lookup.
    var onVolumeLookup: (@Sendable () -> Void)? {
        get { lock.withLock { _onVolumeLookup } }
        set { lock.withLock { _onVolumeLookup = newValue } }
    }
    private var _onVolumeLookup: (@Sendable () -> Void)?

    private var _rechecked: [PendingBackupRecheck] = []
    private var _recheckOutcome = PendingBackupRecheckOutcome.reopened
    var rechecked: [PendingBackupRecheck] { lock.withLock { _rechecked } }
    /// The answer of every later recheck.
    var recheckOutcome: PendingBackupRecheckOutcome {
        get { lock.withLock { _recheckOutcome } }
        set { lock.withLock { _recheckOutcome = newValue } }
    }

    /// Holds the next recheck until the gate opens.
    var recheckGate: LookupGate? {
        get { lock.withLock { _recheckGate } }
        set { lock.withLock { _recheckGate = newValue } }
    }
    private var _recheckGate: LookupGate?

    func recheckBackup(_ requests: [PendingBackupRecheck]) async -> [PendingSourceKey: PendingBackupRecheckOutcome] {
        let outcomes = lock.withLock {
            _rechecked += requests
            return Dictionary(uniqueKeysWithValues: requests.map { ($0.key, _recheckOutcome) })
        }
        await recheckGate?.pass()
        return outcomes
    }

    func photosVolumeID() async -> String? {
        let hook = lock.withLock {
            defer { _onVolumeLookup = nil }
            return _onVolumeLookup
        }
        hook?()
        return volumeID
    }

    var restoreGate: LookupGate? {
        get { lock.withLock { _restoreGate } }
        set { lock.withLock { _restoreGate = newValue } }
    }
    private var _restoreGate: LookupGate?

    func restoreRemote(_ uids: [PhotoUID]) async -> PendingBatchEffectResult {
        await restoreGate?.pass()
        return lock.withLock {
            _restored.append(uids)
            _order.append("restore")
            return PendingBatchEffectResult(retry: _restoreRetry.intersection(uids))
        }
    }

    /// Holds the next favorite request until the gate opens.
    var favoriteGate: LookupGate? {
        get { lock.withLock { _favoriteGate } }
        set { lock.withLock { _favoriteGate = newValue } }
    }
    var albumGate: LookupGate? {
        get { lock.withLock { _albumGate } }
        set { lock.withLock { _albumGate = newValue } }
    }
    private var _favoriteGate: LookupGate?
    private var _albumGate: LookupGate?

    func setFavorite(_ uid: PhotoUID, favorite: Bool) async -> PendingEffectResult {
        await favoriteGate?.pass()
        return lock.withLock {
            _favorites.append(uid)
            _favoriteValues.append(favorite)
            return _favoriteResult
        }
    }

    func addToAlbum(_ uid: PhotoUID, albumID: String) async -> PendingEffectResult {
        await albumGate?.pass()
        return lock.withLock { _albumResult }
    }
}

private actor PendingMembershipSleepGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private final class CountingPendingQueue: UploadBackupSyncQueueObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var aggregates = 0
    private var unsettled = 0
    private var observer: (@Sendable (UploadBackupSyncQueueChange) -> Void)?
    var unsettledReads: Int { lock.withLock { unsettled } }
    var aggregateReads: Int { lock.withLock { aggregates } }
    private let pending: [UploadBackupQueueRowState]
    var sourceReads: Int { lock.withLock { reads } }

    init(count: Int, date: Date) {
        pending = (0..<count).map { index in
            UploadBackupQueueRowState(
                source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "queued-\(index)"),
                revision: UploadBackupRevision(rawValue: 1), state: .queuedForUpload,
                originalFilename: "photo.heic", updatedAt: date)
        }
    }

    func setChangeObserver(_ observer: (@Sendable (UploadBackupSyncQueueChange) -> Void)?) {
        lock.withLock { self.observer = observer }
    }
    func notifyAll() {
        let callback = lock.withLock { observer }
        callback?(.all)
    }
    func decisionUnsettledRows() throws -> [UploadBackupQueueRowState] {
        lock.withLock { unsettled += 1 }
        return pending
    }
    func backedUpRevisions(kind: UploadSourceIdentity.Kind) -> [String: UploadBackupRevision] {
        lock.withLock { aggregates += 1 }
        return [:]
    }
    func decisionRows(
        kind: UploadSourceIdentity.Kind, identifiers: Set<String>
    ) throws -> [UploadBackupQueueRowState] {
        lock.withLock { reads += identifiers.count }
        return pending.filter { identifiers.contains($0.source.identifier) }
    }
}

/// Holds the first related-files lookup until the test opens the gate; later lookups pass.
private final class LookupGate: @unchecked Sendable {
    private let lock = NSLock()
    private var holds = 1
    private var reached = false
    private let enteredStream: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let openStream: AsyncStream<Void>
    private let openContinuation: AsyncStream<Void>.Continuation

    init() {
        (enteredStream, enteredContinuation) = AsyncStream.makeStream(of: Void.self)
        (openStream, openContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    func pass() async {
        let held = lock.withLock { () -> Bool in
            defer { holds -= 1 }
            if holds > 0 { reached = true }
            return holds > 0
        }
        guard held else { return }
        enteredContinuation.yield()
        for await _ in openStream { return }
    }

    /// Returns once the held lookup waits at the gate.
    func entered() async {
        for await _ in enteredStream { return }
    }

    /// Returns whether the held lookup reached the gate within `limit`. On a timeout the gate opens, so the held
    /// work and the test can finish.
    func entered(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !lock.withLock({ reached }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard lock.withLock({ reached }) else {
            open()
            return false
        }
        return true
    }

    func open() {
        openContinuation.finish()
    }
}

private final class CountingPendingJournal: EditReplacementJournaling, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var reads: Int { lock.withLock { count } }
    func entry(for source: UploadSourceIdentity) -> EditReplacementJournalEntry {
        lock.withLock { count += 1 }
        return EditReplacementJournalEntry()
    }
    func recordDeletionDecision(
        _ choice: EditReplacementDeletionChoice, revisions: [UploadBackupRevision], for source: UploadSourceIdentity
    ) throws -> DeletionDecisionIntent { DeletionDecisionIntent(revisions: revisions) }
    func pendingDeletionDecisionSources() -> [StoreLookup<UploadSourceIdentity>] { [] }
    func pendingDeletionDecision(for source: UploadSourceIdentity) throws -> [DeletionDecisionRow] { [] }
    func settleDeletionDecision(id: UUID, for source: UploadSourceIdentity) throws {}
    func backUpAgain(revision: UploadBackupRevision, for source: UploadSourceIdentity) throws {}
    func startDeletionCheck(at date: Date, for source: UploadSourceIdentity) throws {}
    func clearDeletionCheck(for source: UploadSourceIdentity) throws {}
    func clearDeletionChoice(for source: UploadSourceIdentity) throws {}
    func restoreDeletionChoice(
        _ previous: EditReplacementDeletionChoice, ifStill written: EditReplacementDeletionChoice,
        for source: UploadSourceIdentity
    ) throws {}
    func addSuperseded(_ uid: PhotoUID, for source: UploadSourceIdentity) throws {}
    func addRemoteSuperseded(_ uid: PhotoUID, for source: UploadSourceIdentity) throws {}
    func addProven(_ nodeID: String, inherited: [String], for source: UploadSourceIdentity) throws {}
    func clearRetireIntent(_ nodeIDs: Set<String>, for source: UploadSourceIdentity) throws {}
    func settle(_ nodeIDs: Set<String>, related: Set<String>, trashed: Bool, for source: UploadSourceIdentity) throws {}
    func settleGone(_ nodeIDs: Set<String>, for source: UploadSourceIdentity) throws {}
    func recordUpload(edited: Bool, for source: UploadSourceIdentity) throws {}
    func unretire(_ nodeIDs: Set<String>, for source: UploadSourceIdentity) throws {}
    func supersededSourceIdentifiers() -> Set<String> { [] }
    func namesAnyLink(_ linkIDs: Set<String>) -> Bool { true }
}

extension PendingBackupCoordinatorTests {
    func testIncompleteRestoreChecksBackOffAndStopUntilRestartOrAnExplicitRestore() async throws {
        for resume in ["restart", "explicit restore"] {
            await coordinator.close()
            let id = "bounded-compound-\(resume)"
            let sourceKey = key(id)
            let remote = PhotoUID(volumeID: "vol", nodeID: id)
            let clock = ResultWriteClock(date)
            enqueue(id, state: .completed)
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(key: sourceKey, revision: revision, remote: remote, kind: .uploaded, createdAt: date)
                ),
                .recorded)
            try store.seedLegacy(sourceKey, .removed(remote), at: date, queue: false)
            let relations = FakeChecker()
            relations.linkVisibilityByID[remote.nodeID] = .init(isActive: true, mainPhotoLinkID: nil)
            effects = FakePendingEffects()
            effects.typedReturnOverride = [sourceKey: .waiting(until: date)]
            coordinator = makeCoordinator(relations: relations, clock: clock)
            await coordinator.start()
            _ = await coordinator.restoreSources(ofRemote: [remote])

            for (index, delay) in [60, 300, 900].enumerated() {
                XCTAssertEqual(effects.returned.filter { $0 == [sourceKey] }.count, index + 1)
                let retained = try XCTUnwrap(store.sourceState(for: sourceKey))
                XCTAssertTrue(retained.needsQueueSync)
                XCTAssertEqual(retained.remote, remote)
                XCTAssertEqual(retained.attempts, 0)
                XCTAssertEqual(retained.nextAttemptAt, clock.now.addingTimeInterval(Double(delay)))
                clock.advance(by: .seconds(delay))
                if index < 2 {
                    // An unrelated trigger joins a real reconcile but must not reset this source's ceiling.
                    _ = await coordinator.restoreSources(ofRemote: [.init(volumeID: "vol", nodeID: "unrelated")])
                }
            }
            let reads = relations.linkVisibilityCallCount
            _ = await coordinator.restoreSources(ofRemote: [.init(volumeID: "vol", nodeID: "unrelated")])
            XCTAssertEqual(
                effects.returned.filter { $0 == [sourceKey] }.count, 3, "The session ceiling stops effect calls")
            XCTAssertEqual(relations.linkVisibilityCallCount, reads, "The ceiling stops even the preceding fresh read")
            let paused = try XCTUnwrap(store.sourceState(for: sourceKey))
            XCTAssertTrue(paused.needsQueueSync)
            XCTAssertEqual(paused.remote, remote)
            XCTAssertEqual(paused.attempts, 0)
            XCTAssertTrue(effects.restored.isEmpty)

            effects.typedReturnOverride = [sourceKey: .completed]
            clock.advance(by: .seconds(1))
            if resume == "restart" {
                await coordinator.close()
                coordinator = makeCoordinator(relations: relations, clock: clock)
                await coordinator.start()
            } else {
                let completed = await coordinator.restoreSources(ofRemote: [remote])
                XCTAssertEqual(completed.outcomes[sourceKey], .completed)
            }
            XCTAssertNil(store.sourceState(for: sourceKey), "Fresh successful proof can retire the retained duty")
            XCTAssertEqual(effects.returned.filter { $0 == [sourceKey] }.count, 4)
        }
    }

    func testFailedRestoreReadsUseTheSameGrowingWaitsBeforeTheCeiling() async throws {
        await coordinator.close()
        let id = "offline-restore-check"
        let sourceKey = key(id)
        let remote = PhotoUID(volumeID: "vol", nodeID: id)
        let clock = ResultWriteClock(date)
        enqueue(id, state: .completed)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(key: sourceKey, revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .recorded)
        try store.seedLegacy(sourceKey, .removed(remote), at: date, queue: false)
        // No visibility entry: every fresh read fails, as it does offline.
        let relations = FakeChecker()
        effects = FakePendingEffects()
        coordinator = makeCoordinator(relations: relations, clock: clock)
        await coordinator.start()
        _ = await coordinator.restoreSources(ofRemote: [remote])

        for (index, delay) in [60, 300, 900].enumerated() {
            XCTAssertEqual(relations.linkVisibilityCallCount, index + 1, "One fresh read per automatic check")
            let retained = try XCTUnwrap(store.sourceState(for: sourceKey))
            XCTAssertTrue(retained.needsQueueSync)
            XCTAssertEqual(retained.remote, remote)
            XCTAssertEqual(retained.attempts, 0)
            XCTAssertEqual(
                retained.nextAttemptAt, clock.now.addingTimeInterval(Double(delay)),
                "Check \(index + 1) waits \(delay) seconds")
            clock.advance(by: .seconds(delay))
            _ = await coordinator.restoreSources(ofRemote: [.init(volumeID: "vol", nodeID: "unrelated")])
        }
        XCTAssertEqual(relations.linkVisibilityCallCount, 3, "The ceiling stops a fourth automatic read")
        XCTAssertTrue(effects.returned.isEmpty, "A failed read never reaches the typed effect")
        XCTAssertTrue(effects.restored.isEmpty)
    }

    func testARestoreCheckTreatsTheTrashOfAPhotoAnEditReplacedAsDone() async throws {
        for replacement in [
            "none", "unretired", "retired", "retire intent", "intent during the read", "intent during the final read",
        ] {
            await coordinator.close()
            let id = "edit-replaced-restore-\(replacement.replacingOccurrences(of: " ", with: "-"))"
            let sourceKey = key(id)
            let remote = PhotoUID(volumeID: "vol", nodeID: id)
            enqueue(id, state: .completed)
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(key: sourceKey, revision: revision, remote: remote, kind: .uploaded, createdAt: date)
                ),
                .recorded)
            try store.seedLegacy(sourceKey, .removed(remote), at: date, queue: false)
            // After the Restore the photo is in the Proton trash again.
            let relations = FakeChecker()
            relations.linkVisibilityByID[remote.nodeID] = .init(
                isActive: false, mainPhotoLinkID: nil, trashTime: 1_750_000_001)
            let journal = try XCTUnwrap(EditReplacementJournalFileStore.shared(accountDataDirectory: directory))
            let photo = source(id)
            switch replacement {
            case "retired", "retire intent", "unretired":
                try journal.addSuperseded(remote, for: photo)
                try journal.seedRetireIntent([remote.nodeID: []], for: photo)
                if replacement != "retire intent" {
                    try journal.settle([remote.nodeID], related: [], trashed: true, for: photo)
                }
                // The person restored the replaced photo: it is in the library again by choice.
                if replacement == "unretired" { try journal.unretire([remote.nodeID], for: photo) }
            case "intent during the read":
                // The edit replacement writes its intent and trashes the photo while the fresh read runs.
                relations.linkVisibilityByID[remote.nodeID] = .init(isActive: true, mainPhotoLinkID: nil)
                relations.onVisibilityLookup = { [relations] in
                    try? journal.addSuperseded(remote, for: photo)
                    try? journal.seedRetireIntent([remote.nodeID: []], for: photo)
                    relations.linkVisibilityByID[remote.nodeID] = .init(
                        isActive: false, mainPhotoLinkID: nil, trashTime: 1_750_000_002)
                }
            case "intent during the final read":
                // The compound is complete at the first read; the replacement trashes the photo before the final read.
                relations.linkVisibilityByID[remote.nodeID] = .init(isActive: true, mainPhotoLinkID: nil)
                let reads = AppliedTrashReadCount()
                relations.onVisibilityLookup = { [relations] in
                    guard reads.next() == 2 else { return }
                    try? journal.addSuperseded(remote, for: photo)
                    try? journal.seedRetireIntent([remote.nodeID: []], for: photo)
                    relations.linkVisibilityByID[remote.nodeID] = .init(
                        isActive: false, mainPhotoLinkID: nil, trashTime: 1_750_000_002)
                }
            default: break
            }
            effects = FakePendingEffects()
            if replacement == "intent during the final read" { effects.typedReturnOverride = [sourceKey: .completed] }
            coordinator = makeCoordinator(replacementJournal: journal, relations: relations)
            await coordinator.start()

            let result = await coordinator.restoreSources(ofRemote: [remote])

            relations.onVisibilityLookup = nil
            if replacement == "none" || replacement == "unretired" {
                XCTAssertEqual(effects.restored, [[remote]], "\(replacement): a late trash gets its compensation")
                XCTAssertNotNil(store.sourceState(for: sourceKey))
                continue
            }
            XCTAssertTrue(effects.restored.isEmpty, "\(replacement): the edit's trash of the old photo stands")
            if replacement == "intent during the final read" {
                XCTAssertEqual(
                    effects.returned, [[sourceKey]], "The race reached the final read after a complete compound")
            } else {
                XCTAssertTrue(effects.returned.isEmpty, "\(replacement): the newer version already backed up")
            }
            XCTAssertEqual(result.outcomes[sourceKey], .completed, replacement)
            XCTAssertNil(store.sourceState(for: sourceKey), "\(replacement): the Restore duty is done")
        }
    }

    private struct LookupArmedRestoreResolver: BackupResourceResolving {
        let resource: BackupResolvedResource
        let arm: @Sendable () async -> Void

        func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
            await arm()
            return resource
        }
    }

    func testRevokedRestoreAdoptionCannotCreateARunnerHandoffOrRemoteTrash() async throws {
        for exactFallback in [false, true] {
            await coordinator.close()
            let id = exactFallback ? "revoked-exact" : "revoked-manifest"
            let target = source(id)
            let targetKey = key(id)
            let date = self.date
            let pending = try XCTUnwrap(store)
            let manifest = try XCTUnwrap(
                UploadIdentityManifestStore(url: directory.appendingPathComponent("\(id)-identities.sqlite")))
            defer { manifest.close() }
            let state = try XCTUnwrap(
                UploadBackupStateManifestStore(url: directory.appendingPathComponent("\(id)-backup.sqlite")))
            defer { state.close() }
            let checker = FakeChecker()
            let pipeline = UploadDedupePipeline(store: manifest, checker: checker, now: { date })
            let digest = Data(repeating: 0xCA, count: 20)
            let hex = UploadContentSHA1.hexString(digest: digest)
            let descriptor = UploadResourceDescriptor(
                source: target, fileURL: directory.appendingPathComponent(id), filename: "\(id).heic",
                fileSize: 20, modificationDate: date, precomputedSHA1Digest: digest, backupRevision: revision)
            let before = UploadIdentityRecord(
                source: target, filename: descriptor.filename, correctedName: descriptor.filename,
                fileSize: 20, modificationDate: date, sha1Hex: hex,
                nameHash: "nh(\(descriptor.filename))", contentHash: "ch(\(hex))", hashKeyEpoch: "epoch-1",
                updatedAt: date)
            XCTAssertTrue(manifest.upsert(before))
            if exactFallback {
                checker.exactActiveDuplicates = [.init(volumeID: "vol", nodeID: "foreign-donor")]
            } else {
                var donor = before
                donor.source = source("donor-\(id)")
                donor.remoteVolumeID = "vol"
                donor.remoteLinkID = "foreign-donor"
                donor.outcome = UploadIdentityManifestStore.Outcome.uploaded.rawValue
                XCTAssertTrue(manifest.upsert(donor))
            }
            checker.linkVisibilityByID["foreign-donor"] = .init(isActive: true, mainPhotoLinkID: nil)
            let context = UploadRestoredCompoundContext(
                source: target, revision: revision, generation: 2,
                confirmedRemote: .init(volumeID: "vol", nodeID: "confirmed"))
            try await pipeline.prepareRestoredCompound(context, isCurrent: { true })
            let reached = AppliedTrashReadCount()
            let revoke: @Sendable () async -> Void = {
                _ = reached.next()
                XCTAssertNotNil(pending.exclude([.init(key: targetKey, presentation: nil)], at: date))
                await pipeline.endRestoredCompound(context)
            }
            let candidate = UploadBackupAssetCandidate(
                snapshot: .init(source: target, revision: revision, resourceCount: 1),
                originalFilename: descriptor.filename, byteCount: 20)
            let resolver = LookupArmedRestoreResolver(
                resource: .init(
                    candidate: candidate, descriptor: descriptor, mediaType: "image/heic", captureDate: date),
                arm: {
                    // Arm after the real runner primes, so the suspended lookup belongs to resolve itself.
                    await pipeline.invalidateCachedRemoteState()
                    if exactFallback {
                        checker.findError = UploadError.backend("Detailed lookup unavailable")
                        checker.exactLookupGate = revoke
                    } else {
                        checker.nameLookupGate = revoke
                    }
                })
            enqueue(id, state: .queuedForUpload)
            let uploader = MockUploader()
            let clock = BackupTestClock(start: date)
            let runner = BackupSyncRunner(
                queue: queue, preflight: UploadBackupPreflightIndex(store: state), resolver: resolver,
                identityResolver: pipeline, uploader: uploader,
                configuration: .init(throttle: .init(baseConcurrency: 1)), clock: clock,
                events: recorder, now: { clock.now })
            _ = await runner.runUntilDrained(mode: .eligibleOnly)
            await runner.stop()

            XCTAssertEqual(reached.count, 1, "The real runner must reach exactly the gated adoption lookup")
            XCTAssertEqual(manifest.record(for: target), before, "Revocation cannot write a donor identity")
            XCTAssertTrue(
                store.latestHandoffs(for: [targetKey]).isEmpty, "No donor handoff may reach the pending store")
            let excluded = try XCTUnwrap(store.sourceState(for: targetKey))
            XCTAssertEqual(excluded.desired, .excluded)
            XCTAssertNil(excluded.remote)
            XCTAssertFalse(excluded.needsRemoteTrash)
            XCTAssertTrue(uploader.requests.isEmpty)
            let interrupted = try XCTUnwrap(queue.entry(for: target, revision: revision))
            XCTAssertEqual(interrupted.attempts, 0)
            XCTAssertFalse(interrupted.state.isTerminalSuccess)
            effects = FakePendingEffects()
            coordinator = makeCoordinator()
            await coordinator.start()
            XCTAssertTrue(effects.restored.isEmpty)
        }
    }

    func testPersistentRestoreRefusalDefersCompensationWithoutBurningAttempts() async throws {
        await coordinator.close()
        let id = "persistently-refused-restore"
        let remote = PhotoUID(volumeID: "vol", nodeID: "refused-main")
        let clock = ResultWriteClock(date)
        enqueue(id, state: .completed)
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(key: key(id), revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .recorded)
        try store.seedLegacy(key(id), .removed(remote), at: date, queue: false)
        let relations = FakeChecker()
        let refused = try XCTUnwrap(effects)
        // A permanent per-item refusal is settled by the batch adapter, but the fresh read stays trashed.
        // After three requests the fixture reports an unavailable read, so a broken loop ends on data,
        // not a timeout. More than one request before the persisted due time is the direct failure.
        relations.onVisibilityLookup = {
            relations.linkVisibilityByID[remote.nodeID] = .init(
                isActive: false, mainPhotoLinkID: nil, trashTime: 1_750_000_000)
            if refused.restored.count >= 3 {
                relations.linkVisibilityError = UploadError.backend("Bounded refusal fixture exhausted")
            }
        }
        coordinator = makeCoordinator(relations: relations, clock: clock)
        await coordinator.start()

        _ = await coordinator.restoreSources(ofRemote: [remote])

        XCTAssertEqual(effects.restored, [[remote]], "One refusal must defer the next remote compensation")
        let retained = try XCTUnwrap(store.sourceState(for: key(id)))
        XCTAssertTrue(retained.needsRemoteRestore, "A refused restore still owes its exact photo")
        XCTAssertTrue(retained.needsQueueSync)
        XCTAssertEqual(retained.remote, remote)
        XCTAssertEqual(retained.attempts, 0, "An unsuccessful recheck cannot burn the effect budget")
        XCTAssertEqual(retained.nextAttemptAt, date.addingTimeInterval(60))
        clock.advance(by: .seconds(59))
        _ = await coordinator.restoreSources(ofRemote: [remote])
        XCTAssertEqual(effects.restored, [[remote]], "The persisted delay must also gate a new reconcile call")
        clock.advance(by: .seconds(1))
        _ = await coordinator.restoreSources(ofRemote: [remote])
        XCTAssertEqual(effects.restored, [[remote], [remote]], "Exactly one retry becomes due after the delay")
        let retried = try XCTUnwrap(store.sourceState(for: key(id)))
        XCTAssertTrue(retried.needsRemoteRestore)
        XCTAssertEqual(retried.remote, remote)
        XCTAssertEqual(retried.attempts, 0)
        XCTAssertEqual(retried.nextAttemptAt, clock.now.addingTimeInterval(60))
        XCTAssertTrue(effects.returned.isEmpty, "A still-trashed main cannot enter the compound recheck")
    }

    func testMissingTypedRestoreOutcomeIsUnreadableAndKeepsItsUIDOwed() async throws {
        await coordinator.close()
        let id = "missing-typed-outcome"
        enqueue(id, state: .completed)
        let remote = PhotoUID(volumeID: "vol", nodeID: "missing-typed-target")
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(
                    key: key(id), revision: revision,
                    remote: remote, kind: .uploaded, createdAt: date)), .recorded)
        try store.seedLegacy(key(id), .removed(remote), at: date, queue: false)
        effects.typedReturnOverride = [:]
        coordinator = makeCoordinator()
        await coordinator.start()

        let result = await coordinator.restoreSources(ofRemote: [remote])

        XCTAssertEqual(result.outcomes[key(id)], .unreadable)
        let retained = try XCTUnwrap(store.sourceState(for: key(id)))
        XCTAssertEqual(retained.remote, remote)
        XCTAssertTrue(retained.needsQueueSync)
        XCTAssertEqual(retained.nextAttemptAt, date.addingTimeInterval(60))
        XCTAssertEqual(retained.attempts, 0)
        XCTAssertTrue(effects.restored.isEmpty)
    }

    func testUnreadableDiscoveredRestoreKeyReportsTheWholeBatchWithoutReturningAHealthySubset() async throws {
        await coordinator.close()
        let remote = PhotoUID(volumeID: "vol", nodeID: "two-source-restore")
        for id in ["readable-key", "unreadable-key"] {
            enqueue(id, state: .completed)
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: revision,
                        remote: remote, kind: .uploaded, createdAt: date)), .recorded)
            try store.seedLegacy(key(id), .removed(remote), at: date, queue: false)
        }
        coordinator = makeCoordinator()
        await coordinator.start()
        // Startup recovery may read the same keys. Arm only at this restore's reverse query;
        // its discovery reads follow without an actor suspension.
        let failure = KeyedReadFailure(limit: 1, armAfter: "FROM handoff WHERE remote_link_id=?")
        try failure.install(on: store)
        let result = await coordinator.restoreSources(ofRemote: [remote])
        failure.remove(from: store)
        XCTAssertEqual(failure.count, 1, "The keyed discovery read really failed")
        XCTAssertEqual(result.outcomes, [key("readable-key"): .unreadable, key("unreadable-key"): .unreadable])
        XCTAssertTrue(effects.returned.isEmpty, "A complete reverse query does not permit a partial source-state read")
        XCTAssertTrue(effects.restored.isEmpty)
    }
}

extension PendingBackupCoordinatorTests {
    func testConfirmedRestoreRequiresAnExplicitActiveMainBeforeCallingTheTypedEffect() async throws {
        for kind in ["missing", "inferred", "inactive", "related"] {
            await coordinator.close()
            let id = "fresh-coordinator-\(kind)"
            let remote = PhotoUID(volumeID: "vol", nodeID: "main-\(kind)")
            enqueue(id, state: .completed)
            XCTAssertEqual(
                store.recordHandoff(
                    PendingHandoff(
                        key: key(id), revision: revision, remote: remote,
                        kind: .uploaded, createdAt: date)), .recorded)
            try store.seedLegacy(key(id), .removed(remote), at: date, queue: false)
            let relations = FakeChecker()
            if kind != "missing" {
                relations.linkVisibilityByID[remote.nodeID] = .init(
                    isActive: kind != "inactive",
                    mainPhotoLinkID: kind == "related" ? "foreign" : nil, hasExplicitPhotoState: kind != "inferred")
            }
            effects = FakePendingEffects()
            coordinator = makeCoordinator(relations: relations)
            await coordinator.start()
            let result = await coordinator.restoreSources(ofRemote: [remote])
            XCTAssertEqual(result.outcomes[key(id)], .unreadable, kind)
            XCTAssertTrue(effects.returned.isEmpty, "No active proof means no controller admission: \(kind)")
            XCTAssertTrue(try XCTUnwrap(store.sourceState(for: key(id))).needsQueueSync)
            XCTAssertEqual(store.sourceState(for: key(id))?.remote, remote)
        }
    }
}

extension PendingBackupCoordinatorTests {
    func testPendingReconcileRefusesAnOpenTransaction() async throws {
        try await pendingReconcileRefuses(.openTransaction)
    }

    func testPendingReconcileRefusesALastingFailure() async throws {
        try await pendingReconcileRefuses(.lastingFailure)
    }

    func testPendingReconcileRefusesAFailedRollback() async throws {
        try await pendingReconcileRefuses(.failedRollback)
    }

    private func pendingReconcileRefuses(_ fault: PendingStoreTransactionFault) async throws {
        await coordinator.close()
        let clock = ResultWriteClock(date)
        defer { clock.releaseAll() }
        coordinator = makeCoordinator(clock: clock, sleep: clock.sleep)
        let id = "unavailable-deletion"
        let sourceKey = key(id)
        enqueue(id, state: .uploading)
        XCTAssertTrue(store.recordUploadEvidence(sourceKey, revision: revision, at: date))
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: sourceKey, presentation: nil)], at: date))
        XCTAssertTrue(store.deferEffects(for: sourceKey, at: date))
        let backingQueue = try XCTUnwrap(queue)
        let futureID = id + "-future"
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: key(futureID), presentation: nil)], at: date))
        XCTAssertTrue(
            setColumns("next_attempt_at=\(date.timeIntervalSince1970 + 61)", of: futureID, at: storeURL))
        effects.onRemove = {
            _ = backingQueue.removeSources(kind: .photoLibraryAsset, identifiers: [id])
        }
        await coordinator.start()
        try await pollWhileFalse { clock.waits.contains(.seconds(60)) }
        XCTAssertTrue(effects.removed.isEmpty)
        let connection = try fault.install(on: store, key: sourceKey)
        defer { PendingStoreTransactionFault.remove(from: connection) }

        clock.advance(by: .seconds(60))
        try await pollWhileFalse { clock.waits.filter { $0 >= .seconds(60) }.count >= 2 }

        XCTAssertTrue(effects.removed.isEmpty, "an unavailable decision must not remove a photo from backup")
        XCTAssertNotNil(
            try queue.entry(for: source(id), revision: revision), "the real queue row must survive the refused pass")
        XCTAssertTrue(effects.restored.isEmpty)
        XCTAssertGreaterThanOrEqual(clock.waits.filter { $0 >= .seconds(60) }.count, 2, "refusal must arm a retry")
        try await settle()
        XCTAssertEqual(clock.waits, [.seconds(60), .seconds(60)], "one existing backoff, without a short retry loop")
        if fault == .openTransaction {
            PendingStoreTransactionFault.remove(from: connection)
            XCTAssertTrue(store.isOperational())
            clock.advance(by: .seconds(60))
            try await pollWhileFalse {
                queueEntryForTesting(in: backingQueue, source: self.source(id), revision: self.revision) == nil
            }
            XCTAssertEqual(
                effects.removed, [[id, futureID].sorted()], "the next check settles committed deletes after recovery")
            XCTAssertNil(try queue.entry(for: source(id), revision: revision))
        }
        await coordinator.close()
    }

    func testPendingReconcileRefusalInvalidatesEarlierActionEligibility() async throws {
        await coordinator.close()
        let clock = ResultWriteClock(date)
        defer { clock.releaseAll() }
        coordinator = makeCoordinator(clock: clock, sleep: clock.sleep)
        let id = "unavailable-delete"
        let sourceKey = key(id)
        enqueue(id, state: .uploading)
        XCTAssertTrue(store.recordUploadEvidence(sourceKey, revision: revision, at: date))
        XCTAssertNotNil(
            store.exclude([PendingExclusionRequest(key: sourceKey, presentation: nil)], at: date))
        XCTAssertTrue(store.deferEffects(for: sourceKey, at: date))
        let favoriteKey = key("earlier-eligibility")
        let remote = PhotoUID(volumeID: "vol", nodeID: "favorite-photo")
        XCTAssertEqual(
            store.recordHandoff(
                PendingHandoff(key: favoriteKey, revision: revision, remote: remote, kind: .uploaded, createdAt: date)),
            .recorded)
        XCTAssertTrue(store.setFavoriteIntent(favoriteKey, favorite: true, at: date.addingTimeInterval(120)))
        await coordinator.start()
        try await pollWhileFalse { clock.waits.contains(.seconds(60)) }
        let connection = try PendingStoreTransactionFault.openTransaction.install(on: store, key: sourceKey)
        defer { PendingStoreTransactionFault.remove(from: connection) }

        clock.advance(by: .seconds(60))
        func refusalWaitCount() -> Int {
            clock.waits.filter { $0 == .seconds(60) || $0 == .seconds(1) }.count
        }
        try await pollWhileFalse { refusalWaitCount() >= 2 }
        XCTAssertGreaterThanOrEqual(refusalWaitCount(), 2, "the refused reconcile must finish before the event")
        // The foreground event runs before the already scheduled action timer, so this await observes the whole
        // dispatch. Waking both at once can return here while another runDueActions call still awaits its effect.
        clock.advance(by: .seconds(60), wakingTimers: false)
        await noteListedSources([favoriteKey])

        XCTAssertTrue(effects.favorites.isEmpty, "an earlier complete read grants no action while the store is unknown")
        XCTAssertEqual(store.actions().count, 1, "the favorite stays owed until the decision is readable")
        await coordinator.close()
    }
}

extension PendingBackupCoordinatorTests {
    // MARK: - Degraded retry after a failed keyed reload (#913)

    private static let trashTilePresentation = PendingPresentationMetadata(
        captureTime: Date(timeIntervalSince1970: 1_750_000_000),
        mediaType: "photo",
        displayName: "Deleted photo"
    )

    /// Reads the first column of the first row as text, on its own read-only connection.
    private func sqlScalar(_ sql: String) -> String? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(storeURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle
        else {
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            return nil
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
            return nil
        }
        return String(cString: text)
    }

    private func shortcut(_ id: String) throws {
        try store.seedLegacy(key(id), .shortcut, at: date, presentation: Self.trashTilePresentation, queue: false)
        metadata.set(key(id), Self.trashTilePresentation)
    }

    /// The `removeFromTrashList` failure route for issue #913: the unlist commits, the keyed reload
    /// after it fails, and the last known state is stale, so the tile stays in the trash list. The
    /// degraded 60 s retry must be scheduled, as startup recovery does, and firing it must repair
    /// the stale tile once the read answers again.
    func testRemoveFromTrashListFailedReloadSchedulesDegradedRetry() async throws {
        try shortcut("t")

        let clock = ResultWriteClock(date)
        coordinator = makeCoordinator(clock: clock, sleep: { try await clock.sleep($0) })

        await coordinator.start()
        let trashKey = self.key("t")
        _ = await waitForSnapshot("the fixture must first show the source in the trash list") {
            $0.trashTiles.contains { $0.key == trashKey }
        }

        // Arms after the unlist UPDATE, so the keyed read inside `unlistFromTrash` itself stays readable.
        // Without a limit, every later keyed read also fails until `recover()`: a pass that startup or
        // another route still has in flight cannot repair the stale tile before the retry fires.
        let failure = KeyedReadFailure(armAfter: "listed_in_trash=0")
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        let result = await coordinator.removeFromTrashList([
            PhotoUID(localPending: .photoLibrary, identifier: "t")
        ])
        XCTAssertTrue(
            result,
            "removeFromTrashList must return true when the unlist succeeds despite the reload failure")
        XCTAssertGreaterThanOrEqual(failure.count, 1, "the reload keyed read after the unlist must be interrupted")
        XCTAssertEqual(
            sqlScalar("SELECT listed_in_trash FROM source_state WHERE source_id='t';"), "0",
            "the unlist must be committed in the store")

        // The observable symptom: the last known state is stale, so the tile stays in the trash list.
        try await settle()
        let staleSnapshot = await coordinator.currentSnapshot()
        XCTAssertTrue(
            staleSnapshot.trashTiles.contains { $0.key == key("t") },
            "the failed reload must leave the stale trash tile until a read succeeds")

        // The repair (#913): the degraded 60 s retry is scheduled, as startup recovery does in the same
        // situation, so the stale tile repairs itself instead of staying until another trigger.
        let backoffDelay = Duration.seconds(60)
        await waitForLiveWait(backoffDelay, on: clock, "the degraded 60 s retry must register its wait")
        XCTAssertTrue(
            clock.liveWaits.contains(backoffDelay),
            "issue #913: removeFromTrashList must schedule the degraded 60 s retry after its reload failed, "
                + "as startup recovery does")

        // Firing the retry repairs the tile: the reads recover first, so the keyed read of the fired
        // pass answers, and the trash list drops the stale tile.
        failure.recover()

        // The membership interval is zero, so the publish after the fired timer needs no further
        // clock step; the wait ends on the published repair instead of a guessed delay.
        let repairedSnapshot = try await publishedSnapshot(
            "the fired 60 s retry must repair the stale trash tile",
            after: { clock.advance(by: backoffDelay) },
            where: { $0.trashTiles.allSatisfy { $0.key != trashKey } })
        XCTAssertTrue(
            repairedSnapshot.excludedTiles.contains { $0.key == key("t") },
            "the source stays excluded and keeps its settings tile after the repair")

        await coordinator.close()
        clock.releaseAll()
    }

    /// The healthy control of the same route: without the read failure, the tile leaves the trash list
    /// and stays in the excluded list, and no degraded backoff is ever scheduled.
    func testRemoveFromTrashListHealthyReadControlRemovesTile() async throws {
        try shortcut("t")

        let clock = ResultWriteClock(date)
        coordinator = makeCoordinator(clock: clock, sleep: { try await clock.sleep($0) })

        await coordinator.start()
        let trashKey = self.key("t")
        _ = await waitForSnapshot("the fixture must first show the source in the trash list") {
            $0.trashTiles.contains { $0.key == trashKey }
        }

        let result = await coordinator.removeFromTrashList([
            PhotoUID(localPending: .photoLibrary, identifier: "t")
        ])
        XCTAssertTrue(result, "removeFromTrashList must succeed with healthy reads")
        XCTAssertEqual(
            sqlScalar("SELECT listed_in_trash FROM source_state WHERE source_id='t';"), "0",
            "the unlist must be committed in the store")

        let removedSnapshot = await waitForSnapshot("the tile must leave the trash list") {
            $0.trashTiles.allSatisfy { $0.key != trashKey }
        }
        XCTAssertTrue(
            removedSnapshot.excludedTiles.contains { $0.key == key("t") },
            "the source stays excluded and keeps its settings tile")
        XCTAssertFalse(
            clock.waits.contains(Duration.seconds(60)),
            "the healthy route must not schedule the degraded backoff wait")
        XCTAssertEqual(
            clock.waits.filter { $0 < Duration.seconds(130) }, [],
            "the healthy route must not record any degraded backoff wait")

        await coordinator.close()
        clock.releaseAll()
    }
    /// The second failed unlist of the same degraded episode must keep the first countdown (#913, review
    /// round 1): `scheduleReconcileTimer` restarts its timer, so re-arming after a later failed reload
    /// would delay the pending retry by another full wait. A second 60 s wait must never be recorded.
    func testRemoveFromTrashListKeepsAnExistingDegradedCountdown() async throws {
        try shortcut("t1")
        try shortcut("t2")

        let clock = ResultWriteClock(date)
        coordinator = makeCoordinator(clock: clock, sleep: { try await clock.sleep($0) })

        await coordinator.start()
        let firstKey = self.key("t1")
        let secondKey = self.key("t2")
        _ = await waitForSnapshot("both sources must first appear in the trash list") {
            $0.trashTiles.contains { $0.key == firstKey }
                && $0.trashTiles.contains { $0.key == secondKey }
        }

        // Two separate fault episodes: the first failure interrupts the reload after the first unlist.
        // The second failure stays unarmed until the second unlist UPDATE commits, so the read before
        // that write passes (#982) and only the reload after it fails.
        let firstFailure = KeyedReadFailure(limit: 1, armAfter: "listed_in_trash=0")
        try firstFailure.install(on: store)

        let first = await coordinator.removeFromTrashList([
            PhotoUID(localPending: .photoLibrary, identifier: "t1")
        ])
        XCTAssertTrue(first, "the first unlist must commit and arm the degraded countdown")
        try await pollWhileFalse { clock.waits.contains(Duration.seconds(60)) }
        XCTAssertEqual(firstFailure.count, 1, "the first failed reload must be interrupted")
        firstFailure.remove(from: store)

        let secondFailure = KeyedReadFailure(limit: 1, armAfter: "listed_in_trash=0")
        try secondFailure.install(on: store)
        defer { secondFailure.remove(from: store) }

        let second = await coordinator.removeFromTrashList([
            PhotoUID(localPending: .photoLibrary, identifier: "t2")
        ])
        XCTAssertTrue(second, "the second unlist must commit too")
        try await pollWhileFalse { secondFailure.count == 1 }
        XCTAssertEqual(
            secondFailure.count, 1,
            "the second reload must fail as well, entering the same degraded episode")

        try await settle()
        XCTAssertEqual(
            clock.waits.filter { $0 == Duration.seconds(60) }.count, 1,
            "a later failed unlist must not restart the already pending degraded countdown")

        await coordinator.close()
        clock.releaseAll()
    }

    /// Review round 2 of #913: the `!reconcileRunning` leg of the degraded-retry guard. While a
    /// A failed unlist reload during another effect waits for the current pass to arm the backoff.
    func testRemoveFromTrashListDuringReconcilePassDoesNotDoubleDegradedWait() async throws {
        try oweRestore("d", remote: PhotoUID(volumeID: "vol", nodeID: "new-d"))
        try shortcut("t")

        let clock = ResultWriteClock(date)
        coordinator = makeCoordinator(clock: clock, sleep: { try await clock.sleep($0) })

        let dispatch = LookupGate()
        effects.restoreGate = dispatch
        defer { dispatch.open() }
        let running = try XCTUnwrap(coordinator)
        let pass = Task { await running.start() }
        guard await dispatch.entered(within: .seconds(5)) else {
            await pass.value
            return XCTFail("the pass must reach the remote restore")
        }

        // Arms after the unlist UPDATE, so the keyed read before that write stays readable (#982).
        let failure = KeyedReadFailure(limit: 1, armAfter: "listed_in_trash=0")
        try failure.install(on: store)
        defer { failure.remove(from: store) }

        let result = await coordinator.removeFromTrashList([
            PhotoUID(localPending: .photoLibrary, identifier: "t")
        ])
        XCTAssertTrue(
            result,
            "removeFromTrashList must return true when the unlist succeeds despite the reload failure")
        XCTAssertEqual(failure.count, 1, "the reload keyed read after the unlist must be interrupted")

        // Mid-pass, no countdown may be armed: the running pass owns the end-of-pass scheduling.
        try await settle()
        XCTAssertFalse(
            clock.waits.contains { $0 >= .seconds(30) && $0 <= .seconds(130) },
            "while the pass runs, the failed unlist must not arm the degraded countdown itself")

        dispatch.open()
        await pass.value
        XCTAssertEqual(effects.restored, [[PhotoUID(volumeID: "vol", nodeID: "new-d")]])
        try await pollWhileFalse { clock.waits.contains(Duration.seconds(60)) }
        XCTAssertEqual(
            clock.waits.filter { $0 == Duration.seconds(60) }.count, 1,
            "the pass-end scheduling must arm exactly one degraded 60 s countdown")
        XCTAssertFalse(
            clock.waits.contains { $0 > Duration.seconds(60) && $0 <= .seconds(130) },
            "no doubled degraded wait may follow the pass-end countdown")

        await coordinator.close()
        clock.releaseAll()
    }
}
