import Foundation
import SQLite3
import XCTest

@testable import PhotoLibraryBackupAdapter
@testable import PhotosCore
@testable import UploadCore

@MainActor
final class PhotoBackupBulkActionTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 200)

    func testChangedWinningResourceRefusesSelectedAndAllDecisions() async throws {
        for selected in [true, false] {
            let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
            defer { fixture.cleanup() }
            try fixture.park("live", at: date)
            let controller = fixture.controller
            let snapshot = try XCTUnwrap(BackupProblemSnapshot.listed(in: photoBackupQueueStore(controller)))
            let scope = try XCTUnwrap(
                snapshot.targets(.keepDeleted, selected: selected ? Set(snapshot.rows.compactMap(\.key)) : nil))
            let request = try XCTUnwrap(controller.bulkPhotoActions.prepare(scope, action: .keepDeleted))
            XCTAssertTrue(
                fixture.queue.upsert(
                    .init(
                        source: .init(kind: .photoLibraryAsset, identifier: "live", resource: .livePairedVideo),
                        revision: .init(date: date), originalFilename: "live.mov", state: .failed,
                        lastError: BackupIssueRecord(kind: .permission, detail: "Denied").persistedValue,
                        updatedAt: date)))
            XCTAssertTrue(controller.startProblemAction(request))
            await controller.bulkPhotoActions.waitUntilFinished()
            XCTAssertEqual(fixture.entry("live", at: date)?.state, .failedPermanent)
            XCTAssertTrue(fixture.journal.entry(for: fixture.source("live")).isEmpty)
            await controller.shutdown()
        }
    }

    func testAQuestionReplacedDuringSourceReadNeedsFreshConsent() async throws {
        let gate = BulkSourceReadGate()
        let fixture = try makeFixture(
            HeldBulkSourceResolver(inner: ScriptedBackupResolver(defaultModified: date), gate: gate))
        defer { fixture.cleanup() }
        let source = fixture.source("held")
        XCTAssertTrue(
            fixture.queue.upsert(
                .init(
                    source: source, revision: .init(date: date), originalFilename: "held.heic",
                    state: .skippedRemoteDeletion,
                    lastError: BackupIssueRecord(kind: .remoteDeletion, detail: "Kept").persistedValue, updatedAt: date)
            ))
        let confirmation = try await fixture.requirePrepared()
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        while !(await gate.hasStarted), fixture.controller.bulkPhotoActions.isRunning { await Task.yield() }
        let started = await gate.hasStarted
        XCTAssertTrue(started)
        try fixture.park("held", at: date)
        await gate.release()
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("held", at: date)?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: source).isEmpty)
        await fixture.controller.shutdown()
    }

    func testOnlySelectedNoticesReturnAndChangedRowsStayUntouched() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
        defer { fixture.cleanup() }
        let controller = fixture.controller
        let runner = controller.bulkPhotoActions
        let error = BackupIssueRecord(kind: .remoteDraftStale, detail: "Reason").persistedValue
        for id in ["a", "b", "c"] {
            XCTAssertTrue(
                fixture.queue.upsert(
                    .init(
                        source: fixture.source(id), revision: .init(date: date), originalFilename: id,
                        state: .failedPermanent, attempts: 4, lastError: error, updatedAt: date)))
        }
        let queue = try photoBackupQueueStore(controller)
        XCTAssertTrue(
            queue.upsert(
                .init(
                    source: fixture.source("legacy"), revision: .init(date: date), originalFilename: "legacy",
                    state: .failedPermanent, updatedAt: date)))
        let snapshot = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue))
        XCTAssertEqual(snapshot.targets(.hide)?.total, 3, "A notice without a readable reason cannot be restored")
        let foreign = try XCTUnwrap(BackupProblemSnapshot.listed(in: fixture.queue)?.targets(.hide))
        let wrongOwner = try XCTUnwrap(runner.prepare(foreign, action: .hide))
        XCTAssertFalse(controller.startProblemAction(wrongOwner))
        runner.dismissConfirmation()
        let all = try XCTUnwrap(snapshot.targets(.hide))
        let hide = try XCTUnwrap(runner.prepare(all, action: .hide))
        XCTAssertTrue(controller.startProblemAction(hide))
        await runner.waitUntilFinished()
        XCTAssertEqual(runner.summary?.completed, 3)
        let hidden = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue))
        XCTAssertEqual(hidden.counts, [.hidden: 3, .other: 1])
        XCTAssertNil(hidden.targets(.backUpAgain))
        XCTAssertNil(hidden.targets(.show, selected: []), "An empty explicit selection is never all")
        let selected = Set(hidden.rows.filter { $0.item.isHidden }.prefix(2).compactMap(\.key))
        XCTAssertEqual(selected.count, 2)
        let selection = try XCTUnwrap(hidden.targets(.show, selected: selected))
        let show = try XCTUnwrap(runner.prepare(selection, action: .show))
        XCTAssertEqual(show.count, 2)
        XCTAssertTrue(
            fixture.queue.updateState(
                source: fixture.source("b"), revision: .init(date: date), state: .completed,
                attempts: nil, lastError: nil, updatedAt: date))
        XCTAssertTrue(controller.startProblemAction(show))
        await runner.waitUntilFinished()
        XCTAssertEqual(runner.summary?.completed, 1)
        XCTAssertEqual(fixture.entry("a", at: date)?.state, .failedPermanent)
        XCTAssertEqual(fixture.entry("a", at: date)?.attempts, 4)
        XCTAssertEqual(fixture.entry("a", at: date)?.lastError, error)
        XCTAssertEqual(fixture.entry("b", at: date)?.state, .completed)
        XCTAssertEqual(fixture.entry("c", at: date)?.state, .dismissedFailure)
        XCTAssertFalse(controller.isSyncing)
        let remaining = try XCTUnwrap(hidden.targets(.show))
        let request = try XCTUnwrap(runner.prepare(remaining, action: .show))
        let different = BackupIssueRecord(kind: .remoteDraftStale, detail: "Different").persistedValue
        XCTAssertTrue(
            queue.updateState(
                source: fixture.source("c"), revision: .init(date: date),
                state: .dismissedFailure, attempts: nil, lastError: different, updatedAt: date))
        XCTAssertTrue(controller.startProblemAction(request))
        await runner.waitUntilFinished()
        XCTAssertEqual(runner.completed, 0)
        XCTAssertEqual(fixture.entry("c", at: date)?.state, .dismissedFailure)
        await controller.shutdown()
    }

    func testFailedNoticeBatchLeavesEarlierNoticesVisible() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
        defer { fixture.cleanup() }
        let controller = fixture.controller
        let queue = try photoBackupQueueStore(controller)
        for id in ["a", "b"] {
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: fixture.source(id), revision: .init(date: date), originalFilename: id,
                        state: .failedPermanent,
                        lastError: BackupIssueRecord(kind: .remoteDraftStale, detail: id).persistedValue,
                        updatedAt: date)))
        }
        let scope = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue)?.targets(.hide))
        let connection = try storeConnection(queue)
        connection.withLock {
            XCTAssertEqual(
                sqlite3_exec(
                    connection.database,
                    """
                    CREATE TEMP TRIGGER fail_second BEFORE UPDATE ON backup_sync_queue WHEN OLD.source_id='b'
                    BEGIN SELECT RAISE(ABORT, 'second write'); END;
                    """, nil, nil, nil), SQLITE_OK)
        }
        let request = try XCTUnwrap(controller.bulkPhotoActions.prepare(scope, action: .hide))
        XCTAssertTrue(controller.startProblemAction(request))
        await controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(controller.bulkPhotoActions.completed, 0)
        XCTAssertEqual(
            controller.makeProblemListSession().fixedActionMessage, UploadError.InternalFailure.localStateMessage)
        XCTAssertEqual(fixture.entry("a", at: date)?.state, .failedPermanent)
        await controller.shutdown()
    }

    func testOnlyAccessibleMatchingRevisionsCountForBackUpAgain() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
        defer { fixture.cleanup() }
        let library = EditScenarioLibrary(directory: fixture.directory)
        library.add("here")
        library.add("edited")
        let original = try library.plannedInfo("here")
        let modified = try XCTUnwrap(original.modificationDate)
        for id in ["here", "gone", "edited"] { try fixture.park(id, at: modified) }
        library.changeModificationDate("edited")
        let queue = try photoBackupQueueStore(fixture.controller)
        let snapshot = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue))
        let keys = try await fixture.controller.availablePhotos(in: snapshot, using: library)
        let waiting = UploadBackupSyncQueueEntry(
            source: fixture.source("waiting"), revision: .init(date: modified),
            originalFilename: "waiting.heic", updatedAt: date)
        XCTAssertTrue(queue.upsert(waiting))
        let refresh = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue))
        XCTAssertEqual(refresh.counts[.waiting], 1)
        XCTAssertEqual(
            refresh.availabilityID, snapshot.availabilityID, "A waiting photo must not restart the Photos check")
        XCTAssertEqual(refresh.targets(.backUpAgain, selected: keys)?.total, 1)
        try fixture.park("another", at: modified)
        let changed = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue))
        XCTAssertNotEqual(changed.availabilityID, refresh.availabilityID)
        XCTAssertEqual(snapshot.targets(.backUpAgain, selected: keys)?.total, 1)
        XCTAssertEqual(keys.first, snapshot.rows.first { $0.item.source?.identifier == "here" }?.key)
        for issue in [BackupIssueKind.accountStorage, .deviceStorage, .permission] {
            let error = BackupIssueRecord(kind: issue, detail: "Blocked").persistedValue
            XCTAssertTrue(
                queue.updateState(
                    source: waiting.source, revision: waiting.revision, state: .discovered, attempts: nil,
                    lastError: error, updatedAt: date))
            let mixed = try XCTUnwrap(BackupProblemSnapshot.listed(in: queue))
            let offered = try await fixture.controller.availablePhotos(in: mixed, using: library)
            XCTAssertEqual(offered, issue == .permission ? keys : [], "\(issue)")
        }
        XCTAssertTrue(library.resolutions.isEmpty)
        await fixture.controller.shutdown()
    }

    func testMergedSnapshotPreservesAllSiblingRevisionsBeforeConsent() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date.addingTimeInterval(1)))
        defer { fixture.cleanup() }
        try fixture.park("siblings", at: date)
        try fixture.park("siblings", at: date.addingTimeInterval(1))
        let snapshot = try XCTUnwrap(BackupProblemSnapshot.listed(in: fixture.queue))
        XCTAssertEqual(snapshot.rows.count, 1)
        XCTAssertEqual(
            Set(try XCTUnwrap(snapshot.proof(for: XCTUnwrap(snapshot.rows.first))).keys),
            Set([UploadBackupRevision(date: date), UploadBackupRevision(date: date.addingTimeInterval(1))]),
            "A merged list row must not discard the complete confirmed revision set")
        await fixture.controller.shutdown()
    }

    func testControllerConsentUsesTheFullGroupRatherThanTheLoadedPage() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
        defer { fixture.cleanup() }
        XCTAssertTrue(
            fixture.queue.upsertBatch(
                (0..<1_001).map { index in
                    UploadBackupSyncQueueEntry(
                        source: fixture.source("photo-\(index)"), revision: .init(date: date),
                        originalFilename: "photo-\(index).heic", state: .failedPermanent,
                        lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                        updatedAt: date)
                }))
        XCTAssertTrue(
            fixture.queue.upsert(
                .init(
                    source: fixture.source("permission"), revision: .init(date: date),
                    originalFilename: "permission.heic", state: .failed,
                    lastError: BackupIssueRecord(kind: .permission, detail: "Permission").persistedValue,
                    updatedAt: date)))
        let session = fixture.controller.makeProblemListSession()
        session.requestRefresh()
        await session.waitUntilIdle()
        XCTAssertEqual(session.rows.count, 200)
        XCTAssertEqual(session.total, 1_002)
        XCTAssertEqual(session.decisionCount, 1_001, "The footer uses the complete exact target group")
        let captured = session.prepare(.backUpAgain, selected: nil, with: fixture.controller.bulkPhotoActions)
        let confirmation = try XCTUnwrap(captured)
        XCTAssertEqual(confirmation.count, 1_001)
        XCTAssertTrue(confirmation.items.isEmpty, "All keeps a rule over the index")
        let scope = try XCTUnwrap(confirmation.scope)
        var sources = Set<UploadSourceIdentity>()
        var cursor: BackupProblemSnapshot.Cursor?
        repeat {
            let page = try XCTUnwrap(scope.page(after: cursor))
            sources.formUnion(page.rows.compactMap(\.item.source))
            cursor = page.next
        } while cursor != nil
        XCTAssertEqual(sources.count, 1_001)
        XCTAssertEqual(session.rows.count, 200, "Preparing consent must not replace the visible list")
        fixture.controller.bulkPhotoActions.dismissConfirmation()
        let key = try XCTUnwrap(session.rows.first { $0.item.issue == .deletedElsewhere }?.key)
        let keep = try XCTUnwrap(
            session.prepare(.keepDeleted, selected: [key], with: fixture.controller.bulkPhotoActions))
        XCTAssertTrue(fixture.controller.startProblemAction(keep))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        let refreshed = await fixture.controller.problemSnapshot()
        XCTAssertEqual(refreshed?.decisionCount, 1_000)
        await session.shutdown()
        await fixture.controller.shutdown()
    }

    func testRestoreConsentNeverAuthorizesTheBackupAction() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
        defer { fixture.cleanup() }
        try fixture.park("photo", at: date)
        let item = BackupFailedItem(entry: try XCTUnwrap(fixture.entry("photo", at: date)))
        let confirmation = try XCTUnwrap(fixture.controller.bulkPhotoActions.prepare([item], action: .restore))
        XCTAssertFalse(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("photo", at: date)?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("photo")).isEmpty)
        await fixture.controller.shutdown()
    }

    func testAReadOfAnotherSourceNeverReopensTheConfirmedPhoto() async throws {
        let fixture = try makeFixture(SwappedBulkSourceResolver(inner: ScriptedBackupResolver(defaultModified: date)))
        defer { fixture.cleanup() }
        try fixture.park("photo", at: date)
        let confirmation = try await fixture.requirePrepared()
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("photo", at: date)?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("photo")).isEmpty)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.stayed, 1)
        await fixture.controller.shutdown()
    }

    /// A Keep Deleted whose queue write and take-back both failed stays recorded. Back Up Again for all is the
    /// person's newer choice: it reopens the photo, counts it as changed, and the stuck choice never applies.
    #if DEBUG
        func testBackUpAgainForAllReplacesAStuckEarlierChoice() async throws {
            let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
            defer { fixture.cleanup() }
            try fixture.park("photo", at: date)
            await fixture.controller.waitForLaunchDeletionReplayForTesting()
            try fixture.journal.recordDeletionDecision(
                .keptDeleted, revisions: [.init(date: date)], for: fixture.source("photo"))
            let confirmation = try await fixture.requirePrepared()
            XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
            await fixture.controller.bulkPhotoActions.waitUntilFinished()
            XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 1)
            XCTAssertEqual(fixture.entry("photo", at: date)?.state, .discovered)
            let entry = fixture.journal.entry(for: fixture.source("photo"))
            XCTAssertEqual(entry.backUpAgainRevision, .init(date: date))
            XCTAssertNil(entry.keptDeleted)
            XCTAssertNil(entry.deletionDecision)
            await fixture.controller.shutdown()
        }
    #endif

    func testSourcePreflightKeepsTheDecisionWhenBackupWaitsForWiFi() async throws {
        let runtime = LibraryRuntimeState(
            initial: LibraryRuntimeSnapshot(
                network: LibraryNetworkState(isReachable: true, isExpensive: true)))
        let resolver = ScriptedBackupResolver(defaultModified: date)
        let fixture = try makeFixture(resolver, signals: .mobileDataOff(runtime))
        defer { fixture.cleanup() }
        try fixture.park("photo", at: date)
        let confirmation = try await fixture.requirePrepared()
        XCTAssertFalse(try fixture.controller.canOfferBackUpAgain(in: XCTUnwrap(confirmation.scope)))
        XCTAssertFalse(fixture.controller.isBulkBackUpAgainAvailable)
        XCTAssertFalse(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(resolver.resolveCount(for: "photo"), 0)
        XCTAssertEqual(fixture.entry("photo", at: date)?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("photo")).isEmpty)
        XCTAssertNil(fixture.controller.bulkPhotoActions.summary, "a policy pause never starts a misleading run")
        let scope = try XCTUnwrap(confirmation.scope?.targets(.keepDeleted))
        let keep = try XCTUnwrap(fixture.controller.bulkPhotoActions.prepare(scope, action: .keepDeleted))
        XCTAssertTrue(fixture.controller.startProblemAction(keep))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("photo", at: date)?.state, .skippedRemoteDeletion)
        XCTAssertEqual(resolver.resolveCount(for: "photo"), 0)
        let kept = try XCTUnwrap(BackupProblemSnapshot.listed(in: fixture.queue))
        XCTAssertNil(kept.targets(.keepDeleted))
        XCTAssertEqual(kept.targets(.backUpAgain)?.total, 1)
        await fixture.controller.shutdown()
    }

    func testSourceReadRechecksTheNetworkBeforeItsNetworkedFallback() async throws {
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: LibraryNetworkState()))
        let inner = ScriptedBackupResolver(defaultModified: date)
        let fixture = try makeFixture(
            NetworkChangingBulkResolver(inner: inner, runtime: runtime), signals: .mobileDataOff(runtime))
        defer { fixture.cleanup() }
        try fixture.park("photo", at: date)
        try fixture.park("untouched", at: date)
        let confirmation = try await fixture.requirePrepared()
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(inner.resolveCount(for: "photo"), 0)
        XCTAssertEqual(fixture.entry("photo", at: date)?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("photo")).isEmpty)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.processed, 1)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.cancelled, true)
        await fixture.controller.shutdown()
    }

    func testPolicyChangeFinishesTheAdmittedLocalReadAndStopsBeforeTheNextPhoto() async throws {
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: LibraryNetworkState()))
        let gate = BulkSourceReadGate()
        let resolver = HeldBulkSourceResolver(inner: ScriptedBackupResolver(defaultModified: date), gate: gate)
        let fixture = try makeFixture(resolver, signals: .mobileDataOff(runtime))
        defer { fixture.cleanup() }
        try fixture.park("first", at: date)
        try fixture.park("second", at: date)
        let confirmation = try await fixture.requirePrepared()
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        let readDeadline = ContinuousClock.now + .seconds(5)
        while !(await gate.hasStarted), ContinuousClock.now < readDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let entered = await gate.hasStarted
        XCTAssertTrue(entered)
        runtime.update { $0.network = LibraryNetworkState(isReachable: true, isExpensive: true) }
        let policyDeadline = ContinuousClock.now + .seconds(5)
        while fixture.controller.isBulkBackUpAgainAvailable, ContinuousClock.now < policyDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(fixture.controller.isBulkBackUpAgainAvailable)
        await gate.release()
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        let states = [fixture.entry("first", at: date)?.state, fixture.entry("second", at: date)?.state]
        XCTAssertEqual(states.filter { $0 == .discovered }.count, 1)
        XCTAssertEqual(states.filter { $0 == .failedPermanent }.count, 1)
        XCTAssertEqual(
            fixture.controller.bulkPhotoActions.processed, 1, "The observer stops admission before the next row")
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 1)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.stayed, 1)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.cancelled, true)
        await fixture.controller.shutdown()
    }

    func testSourceReadWaitsForTheSharedHeavyWorkPermit() async throws {
        let coordinator = LibraryResourceCoordinator(runtimeState: LibraryRuntimeState())
        let holderGate = BulkSourceReadGate()
        let holder = Task {
            try await coordinator.withHeavyPermit(LibraryWorkRequest(workload: .backupHashing, intent: .automatic)) {
                _ in
                await holderGate.hold()
            }
        }
        let holderDeadline = ContinuousClock.now + .seconds(5)
        while !(await holderGate.hasStarted), ContinuousClock.now < holderDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let resolver = ScriptedBackupResolver(defaultModified: date)
        let fixture = try makeFixture(resolver, coordinator: coordinator)
        defer { fixture.cleanup() }
        try fixture.park("photo", at: date)
        let confirmation = try await fixture.requirePrepared()
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        let waitDeadline = ContinuousClock.now + .seconds(5)
        while await coordinator.waitingPermitCount == 0, fixture.controller.bulkPhotoActions.summary == nil,
            ContinuousClock.now < waitDeadline
        { try await Task.sleep(for: .milliseconds(5)) }
        let waiting = await coordinator.waitingPermitCount
        XCTAssertEqual(waiting, 1)
        XCTAssertEqual(resolver.resolveCount(for: "photo"), 0, "no hashing beside the existing heavy work")
        await holderGate.release()
        try await holder.value
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.permitsAcquired, 2)
        XCTAssertEqual(metrics.permitsReleased, 2)
        XCTAssertEqual(metrics.maximumConcurrentPermits, 1)
        XCTAssertEqual(fixture.entry("photo", at: date)?.state, .discovered)
        await fixture.controller.shutdown()
    }

    func testBulkUsesTheExistingDecisionAndKeepsUnavailableOrAlreadyHandledPhotos() async throws {
        let resolver = ScriptedBackupResolver(defaultModified: date)
        resolver.set(.missing, for: "missing")
        resolver.set(.transientFailure(times: 1), for: "unreadable")
        resolver.setModified(date.addingTimeInterval(1), for: "changed")
        let fixture = try makeFixture(resolver)
        defer { fixture.cleanup() }
        for id in ["good", "missing", "unreadable", "changed", "handled"] { try fixture.park(id, at: date) }
        let confirmation = try await fixture.requirePrepared()
        XCTAssertEqual(confirmation.count, 5)
        let handled = try XCTUnwrap(
            confirmation.scope?.page()?.rows.first { $0.item.source?.identifier == "handled" }?.item)
        XCTAssertTrue(choose(fixture.controller, .keepDeleted, handled))
        let unchanged = ["missing", "unreadable", "changed"].map { fixture.entry($0, at: date) }

        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()

        XCTAssertEqual(fixture.entry("good", at: date)?.state, .discovered)
        XCTAssertNil(fixture.entry("good", at: date)?.lastError)
        XCTAssertEqual(fixture.journal.entry(for: fixture.source("good")).backUpAgainRevision, .init(date: date))
        XCTAssertEqual(["missing", "unreadable", "changed"].map { fixture.entry($0, at: date) }, unchanged)
        for id in ["missing", "unreadable", "changed"] {
            XCTAssertTrue(fixture.journal.entry(for: fixture.source(id)).isEmpty)
        }
        XCTAssertEqual(
            resolver.resolveCount(for: "handled"), 0, "An already handled row never reads its original again")
        XCTAssertEqual(fixture.entry("handled", at: date)?.state, .skippedRemoteDeletion)
        XCTAssertEqual(fixture.journal.entry(for: fixture.source("handled")).keptDeleted, true)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 1)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.stayed, 4)
        XCTAssertNil(fixture.controller.makeProblemListSession().fixedActionMessage)
        XCTAssertFalse(fixture.controller.isSyncing, "backup is off; queuing never claims an upload completed")
        await fixture.controller.shutdown()
    }

    func testAnUnreadableSingleOriginalShowsTheUnqueuedResultAndCanBeRetried() async throws {
        let resolver = ScriptedBackupResolver(defaultModified: date)
        resolver.set(.transientFailure(times: 1), for: "photo")
        let fixture = try makeFixture(resolver)
        defer { fixture.cleanup() }
        try fixture.park("photo", at: date)

        let first = try await fixture.requirePrepared()
        XCTAssertTrue(fixture.controller.startProblemAction(first))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertTrue(fixture.controller.bulkPhotoActions.showsResult)
        XCTAssertTrue(fixture.controller.bulkPhotoActions.summary?.originalUnavailable == true)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
        XCTAssertEqual(fixture.entry("photo", at: date)?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("photo")).isEmpty)

        fixture.controller.bulkPhotoActions.dismissSummary()
        let retry = try await fixture.requirePrepared()
        XCTAssertTrue(fixture.controller.startProblemAction(retry))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("photo", at: date)?.state, .discovered)
        XCTAssertEqual(fixture.journal.entry(for: fixture.source("photo")).backUpAgainRevision, .init(date: date))
        await fixture.controller.shutdown()
    }

    func testANewerDecisionAfterConfirmationNeverReceivesTheEarlierConsent() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
        defer { fixture.cleanup() }
        try fixture.park("edited", at: date)
        let confirmation = try await fixture.requirePrepared()
        try fixture.park("edited", at: date.addingTimeInterval(1))
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("edited", at: date)?.state, .failedPermanent)
        XCTAssertEqual(fixture.entry("edited", at: date.addingTimeInterval(1))?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("edited")).isEmpty)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.stayed, 1)
        await fixture.controller.shutdown()
    }

    func testAnOlderSiblingAfterConfirmationStillRequiresFreshConsent() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
        defer { fixture.cleanup() }
        try fixture.park("edited", at: date)
        let confirmation = try await fixture.requirePrepared()
        try fixture.park("edited", at: date.addingTimeInterval(-1))
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("edited", at: date)?.state, .failedPermanent)
        XCTAssertEqual(fixture.entry("edited", at: date.addingTimeInterval(-1))?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("edited")).isEmpty)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
        await fixture.controller.shutdown()
    }

    func testAFailedDecisionReadAfterTheSourceReadRefusesTheDecisionEvenWithTheFullRevisionSet() async throws {
        let gate = BulkSourceReadGate()
        let fixture = try makeFixture(
            HeldBulkSourceResolver(inner: ScriptedBackupResolver(defaultModified: date), gate: gate))
        defer { fixture.cleanup() }
        try fixture.park("held", at: date)
        let confirmation = try await fixture.requirePrepared()
        let queue = try photoBackupQueueStore(fixture.controller)
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.hasStarted), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let entered = await gate.hasStarted
        XCTAssertTrue(entered)
        // Fail after the last row, inside the transaction that follows the journal append.
        let fault = try SQLiteReadInterrupt(
            in: queue, matching: "AND source_kind=? AND source_id=?", occurrence: 2, afterRows: 1)
        defer { fault.stop() }
        await gate.release()
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertTrue(fault.fired, "the decision's revision read failed")
        XCTAssertEqual(
            fixture.controller.makeProblemListSession().fixedActionMessage,
            UploadError.InternalFailure.localStateMessage)
        XCTAssertTrue(queue.isOperational(), "the transient interrupt is forgotten once the database answers")
        XCTAssertEqual(fixture.entry("held", at: date)?.state, .failedPermanent)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("held")).isEmpty)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
        await fixture.controller.shutdown()
    }

    func testOnePhotoReopensItsCapturedSiblingRevisionsOnce() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date.addingTimeInterval(1)))
        defer { fixture.cleanup() }
        try fixture.park("edited", at: date)
        try fixture.park("edited", at: date.addingTimeInterval(1))
        let confirmation = try await fixture.requirePrepared()
        XCTAssertEqual(confirmation.count, 1)
        XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("edited", at: date)?.state, .dismissedFailure)
        XCTAssertEqual(fixture.entry("edited", at: date.addingTimeInterval(1))?.state, .discovered)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 1)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.stayed, 0)
        await fixture.controller.shutdown()
    }

    /// The second sibling write of the photo fails once: the photo counts as unchanged, so no revision may have
    /// changed and no consent may remain.
    #if DEBUG
        func testAFailedSiblingWriteCountsThePhotoUnchangedAndChangesNoRevision() async throws {
            let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date.addingTimeInterval(1)))
            defer { fixture.cleanup() }
            try fixture.park("edited", at: date)
            try fixture.park("edited", at: date.addingTimeInterval(1))
            let before = [fixture.entry("edited", at: date), fixture.entry("edited", at: date.addingTimeInterval(1))]
            let confirmation = try await fixture.requirePrepared()
            let queue = try XCTUnwrap(fixture.controller.queueStoreForTesting)
            let fault = try SQLiteReadInterrupt(in: queue, matching: "attempts=COALESCE(?, attempts)", occurrence: 2)
            defer { fault.stop() }
            XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
            await fixture.controller.bulkPhotoActions.waitUntilFinished()
            XCTAssertTrue(fault.fired, "the second sibling write must actually fail")
            XCTAssertEqual(
                [fixture.entry("edited", at: date), fixture.entry("edited", at: date.addingTimeInterval(1))], before,
                "a photo counted as unchanged must have no reopened or dismissed revision")
            XCTAssertTrue(fixture.journal.entry(for: fixture.source("edited")).isEmpty)
            XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
            XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.stayed, 1)
            await fixture.controller.shutdown()
        }
    #endif

    func testCancellationDuringSourceReadNeverChangesTheDecisionOrJournal() async throws {
        let gate = BulkSourceReadGate()
        let fixture = try makeFixture(
            HeldBulkSourceResolver(inner: ScriptedBackupResolver(defaultModified: date), gate: gate))
        defer { fixture.cleanup() }
        try fixture.park("held", at: date)
        let before = fixture.entry("held", at: date)
        let confirmation = try await fixture.requirePrepared()
        let started = fixture.controller.startProblemAction(confirmation)
        XCTAssertTrue(started)
        if started {
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await gate.hasStarted), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let reached = await gate.hasStarted
            XCTAssertTrue(reached)
        }
        fixture.controller.bulkPhotoActions.cancel()
        await gate.release()
        await fixture.controller.bulkPhotoActions.waitUntilFinished()
        XCTAssertEqual(fixture.entry("held", at: date), before)
        XCTAssertTrue(fixture.journal.entry(for: fixture.source("held")).isEmpty)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
        XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.stayed, 1)
        await fixture.controller.shutdown()
    }

    func testShutdownRevokesAnAlreadyPreparedControllerConfirmation() async throws {
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
        defer { fixture.cleanup() }
        try fixture.park("photo", at: date)
        let confirmation = try await fixture.requirePrepared()
        await fixture.controller.shutdown()
        XCTAssertFalse(fixture.controller.startProblemAction(confirmation))
        XCTAssertNil(fixture.controller.bulkPhotoActions.confirmation)
    }

    #if DEBUG
        private func startHeldRead() async throws -> (
            Fixture, BulkSourceReadGate, BulkPhotoActionRunner.Confirmation, () -> Int
        ) {
            let gate = BulkSourceReadGate()
            let fixture = try makeFixture(
                HeldBulkSourceResolver(inner: ScriptedBackupResolver(defaultModified: date), gate: gate),
                hasIdentityResolver: true)
            var returned = false
            defer { if !returned { fixture.cleanup() } }
            fixture.controller.setEnabledForTesting()
            fixture.controller.setAccessStateForTesting(.full)
            fixture.controller.replacePassBodyForTesting {}
            var starts = 0
            fixture.controller.idleTimerHook = { if $0 { starts += 1 } }
            try fixture.park("held", at: date)
            let confirmation = try await fixture.requirePrepared()
            XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
            while !(await gate.hasStarted), fixture.controller.bulkPhotoActions.isRunning { await Task.yield() }
            returned = true
            return (fixture, gate, confirmation, { starts })
        }

        func testShutdownJoinsAHeldSourceReadRetiresTheRunnerAndLeavesTheDecisionUnchanged() async throws {
            let (fixture, gate, confirmation, starts) = try await startHeldRead()
            defer { fixture.cleanup() }
            let entered = await gate.hasStarted
            XCTAssertTrue(entered)
            var returned = false
            let shutdown = Task {
                await fixture.controller.shutdown()
                returned = true
            }
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertFalse(returned, "Shutdown must join the non-cancellable admitted read before closing stores")
            XCTAssertTrue(fixture.controller.bulkPhotoActions.isRunning)
            await gate.release()
            await shutdown.value
            XCTAssertTrue(returned)
            XCTAssertFalse(fixture.controller.bulkPhotoActions.isRunning)
            XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.cancelled, true)
            XCTAssertEqual(fixture.entry("held", at: date)?.state, .failedPermanent)
            XCTAssertTrue(fixture.journal.entry(for: fixture.source("held")).isEmpty)
            XCTAssertEqual(starts(), 0)
            XCTAssertNil(
                fixture.controller.bulkPhotoActions.prepare(try XCTUnwrap(confirmation.scope), action: .backUpAgain))
        }
    #endif

    func testPolicyPauseDismissesPendingConsentBeforeAStart() async throws {
        let runtime = LibraryRuntimeState(initial: LibraryRuntimeSnapshot(network: LibraryNetworkState()))
        let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date), signals: .mobileDataOff(runtime))
        defer { fixture.cleanup() }
        try fixture.park("photo", at: date)
        let confirmation = try await fixture.requirePrepared()
        runtime.update { $0.network = LibraryNetworkState(isReachable: true, isExpensive: true) }
        let deadline = ContinuousClock.now + .seconds(3)
        while fixture.controller.bulkPhotoActions.confirmation != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(fixture.controller.bulkPhotoActions.confirmation)
        XCTAssertFalse(fixture.controller.isBulkBackUpAgainAvailable)
        XCTAssertFalse(fixture.controller.startProblemAction(confirmation))
        await fixture.controller.shutdown()
    }

    func testAccessRefusalBeforeAndAfterSourceReadKeepsTheDecision() async throws {
        for afterRead in [false, true] {
            var access = PhotoBackupAccessState.full
            let gate = BulkSourceReadGate()
            let inner = ScriptedBackupResolver(defaultModified: date)
            let fixture = try makeFixture(HeldBulkSourceResolver(inner: inner, gate: gate), access: { access })
            defer { fixture.cleanup() }
            try fixture.park("photo", at: date)
            let confirmation = try await fixture.requirePrepared()
            if !afterRead { access = .denied }
            XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
            if afterRead {
                let deadline = ContinuousClock.now + .seconds(3)
                while !(await gate.hasStarted), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let entered = await gate.hasStarted
                XCTAssertTrue(entered)
                access = .denied
            }
            await gate.release()
            await fixture.controller.bulkPhotoActions.waitUntilFinished()
            XCTAssertEqual(fixture.entry("photo", at: date)?.state, .failedPermanent)
            XCTAssertTrue(fixture.journal.entry(for: fixture.source("photo")).isEmpty)
            XCTAssertEqual(inner.resolveCount(for: "photo"), afterRead ? 1 : 0)
            XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
            await fixture.controller.shutdown()
        }
    }

    func testPreflightRefusesChangedStateAndChangedReasonBeforeReadingTheSource() async throws {
        for changesState in [true, false] {
            let resolver = ScriptedBackupResolver(defaultModified: date)
            let fixture = try makeFixture(resolver)
            defer { fixture.cleanup() }
            try fixture.park("photo", at: date)
            let confirmation = try await fixture.requirePrepared()
            XCTAssertTrue(
                fixture.queue.updateState(
                    source: fixture.source("photo"), revision: .init(date: date),
                    state: changesState ? .failed : .failedPermanent, attempts: nil,
                    lastError: BackupIssueRecord(
                        kind: changesState ? .deletedElsewhere : .permission, detail: "Changed"
                    ).persistedValue,
                    updatedAt: date))
            XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
            await fixture.controller.bulkPhotoActions.waitUntilFinished()
            XCTAssertEqual(resolver.resolveCount(for: "photo"), 0)
            XCTAssertTrue(fixture.journal.entry(for: fixture.source("photo")).isEmpty)
            XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
            await fixture.controller.shutdown()
        }
    }

    func testPreflightRefusesMissingJournalAndNonPrimaryPhotoNamespaces() async throws {
        let sources: [(UploadSourceIdentity, Bool)] = [
            (.init(kind: .photoLibraryAsset, identifier: "photo"), false),
            (.init(kind: .fileURL, identifier: "photo"), true),
            (.init(kind: .photoLibraryAsset, identifier: "photo", resource: .livePairedVideo), true),
        ]
        for (source, hasJournal) in sources {
            let resolver = ScriptedBackupResolver(defaultModified: date)
            let fixture = try makeFixture(resolver, hasJournal: hasJournal)
            defer { fixture.cleanup() }
            XCTAssertTrue(
                fixture.queue.upsert(
                    .init(
                        source: source, revision: .init(date: date), originalFilename: "photo.heic",
                        state: .failedPermanent,
                        lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                        updatedAt: date)))
            let confirmation = try await fixture.requirePrepared()
            XCTAssertTrue(fixture.controller.startProblemAction(confirmation))
            await fixture.controller.bulkPhotoActions.waitUntilFinished()
            XCTAssertEqual(resolver.resolveCount(for: "photo"), 0)
            XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 0)
            await fixture.controller.shutdown()
        }
    }

    #if DEBUG
        func testFailedRefreshRefusesConsentAndKeepsTheExistingRows() async throws {
            let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
            defer { fixture.cleanup() }
            try fixture.park("photo", at: date)
            let session = BackupProblemListSession(
                now: { 10 }, sleep: { _ in }, read: { await fixture.controller.problemSnapshot() })
            session.requestRefresh()
            await session.waitUntilIdle()
            XCTAssertEqual(session.decisionCount, 1)
            fixture.controller.queueStoreForTesting?.close()
            session.requestRefresh()
            await session.waitUntilIdle()
            XCTAssertTrue(session.isUnavailable)
            XCTAssertNil(session.prepare(.backUpAgain, selected: nil, with: fixture.controller.bulkPhotoActions))
            XCTAssertEqual(session.decisionCount, 1, "The failed read retains the visible count and rows")
            await session.shutdown()
            await fixture.controller.shutdown()
        }
    #endif

    #if DEBUG
        func testCancelledCompletionNeverStartsANormalPassEvenAfterACommittedChoice() async throws {
            let (fixture, gate, _, starts) = try await startHeldRead()
            defer { fixture.cleanup() }
            let completion = try XCTUnwrap(fixture.controller.bulkCompletionTask)
            completion.cancel()
            await gate.release()
            await fixture.controller.bulkPhotoActions.waitUntilFinished()
            await completion.value
            XCTAssertEqual(fixture.controller.bulkPhotoActions.summary?.completed, 1)
            XCTAssertEqual(starts(), 0, "A cancelled completion must not request a normal pass")
            await fixture.controller.shutdown()
        }
    #endif

    #if DEBUG
        func testEmptyCancelledAndRetiredCapturesDoNotShowAnError() async throws {
            let empty = try makeFixture(ScriptedBackupResolver(defaultModified: date))
            defer { empty.cleanup() }
            let emptySession = empty.controller.makeProblemListSession()
            let capturedEmpty = await empty.prepare()
            XCTAssertNil(capturedEmpty)
            XCTAssertNil(emptySession.fixedActionMessage)
            await emptySession.shutdown()
            await empty.controller.shutdown()
            for retires in [false, true] {
                let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
                defer { fixture.cleanup() }
                try fixture.park("held", at: date)
                let queue = try XCTUnwrap(fixture.controller.queueStoreForTesting)
                let connection = try XCTUnwrap(
                    Mirror(reflecting: queue).children.first { $0.label == "connection" }?.value
                        as? SQLiteStoreConnection)
                let gate = BulkControllerSnapshotGate()
                queue.onProblemReadEvent = { if case .willLock = $0 { gate.holdOnce() } }
                let session = fixture.controller.makeProblemListSession()
                let capture = Task { await fixture.prepare() }
                let deadline = ContinuousClock.now + .seconds(3)
                while !gate.hasStarted, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertTrue(gate.hasStarted)
                connection.withLock { connection.markFailed(resultCode: SQLITE_INTERRUPT) }
                var shutdown: Task<Void, Never>?
                if retires {
                    shutdown = Task { await fixture.controller.shutdown() }
                    while fixture.controller.isBulkBackUpAgainAvailable, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    XCTAssertFalse(fixture.controller.isBulkBackUpAgainAvailable)
                } else {
                    capture.cancel()
                }
                gate.release()
                let confirmation = await capture.value
                await shutdown?.value
                XCTAssertNil(confirmation)
                XCTAssertNil(session.fixedActionMessage, "Cancellation and retirement are not preparation errors")
                await session.shutdown()
                await fixture.controller.shutdown()
            }
        }
    #endif

    #if DEBUG
        func testFreshReadClearsThePreviousListError() async throws {
            let fixture = try makeFixture(ScriptedBackupResolver(defaultModified: date))
            defer { fixture.cleanup() }
            try fixture.park("photo", at: date)
            let queue = try XCTUnwrap(fixture.controller.queueStoreForTesting)
            let session = BackupProblemListSession(
                now: { 10 }, sleep: { _ in }, read: { await fixture.controller.problemSnapshot() })
            // A transaction that stays open refuses the preparation's read and keeps the store stopped while it is open.
            let connection = try storeConnection(queue)
            connection.withLock {
                XCTAssertEqual(sqlite3_exec(connection.database, "BEGIN IMMEDIATE;", nil, nil, nil), SQLITE_OK)
            }
            session.requestRefresh()
            await session.waitUntilIdle()
            connection.withLock {
                XCTAssertEqual(sqlite3_exec(connection.database, "ROLLBACK;", nil, nil, nil), SQLITE_OK)
            }
            XCTAssertTrue(session.isUnavailable)
            session.requestRefresh()
            await session.waitUntilIdle()
            XCTAssertFalse(session.isUnavailable)
            let fresh = session.prepare(.backUpAgain, selected: nil, with: fixture.controller.bulkPhotoActions)
            XCTAssertEqual(fresh?.count, 1)
            XCTAssertNil(session.fixedActionMessage)
            await session.shutdown()
            await fixture.controller.shutdown()
        }
    #endif

    private struct Fixture {
        let directory: URL
        let defaults: UserDefaults
        let suite: String
        let controller: PhotoLibraryBackupController
        let journal: EditReplacementJournalFileStore
        let queue: UploadBackupSyncQueueManifestStore

        @MainActor func requirePrepared() async throws -> BulkPhotoActionRunner.Confirmation {
            let captured = await prepare()
            return try XCTUnwrap(captured)
        }

        @MainActor func prepare() async -> BulkPhotoActionRunner.Confirmation? {
            await controller.problemSnapshot()?.targets(.backUpAgain).flatMap {
                controller.bulkPhotoActions.prepare($0, action: .backUpAgain)
            }
        }

        func source(_ id: String) -> UploadSourceIdentity { .init(kind: .photoLibraryAsset, identifier: id) }
        func entry(_ id: String, at date: Date) -> UploadBackupSyncQueueEntry? {
            do { return try queue.entry(for: source(id), revision: .init(date: date)) } catch {
                XCTFail("Fixture queue read failed: \(error)")
                return nil
            }
        }
        func park(_ id: String, at date: Date) throws {
            XCTAssertTrue(
                queue.upsert(
                    .init(
                        source: source(id), revision: .init(date: date), originalFilename: "\(id).heic",
                        state: .failedPermanent,
                        lastError: BackupIssueRecord(kind: .deletedElsewhere, detail: "Removed").persistedValue,
                        updatedAt: date)))
        }
        func cleanup() {
            queue.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeFixture(
        _ resolver: any BackupResourceResolving, signals: BackupRuntimeSignalSource = .wiFiWithMobileDataOff,
        coordinator: LibraryResourceCoordinator? = nil, hasJournal: Bool = true,
        hasIdentityResolver: Bool = false, access: @escaping () -> PhotoBackupAccessState = { .full }
    ) throws -> Fixture {
        let suite = "bulk-decision-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let journal = try XCTUnwrap(EditReplacementJournalFileStore(accountDataDirectory: directory))
        var config = PhotoLibraryBackupController.Configuration(
            accountDataDirectory: directory, databasePolicy: .conservative, defaults: defaults,
            runtimeSignals: signals)
        config.currentAccessState = access
        config.makeChangeMonitor = { .withoutPhotoLibrary(tokenURL: $0) }
        config.bulkResourceResolver = resolver
        config.bulkResourceCoordinator = coordinator ?? LibraryResourceCoordinator(runtimeState: LibraryRuntimeState())
        let controller = PhotoLibraryBackupController(
            configuration: config, identityResolver: hasIdentityResolver ? FakeIdentityResolver() : nil,
            uploader: MockUploader(), replacementJournal: hasJournal ? journal : nil)
        let queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: directory.appendingPathComponent(PhotoLibraryBackupController.queueDatabaseFileName)))
        return Fixture(
            directory: directory, defaults: defaults, suite: suite, controller: controller, journal: journal,
            queue: queue)
    }
}

private actor BulkSourceReadGate {
    private(set) var hasStarted = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async {
        hasStarted = true
        if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}

private struct HeldBulkSourceResolver: BackupResourceResolving {
    let inner: ScriptedBackupResolver
    let gate: BulkSourceReadGate
    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        await gate.hold()
        return try await inner.resolve(entry)
    }
}

private struct NetworkChangingBulkResolver: BackupResourceResolving {
    let inner: ScriptedBackupResolver
    let runtime: LibraryRuntimeState
    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        try await inner.resolve(entry)
    }
    func resolve(
        _ entry: UploadBackupSyncQueueEntry, onPreparationProgress: @escaping BackupResourcePreparationHandler,
        readAdmission: @escaping BackupResourceReadAdmission
    ) async throws -> BackupResolvedResource? {
        try readAdmission(.sourceRead)
        runtime.update { $0.network = LibraryNetworkState(isReachable: true, isExpensive: true) }
        try readAdmission(.sourceRead)
        return try await inner.resolve(entry)
    }
}

private struct SwappedBulkSourceResolver: BackupResourceResolving {
    let inner: ScriptedBackupResolver
    func resolve(_ entry: UploadBackupSyncQueueEntry) async throws -> BackupResolvedResource? {
        let other = UploadBackupSyncQueueEntry(
            source: .init(kind: .photoLibraryAsset, identifier: "other-photo"), revision: entry.revision,
            originalFilename: entry.originalFilename, updatedAt: entry.updatedAt)
        return try await inner.resolve(other)
    }
}

private final class BulkControllerSnapshotGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var started = false
    var hasStarted: Bool { lock.withLock { started } }
    func holdOnce() {
        let shouldHold = lock.withLock {
            if started { return false }
            started = true
            return true
        }
        if shouldHold { _ = semaphore.wait(timeout: .now() + 5) }
    }
    func release() { semaphore.signal() }
}
