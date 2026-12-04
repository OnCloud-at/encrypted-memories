import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

final class BackupStatusProjectorTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [BackupStatusProjection] = []

        func append(_ projection: BackupStatusProjection) {
            lock.withLock { storage.append(projection) }
        }

        var values: [BackupStatusProjection] {
            lock.withLock { storage }
        }
    }

    private var tempDirectory: URL!
    private var queue: UploadBackupSyncQueueManifestStore!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-status-projector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(
                url: tempDirectory.appendingPathComponent("queue.sqlite")
            ))
    }

    override func tearDownWithError() throws {
        queue?.close()
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    func testB1UnknownSummaryPreservesLastPublishedProjection() async throws {
        let inner = try XCTUnwrap(queue)
        XCTAssertTrue(inner.upsert(entry(id: "kept", state: .discovered)))
        let healthyProbe = SpyQueueStore(inner: inner, log: BackupEventLog())
        let projector = BackupStatusProjector(queue: healthyProbe)
        let generation = UUID()
        let recorder = Recorder()
        await projector.start(generation: generation, context: BackupStatusProjectionContext(isRunning: true)) {
            recorder.append($0)
        }
        let previous = try XCTUnwrap(recorder.values.last)
        let publications = recorder.values.count
        let fault = try SQLiteReadInterrupt(in: inner, matching: "SELECT state, source_kind")
        defer { fault.stop() }

        let result = await projector.projectNow(
            context: BackupStatusProjectionContext(isRunning: true), generation: generation, revision: 1)

        XCTAssertTrue(fault.fired)
        XCTAssertTrue(healthyProbe.isOperational())
        XCTAssertNil(result, "An unknown summary must not publish a guessed empty backup")
        XCTAssertEqual(recorder.values.count, publications)
        XCTAssertEqual(recorder.values.last?.progress.total, previous.progress.total)
        await projector.stop()
    }

    func testAFailedParkedReadPublishesNoProjection() async throws {
        let inner = try XCTUnwrap(queue)
        var row = entry(id: "parked", state: .failed)
        row.lastError = BackupIssueRecord(kind: .permission, detail: "").persistedValue
        XCTAssertTrue(inner.upsert(row))
        let projector = BackupStatusProjector(queue: inner)
        let generation = UUID()
        let recorder = Recorder()
        await projector.start(generation: generation, context: BackupStatusProjectionContext()) {
            recorder.append($0)
        }
        XCTAssertEqual(recorder.values.last?.status.needsAttentionCount, 1)
        let publications = recorder.values.count
        let fault = try SQLiteReadInterrupt(in: inner, matching: "SELECT state, last_error FROM backup_sync_queue")
        defer { fault.stop() }

        let result = await projector.projectNow(
            context: BackupStatusProjectionContext(), generation: generation, revision: 1)

        XCTAssertTrue(fault.fired)
        XCTAssertNil(result, "A summary without its attention split must not publish every parked photo as calm")
        XCTAssertEqual(recorder.values.count, publications)
        await projector.stop()
    }

    func testStopReleasesTheProjectorAndItsCallbackOwner() async {
        var projector: BackupStatusProjector? = BackupStatusProjector(queue: queue)
        var recorder: Recorder? = Recorder()
        weak var releasedProjector = projector
        weak var releasedRecorder = recorder
        await projector?.start(generation: UUID(), context: BackupStatusProjectionContext()) { [recorder] projection in
            recorder?.append(projection)
        }
        recorder = nil
        await projector?.stop()
        XCTAssertNil(releasedRecorder, "Stop must detach the callback owner")
        projector = nil
        XCTAssertNil(releasedProjector)
    }

    func testStartProjectsDurableQueueTruth() async throws {
        XCTAssertTrue(queue.upsert(entry(id: "durable", state: .discovered)))
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        let recorder = Recorder()

        await projector.start(
            generation: generation,
            context: BackupStatusProjectionContext()
        ) { projection in
            recorder.append(projection)
        }

        let projection = try XCTUnwrap(recorder.values.last)
        XCTAssertEqual(projection.generation, generation)
        XCTAssertEqual(projection.progress.total, 1)
        XCTAssertEqual(projection.progress.waiting, 1)
        XCTAssertEqual(projection.status.phase, .waiting)
        await projector.stop()
    }

    func testThePhotoBarNeverFallsWhenTheQueueAndTransfersGrow() async throws {
        let rows =
            (0..<32).map { entry(id: "safe-\($0)", state: .completed) }
            + (0..<67).map { entry(id: "waiting-\($0)", state: .discovered) }
            + [entry(id: "sending", state: .uploading)]
        XCTAssertTrue(queue.upsertBatch(rows))
        let projector = BackupStatusProjector(queue: queue, coalescingInterval: 0)
        let generation = UUID()
        let context = BackupStatusProjectionContext(
            isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
        await projector.start(generation: generation, context: context) { _ in }
        var live = BackupSyncProgress()
        live.isRunning = true
        live.activeTransfer = .init(
            activeItemCount: 1, completedBytes: 32, totalBytes: 100, completedItemEquivalents: 0.32)
        projector.submit(live, generation: generation)
        await projector.drainSubmittedEvents()
        let first = await projector.projectNow(context: context, generation: generation, revision: 1)
        let firstStatus = try XCTUnwrap(first?.status)
        XCTAssertEqual(firstStatus.backedUp, 32)
        XCTAssertEqual(firstStatus.backupTargetCount, 100)
        XCTAssertEqual(BackupStatusPresentation(firstStatus).progressFraction, 0.32)

        XCTAssertTrue(queue.upsertBatch((0..<100).map { entry(id: "added-\($0)", state: .discovered) }))
        live.activeTransfer = .init(
            activeItemCount: 2, completedBytes: 32, totalBytes: 200, completedItemEquivalents: 0.32)
        projector.submit(live, generation: generation)
        await projector.drainSubmittedEvents()
        let next = await projector.projectNow(context: context, generation: generation, revision: 2)
        let nextStatus = try XCTUnwrap(next?.status)
        XCTAssertEqual(nextStatus.backedUp, 32)
        XCTAssertEqual(nextStatus.backupTargetCount, 200)
        XCTAssertEqual(
            BackupStatusPresentation(nextStatus).progressFraction, 0.32,
            "New work must not lower the visible photo backup bar")
        XCTAssertTrue(queue.upsertBatch((0..<32).map { entry(id: "waiting-\($0)", state: .completed) }))
        let caughtUp = await projector.projectNow(context: context, generation: generation, revision: 3)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(caughtUp?.status)).progressFraction, 0.32)
        XCTAssertTrue(queue.upsertBatch((32..<34).map { entry(id: "waiting-\($0)", state: .completed) }))
        let advanced = await projector.projectNow(context: context, generation: generation, revision: 4)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(advanced?.status)).progressFraction, 0.33)
        XCTAssertEqual(queue.removeSources(kind: .photoLibraryAsset, identifiers: (0..<100).map { "added-\($0)" }), 100)
        let shrunk = await projector.projectNow(context: context, generation: generation, revision: 5)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(shrunk?.status)).progressFraction, 0.66)
        XCTAssertTrue(setQueueState(id: "safe-0", state: .discovered))
        let edited = await projector.projectNow(context: context, generation: generation, revision: 6)
        XCTAssertEqual(edited?.status.backedUp, 65)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(edited?.status)).progressFraction, 0.66)
        await projector.stop()
    }

    func testScanningWithActiveBytesShowsOnlyTheCheckingIndicator() async throws {
        XCTAssertTrue(queue.upsert(entry(id: "sending-during-scan", state: .uploading)))
        let projector = BackupStatusProjector(queue: queue, coalescingInterval: 0)
        let generation = UUID()
        let context = BackupStatusProjectionContext(
            isScanning: true, isRunning: true, photoDisplay: .init(cycleID: UUID()))
        await projector.start(generation: generation, context: context) { _ in }
        var live = BackupSyncProgress()
        live.isRunning = true
        live.activeTransfer = .init(
            activeItemCount: 1, completedBytes: 32, totalBytes: 100, completedItemEquivalents: 0.32)
        projector.submit(live, generation: generation)
        await projector.drainSubmittedEvents()
        let projected = await projector.projectNow(context: context, generation: generation, revision: 1)
        let display = BackupStatusPresentation(try XCTUnwrap(projected?.status))
        XCTAssertTrue(display.isActive)
        XCTAssertEqual(display.accessory, .activity)
        XCTAssertNil(display.progressFraction, "An incomplete scan must never show a byte progress bar")
        XCTAssertNil(display.localizedSubtitle)
        await projector.stop()
    }

    func testPhotoScanKnowledgeHidesImmediatelyAndCancellationDoesNotRevealTheHeldBar() async throws {
        XCTAssertTrue(
            queue.upsertBatch(
                (0..<4).map { entry(id: "known-\($0)", state: .completed) }
                    + (0..<6).map { entry(id: "pending-\($0)", state: .discovered) }))
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        var context = BackupStatusProjectionContext(
            isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
        await projector.start(generation: generation, context: context) { _ in }
        let known = await projector.projectNow(context: context, generation: generation, revision: 1)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(known?.status)).progressFraction, 0.4)

        // Admission is unknown even before scan setup changes the raw scanning flag.
        context.photoDisplay?.scanFinished = false
        let admitted = await projector.projectNow(context: context, generation: generation, revision: 2)
        let admissionStatus = try XCTUnwrap(admitted?.status)
        let admission = BackupStatusPresentation(admissionStatus)
        XCTAssertEqual(admissionStatus.totalConsidered, 10, "Display knowledge must not rewrite raw totals")
        XCTAssertTrue(admission.isActive)
        XCTAssertEqual(admission.accessory, .activity)
        XCTAssertNil(admission.progressFraction)
        XCTAssertNil(admission.localizedSubtitle)

        context.isScanning = true
        _ = await projector.projectNow(context: context, generation: generation, revision: 3)
        context.isScanning = false  // A cancelled scan cleans up without a successful outcome.
        let cancelled = await projector.projectNow(context: context, generation: generation, revision: 4)
        XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(cancelled?.status)).progressFraction)
        XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(cancelled?.status)).localizedSubtitle)

        XCTAssertTrue(queue.upsertBatch((0..<10).map { entry(id: "new-\($0)", state: .discovered) }))
        context.photoDisplay?.scanFinished = true
        let succeeded = await projector.projectNow(context: context, generation: generation, revision: 5)
        let display = BackupStatusPresentation(try XCTUnwrap(succeeded?.status))
        XCTAssertEqual(display.total, 20)
        XCTAssertEqual(display.backedUp, 4)
        XCTAssertEqual(display.progressFraction, 0.4, "Later scans retain the single internal watermark")
        await projector.stop()
    }

    func testPhotoPauseFreezesTheBarWhileActualCountsChange() async throws {
        XCTAssertTrue(
            queue.upsertBatch(
                (0..<10).map {
                    entry(id: "pause-\($0)", state: $0 < 2 ? .completed : .discovered)
                }))
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        var context = BackupStatusProjectionContext(
            isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
        await projector.start(generation: generation, context: context) { _ in }
        context.isUserPaused = true
        XCTAssertTrue(queue.upsert(entry(id: "pause-2", state: .completed)))
        let paused = await projector.projectNow(context: context, generation: generation, revision: 1)
        let status = try XCTUnwrap(paused?.status)
        XCTAssertEqual(status.phase, .paused)
        XCTAssertEqual(status.totalConsidered, 10)
        XCTAssertEqual(BackupStatusPresentation(status).backedUp, 3)
        XCTAssertEqual(BackupStatusPresentation(status).progressFraction, 0.2)
        XCTAssertTrue(queue.upsertBatch((0..<10).map { entry(id: "pause-added-\($0)", state: .discovered) }))
        let grown = await projector.projectNow(context: context, generation: generation, revision: 2)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(grown?.status)).progressFraction, 0.2)
        context.photoDisplay?.scanFinished = false
        let unknown = await projector.projectNow(context: context, generation: generation, revision: 3)
        XCTAssertEqual(unknown?.status.phase, .paused, "Raw pause precedence is unchanged")
        XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(unknown?.status)).progressFraction)
        XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(unknown?.status)).localizedSubtitle)
        context.isUserPaused = false
        let resumedScan = await projector.projectNow(context: context, generation: generation, revision: 4)
        XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(resumedScan?.status)).progressFraction)
        context.photoDisplay?.scanFinished = true
        let resumed = await projector.projectNow(context: context, generation: generation, revision: 5)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(resumed?.status)).progressFraction, 0.2)
        await projector.stop()
    }

    func testOnlyAnIdleTerminalPassResetsThePhotoWatermark() async throws {
        XCTAssertTrue(queue.upsertBatch((0..<10).map { entry(id: "terminal-\($0)", state: .discovered) }))
        // A failed row asks the person only for a cause that the person can fix, so these rows lack photo access.
        func parked(_ id: String, _ state: UploadBackupSyncQueueState) -> UploadBackupSyncQueueEntry {
            var row = entry(id: id, state: state)
            if state == .failed { row.lastError = BackupIssueRecord(kind: .permission, detail: "").persistedValue }
            return row
        }
        for terminal in [UploadBackupSyncQueueState.failed, .completed] {
            for index in 0..<10 {
                XCTAssertTrue(setQueueState(id: "terminal-\(index)", state: index < 8 ? .completed : .discovered))
            }
            let projector = BackupStatusProjector(queue: queue)
            let generation = UUID()
            var context = BackupStatusProjectionContext(
                isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
            await projector.start(generation: generation, context: context) { _ in }
            XCTAssertTrue(queue.upsertBatch((8..<10).map { parked("terminal-\($0)", terminal) }))
            let runningTerminal = await projector.projectNow(context: context, generation: generation, revision: 1)
            XCTAssertEqual(runningTerminal?.status.phase, terminal == .failed ? .needsAttention : .completed)
            XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(runningTerminal?.status)).progressFraction)
            for index in 0..<10 {
                XCTAssertTrue(setQueueState(id: "terminal-\(index)", state: index < 4 ? .completed : .discovered))
            }
            let microDrain = await projector.projectNow(context: context, generation: generation, revision: 2)
            XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(microDrain?.status)).progressFraction, 0.8)

            XCTAssertTrue(queue.upsertBatch((4..<10).map { parked("terminal-\($0)", terminal) }))
            context.isRunning = false
            let idleTerminal = await projector.projectNow(context: context, generation: generation, revision: 3)
            XCTAssertEqual(idleTerminal?.status.phase, terminal == .failed ? .needsAttention : .completed)
            context.isRunning = true
            for index in 4..<10 {
                XCTAssertTrue(setQueueState(id: "terminal-\(index)", state: .discovered))
            }
            let nextCycle = await projector.projectNow(context: context, generation: generation, revision: 4)
            XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(nextCycle?.status)).progressFraction, 0.4)
            await projector.stop()
        }
    }

    func testPhotoBarCapsWholeLibraryCountsAndAStillRunningPreparationAtPoint99() async throws {
        XCTAssertTrue(
            queue.upsertBatch(
                (0..<10_050).map {
                    entry(id: "large-\($0)", state: $0 < 10_000 ? .completed : .discovered)
                }))
        let projector = BackupStatusProjector(queue: queue, coalescingInterval: 0)
        let generation = UUID()
        let context = BackupStatusProjectionContext(
            isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
        await projector.start(generation: generation, context: context) { _ in }
        let incremental = await projector.projectNow(context: context, generation: generation, revision: 1)
        let display = BackupStatusPresentation(try XCTUnwrap(incremental?.status))
        XCTAssertEqual(display.progressFraction, 0.99)
        XCTAssertEqual(display.backedUp, 10_000)
        XCTAssertEqual(display.total, 10_050)
        XCTAssertTrue(queue.upsertBatch((10_000..<10_050).map { entry(id: "large-\($0)", state: .completed) }))
        var live = BackupSyncProgress()
        live.remoteIndexPreparation = .init(phase: .loading)
        projector.submit(live, generation: generation)
        await projector.drainSubmittedEvents()
        let preparing = await projector.projectNow(context: context, generation: generation, revision: 2)
        let preparingStatus = try XCTUnwrap(preparing?.status)
        XCTAssertEqual(preparingStatus.phase, .checking)
        XCTAssertEqual(preparingStatus.backedUp, preparingStatus.backupTargetCount)
        XCTAssertEqual(BackupStatusPresentation(preparingStatus).progressFraction, 0.99)
        await projector.stop()
    }

    func testPhotoBarHidesAnEmptyTargetWithoutDiscardingItsWatermark() async throws {
        let identifiers = (0..<10).map { "empty-target-\($0)" }
        XCTAssertTrue(
            queue.upsertBatch(
                identifiers.enumerated().map {
                    entry(id: $0.element, state: $0.offset < 4 ? .completed : .discovered)
                }))
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        let context = BackupStatusProjectionContext(
            isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
        await projector.start(generation: generation, context: context) { _ in }
        XCTAssertEqual(queue.removeSources(kind: .photoLibraryAsset, identifiers: identifiers), 10)
        var live = BackupSyncProgress()
        live.remoteIndexPreparation = .init(phase: .loading)
        projector.submit(live, generation: generation)
        await projector.drainSubmittedEvents()
        let empty = await projector.projectNow(context: context, generation: generation, revision: 1)
        let emptyStatus = try XCTUnwrap(empty?.status)
        XCTAssertEqual(emptyStatus.phase, .checking)
        XCTAssertEqual(emptyStatus.backupTargetCount, 0)
        XCTAssertNil(BackupStatusPresentation(emptyStatus).progressFraction)
        XCTAssertNil(BackupStatusPresentation(emptyStatus).localizedSubtitle)
        XCTAssertTrue(
            queue.upsertBatch(
                identifiers.enumerated().map {
                    entry(id: $0.element, state: $0.offset < 1 ? .completed : .discovered)
                }))
        let restored = await projector.projectNow(context: context, generation: generation, revision: 2)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(restored?.status)).progressFraction, 0.4)
        await projector.stop()
    }

    func testUnmanagedFolderProjectionKeepsRawProgressDefaults() async throws {
        XCTAssertTrue(
            queue.upsertBatch(
                [entry(id: "folder-safe", state: .completed), entry(id: "folder-active", state: .uploading)]))
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        await projector.start(generation: generation, context: .init()) { _ in }
        for (index, context) in [
            BackupStatusProjectionContext(isScanning: true, isRunning: true),
            BackupStatusProjectionContext(isRunning: true),
            BackupStatusProjectionContext(isRunning: true, isUserPaused: true),
            BackupStatusProjectionContext(),
        ].enumerated() {
            let projection = await projector.projectNow(
                context: context, generation: generation, revision: UInt64(index + 1))
            let result = try XCTUnwrap(projection)
            let raw = BackupStatus(
                progress: result.progress, isScanning: context.isScanning, isUserPaused: context.isUserPaused)
            XCTAssertNil(result.status.photoDisplayProgress)
            XCTAssertEqual(result.status, raw)
        }
        await projector.stop()
    }

    func testPhotoCycleIdentityAndStaleContextsCannotRestoreOldKnowledge() async throws {
        XCTAssertTrue(
            queue.upsertBatch(
                (0..<10).map {
                    entry(id: "identity-\($0)", state: $0 < 4 ? .completed : .discovered)
                }))
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        let old = BackupStatusProjectionContext(
            isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
        await projector.start(generation: generation, context: old) { _ in }
        let fresh = BackupStatusProjectionContext(isRunning: true, photoDisplay: .init(cycleID: UUID()))
        let reset = await projector.projectNow(context: fresh, generation: generation, revision: 2)
        XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(reset?.status)).progressFraction)
        let staleRevision = await projector.projectNow(context: old, generation: generation, revision: 1)
        XCTAssertNil(staleRevision)
        let staleGeneration = await projector.projectNow(context: old, generation: UUID(), revision: 3)
        XCTAssertNil(staleGeneration)
        for index in 2..<4 {
            XCTAssertTrue(setQueueState(id: "identity-\(index)", state: .discovered))
        }
        var succeeded = fresh
        succeeded.photoDisplay?.scanFinished = true
        let lower = await projector.projectNow(context: succeeded, generation: generation, revision: 3)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(lower?.status)).progressFraction, 0.2)
        await projector.stop()
    }

    func testANewProjectorStartsUnknownAndDoesNotRestoreThePreviousWatermark() async throws {
        XCTAssertTrue(
            queue.upsertBatch(
                (0..<10).map {
                    entry(id: "relaunch-\($0)", state: $0 < 4 ? .completed : .discovered)
                }))
        let context = BackupStatusProjectionContext(
            isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
        let first = BackupStatusProjector(queue: queue)
        let firstGeneration = UUID()
        await first.start(generation: firstGeneration, context: context) { _ in }
        for index in 2..<4 {
            XCTAssertTrue(setQueueState(id: "relaunch-\(index)", state: .discovered))
        }
        let held = await first.projectNow(context: context, generation: firstGeneration, revision: 1)
        let reopened = BackupStatusPresentation(try XCTUnwrap(held?.status))
        XCTAssertEqual(reopened.progressFraction, 0.4, "Reopening presentation does not reset the controller")
        await first.stop()

        let relaunched = BackupStatusProjector(queue: queue)
        let generation = UUID()
        var unknown = context
        unknown.photoDisplay?.scanFinished = false
        await relaunched.start(generation: generation, context: unknown) { _ in }
        let initial = await relaunched.projectNow(context: unknown, generation: generation, revision: 1)
        XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(initial?.status)).progressFraction)
        XCTAssertNil(BackupStatusPresentation(try XCTUnwrap(initial?.status)).localizedSubtitle)
        let scanned = await relaunched.projectNow(context: context, generation: generation, revision: 2)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(scanned?.status)).progressFraction, 0.2)
        await relaunched.stop()
    }

    func testPauseAfterRelaunchKeepsCountsHiddenUntilAScanSucceeds() async throws {
        XCTAssertTrue(
            queue.upsertBatch(
                (0..<10).map {
                    entry(id: "paused-relaunch-\($0)", state: $0 < 4 ? .completed : .discovered)
                }))
        let first = BackupStatusProjector(queue: queue)
        let firstGeneration = UUID()
        var context = BackupStatusProjectionContext(
            isRunning: true, photoDisplay: .init(cycleID: UUID(), scanFinished: true))
        await first.start(generation: firstGeneration, context: context) { _ in }
        context.isUserPaused = true
        let paused = await first.projectNow(context: context, generation: firstGeneration, revision: 1)
        XCTAssertEqual(BackupStatusPresentation(try XCTUnwrap(paused?.status)).progressFraction, 0.4)
        await first.stop()

        let relaunched = BackupStatusProjector(queue: queue)
        let generation = UUID()
        context.isRunning = false
        context.photoDisplay = .init(cycleID: UUID())
        await relaunched.start(generation: generation, context: context) { _ in }
        let initial = await relaunched.projectNow(context: context, generation: generation, revision: 1)
        let display = BackupStatusPresentation(try XCTUnwrap(initial?.status))
        XCTAssertEqual(display.headlineKey, "backup.phase_paused")
        XCTAssertEqual(display.accessory, .paused)
        XCTAssertFalse(display.isActive)
        XCTAssertNil(display.progressFraction)
        XCTAssertNil(display.localizedSubtitle)
        await relaunched.stop()
    }

    func testEveryQueueCounterReplacesRunnerCountsAndKeepsLiveProgress() async throws {
        let extraRows: [UploadBackupSyncQueueState: Int] = [.alreadyBackedUp: 12, .blockedByDraft: 10, .paused: 2]
        for (index, state) in UploadBackupSyncQueueState.allCases.enumerated() {
            for row in 0..<(index + 1 + extraRows[state, default: 0]) {
                XCTAssertTrue(queue.upsert(entry(id: "counter-\(index)-\(row)", state: state)))
            }
        }
        var recheck = entry(id: "acknowledged-recheck", state: .discovered)
        recheck.lastError = BackupIssueRecord(kind: .sourceMissing, detail: "missing").persistedValue
        XCTAssertTrue(queue.upsert(recheck))
        let summary = try XCTUnwrap(queue.summary())
        let seeded = BackupSyncProgress(summary: summary, currentItemName: "seed", isRunning: true)
        XCTAssertEqual(seeded.currentItemName, "seed")
        XCTAssertTrue(seeded.isRunning)
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        let recorder = Recorder()
        await projector.start(generation: generation, context: BackupStatusProjectionContext(isRunning: true)) {
            recorder.append($0)
        }
        var live = BackupSyncProgress()
        live.currentItemName = "live"
        live.transferredByteCount = 123
        live.activeExecutionItemEquivalents = 0.5
        live.leavesNoUploadWork = true
        live.activeTransfer = BackupActiveTransferProgress(
            activeItemCount: 1, completedBytes: 2, totalBytes: 4, completedItemEquivalents: 0.5)
        projector.submit(live, generation: generation)
        let published = await waitUntil { recorder.values.last?.progress.currentItemName == "live" }
        XCTAssertTrue(published)
        let projected = try XCTUnwrap(recorder.values.last?.progress)
        let expectedCounts = [178, 14, 5, 9, 13, 10, 21, 11, 12, 23, 29, 17, 1, 19]
        XCTAssertEqual(Set(expectedCounts).count, 14, "Every counter expectation must be distinct to detect swaps")
        for progress in [seeded, projected] {
            let actualCounts = [
                progress.total, progress.waiting, progress.uploadQueued, progress.checking, progress.uploading,
                progress.uploaded, progress.alreadyBackedUp, progress.skippedRemoteDeletions, progress.sourceMissing,
                progress.blocked, progress.failed, progress.dismissedFailures, progress.pendingSourceRechecks,
                progress.paused,
            ]
            XCTAssertEqual(actualCounts, expectedCounts)
        }
        XCTAssertEqual(projected.transferredByteCount, live.transferredByteCount)
        XCTAssertEqual(projected.activeExecutionItemEquivalents, live.activeExecutionItemEquivalents)
        XCTAssertEqual(projected.activeTransfer, live.activeTransfer)
        XCTAssertEqual(projected.leavesNoUploadWork, live.leavesNoUploadWork)
        await projector.stop()
    }

    func testStaleGenerationIsDiscarded() async throws {
        XCTAssertTrue(queue.upsert(entry(id: "generation", state: .discovered)))
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        let recorder = Recorder()

        await projector.start(
            generation: generation,
            context: BackupStatusProjectionContext(isRunning: true)
        ) { projection in
            recorder.append(projection)
        }
        let initialCount = recorder.values.count

        var progress = BackupSyncProgress(summary: queue.summary()!, isRunning: true)
        progress.currentItemName = "current.heic"
        projector.submit(progress, generation: UUID())
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(recorder.values.count, initialCount)

        projector.submit(progress, generation: generation)
        let accepted = await waitUntil {
            recorder.values.last?.progress.currentItemName == "current.heic"
        }
        XCTAssertTrue(accepted)
        XCTAssertEqual(recorder.values.last?.progress.currentItemName, "current.heic")
        await projector.stop()
    }

    func testCountTicksCoalesceButTerminalStatePublishesImmediately() async throws {
        let row = entry(id: "coalesce", state: .discovered)
        XCTAssertTrue(queue.upsert(row))
        let projector = BackupStatusProjector(queue: queue, coalescingInterval: 0.15)
        let generation = UUID()
        let recorder = Recorder()

        await projector.start(
            generation: generation,
            context: BackupStatusProjectionContext(isRunning: true)
        ) { projection in
            recorder.append(projection)
        }

        var progress = BackupSyncProgress(summary: queue.summary()!, isRunning: true)
        progress.currentItemName = "tick-0"
        projector.submit(progress, generation: generation)
        let becameActive = await waitUntil {
            recorder.values.last?.progress.currentItemName == "tick-0"
        }
        XCTAssertTrue(becameActive)
        let countAfterPhaseChange = recorder.values.count

        for index in 1...50 {
            progress.currentItemName = "tick-\(index)"
            progress.activeExecutionItemEquivalents = Double(index) / 100
            projector.submit(progress, generation: generation)
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        let afterTicks = recorder.values
        XCTAssertLessThanOrEqual(afterTicks.count, countAfterPhaseChange + 2)
        XCTAssertEqual(afterTicks.last?.progress.currentItemName, "tick-50")

        XCTAssertTrue(
            queue.updateState(
                source: row.source,
                revision: row.revision,
                state: .completed,
                attempts: 0,
                lastError: nil,
                updatedAt: Date()
            ))
        progress.isRunning = false
        progress.waiting = 0
        progress.uploaded = 1
        projector.submit(progress, generation: generation)
        _ = await projector.projectNow(
            context: BackupStatusProjectionContext(isRunning: false),
            generation: generation,
            revision: 1
        )
        let becameTerminal = await waitUntil {
            recorder.values.last?.status.phase == .completed
        }
        XCTAssertTrue(becameTerminal)
        XCTAssertEqual(recorder.values.last?.progress.uploaded, 1)
        await projector.stop()
    }

    func testTerminalQueueClearsStaleTransferWhileControllerRunFinishes() async throws {
        let row = entry(id: "terminal-tail", state: .uploading)
        XCTAssertTrue(queue.upsert(row))
        let projector = BackupStatusProjector(queue: queue, coalescingInterval: 0)
        let generation = UUID()
        let recorder = Recorder()

        await projector.start(
            generation: generation,
            context: BackupStatusProjectionContext(isRunning: true)
        ) { projection in
            recorder.append(projection)
        }

        var live = BackupSyncProgress(summary: queue.summary()!, isRunning: true)
        live.activeTransfer = BackupActiveTransferProgress(
            activeItemCount: 1,
            completedBytes: 75,
            totalBytes: 100,
            completedItemEquivalents: 0.75
        )
        live.activeExecutionItemEquivalents = 0.75
        projector.submit(live, generation: generation)
        let transferPublished = await waitUntil { recorder.values.last?.progress.activeTransfer != nil }
        XCTAssertTrue(transferPublished)

        XCTAssertTrue(
            queue.updateState(
                source: row.source,
                revision: row.revision,
                state: .completed,
                attempts: 0,
                lastError: nil,
                updatedAt: Date()
            ))
        let projected = await projector.projectNow(
            context: BackupStatusProjectionContext(isRunning: true),
            generation: generation,
            revision: 1
        )
        let terminal = try XCTUnwrap(projected)

        XCTAssertEqual(terminal.progress.uploaded, 1)
        XCTAssertNil(terminal.progress.activeTransfer)
        XCTAssertEqual(terminal.progress.activeExecutionItemEquivalents, 0)
        XCTAssertEqual(terminal.status.phase, .completed)
        XCTAssertFalse(terminal.status.isActive)
        await projector.stop()
    }

    /// A backend error is stored as remoteService also when it is local or a sign-in failure. Only a temporary Proton
    /// failure counts automatic retries, so only that one names Proton in the waiting headline.
    func testOnlyATemporaryProtonFailureWaitsForProton() async throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let due = now.addingTimeInterval(600)
        for (attempt, headline) in [(0, "backup.phase_waiting"), (1, "backup.phase_waiting_proton")] {
            var row = entry(id: "service-\(attempt)", state: .discovered)
            row.updatedAt = due
            row.lastError =
                BackupIssueRecord(
                    kind: .remoteService, detail: "backend", nextAttemptAt: due, automaticRetryAttempt: attempt
                ).persistedValue
            XCTAssertTrue(queue.upsert(row))
            let projector = BackupStatusProjector(queue: queue, now: { now })
            let recorder = Recorder()
            await projector.start(generation: UUID(), context: .init()) { recorder.append($0) }
            let projection = try XCTUnwrap(recorder.values.last)
            XCTAssertEqual(projection.status.outstandingIssue, attempt == 0 ? .unknown : .remoteService)
            XCTAssertEqual(BackupStatusPresentation(projection.status).headlineKey, headline)
            await projector.stop()
            XCTAssertTrue(queue.removeMissingSource(source: row.source, revision: row.revision))
        }
    }

    /// A wait of a week shows once, in the calm line; the waiting line counts only the rows that still wait normally.
    func testALongWaitCountsOnceInTheCalmLineAndNotAsWaiting() async throws {
        let weekOld = BackupIssueRecord(
            kind: .unknown, detail: BackupItemOutcome.sourceUnavailableDetail, automaticRetryAttempt: 3,
            waitingSince: Date().addingTimeInterval(-8 * 24 * 3600))
        for id in ["long-1", "long-2", "long-3"] {
            var row = entry(id: id, state: .discovered)
            row.lastError = weekOld.persistedValue
            XCTAssertTrue(queue.upsert(row))
        }
        for id in ["plain-1", "plain-2"] {
            XCTAssertTrue(queue.upsert(entry(id: id, state: .discovered)))
        }
        let projector = BackupStatusProjector(queue: queue)
        let recorder = Recorder()
        await projector.start(generation: UUID(), context: .init()) { recorder.append($0) }
        let status = try XCTUnwrap(recorder.values.last).status
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(status.phase, .waiting)
        XCTAssertEqual(status.longWaitingCount, 3)
        XCTAssertEqual(display.localizedNotBackedUp, L10n.string("backup.progress_not_backed_up \(3)"))
        XCTAssertEqual(display.waitingCount, 2, "the three long waits are not counted a second time")
        XCTAssertEqual(display.localizedWaitingDetail, L10n.string("backup.detail_waiting \(2)"))
        await projector.stop()
    }

    /// The macOS folder row shows the waiting detail of the status itself, not the presentation's waiting count.
    func testAFolderLongWaitCountsOnceInTheWaitingDetail() async throws {
        let status = try await folderStatus(longWaits: 3, plainWaits: 2)
        XCTAssertEqual(status.phase, .waiting)
        XCTAssertEqual(status.notBackedUpFailedCount, 3, "the folder row's calm line")
        XCTAssertEqual(
            status.localizedDetail, L10n.string("backup.detail_waiting \(2)"),
            "the three long waits are not counted a second time")
    }

    /// A folder whose outstanding rows all wait a week or longer shows them only in the calm line: no "0 files" line.
    func testAFolderWithOnlyLongWaitsShowsNoWaitingLine() async throws {
        let status = try await folderStatus(longWaits: 3, plainWaits: 0)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(status.phase, .waiting)
        XCTAssertEqual(status.notBackedUpFailedCount, 3, "the folder row's calm line")
        XCTAssertNil(status.localizedDetail, "macOS folder row")
        XCTAssertEqual(display.waitingCount, 0)
        XCTAssertNil(display.localizedWaitingDetail, "iOS and iPadOS row")
        XCTAssertEqual(status.titleKey, "backup.phase_waiting", "the headline is unchanged")
        XCTAssertEqual(display.headlineKey, "backup.phase_waiting", "the headline is unchanged")
    }

    /// One plain waiting row next to long waits keeps the line, with the singular count.
    func testAFolderWithOneWaitingFileBesideLongWaitsCountsOneFile() async throws {
        let status = try await folderStatus(longWaits: 3, plainWaits: 1)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(status.phase, .waiting)
        XCTAssertEqual(status.localizedDetail, L10n.string("backup.detail_waiting \(1)"), "macOS folder row")
        XCTAssertEqual(display.localizedWaitingDetail, L10n.string("backup.detail_waiting \(1)"), "iOS and iPadOS row")
    }

    /// A paused row is held by the person, so it is not waiting: the folder row and the shared status count the same files.
    func testAFolderPausedRowIsNotCountedAsWaiting() async throws {
        for index in 0..<2 {
            var row = entry(id: "plain-\(index)", state: .discovered)
            row.source = UploadSourceIdentity(kind: .fileURL, identifier: "/folder/plain-\(index).jpg")
            XCTAssertTrue(queue.upsert(row))
        }
        var paused = entry(id: "paused", state: .paused)
        paused.source = UploadSourceIdentity(kind: .fileURL, identifier: "/folder/paused.jpg")
        XCTAssertTrue(queue.upsert(paused))
        let status = try await projectedStatus()
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(status.phase, .waiting)
        XCTAssertEqual(display.waitingCount, 2, "iOS and iPadOS row")
        XCTAssertEqual(status.localizedDetail, L10n.string("backup.detail_waiting \(2)"), "macOS folder row")
        XCTAssertEqual(status.waitingCount, display.waitingCount, "one rule for both counts")
    }

    /// A library whose outstanding rows all wait a week for Proton promises no retry: a calm headline without a time,
    /// no waiting count, and the calm line counts the rows.
    func testOnlyLongProtonWaitsShowACalmHeadlineWithoutARetryTime() async throws {
        let status = try await protonWaitStatus(longWaits: 3, plainWaits: 0)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(status.phase, .waiting)
        XCTAssertEqual(status.outstandingIssue, .remoteService)
        XCTAssertNotNil(status.nextAttemptAt, "the retries continue")
        XCTAssertEqual(display.headlineKey, "backup.phase_waiting")
        XCTAssertNil(display.nextAttemptAt)
        XCTAssertNil(display.localizedRetryDetail)
        XCTAssertNil(display.localizedWaitingDetail)
        XCTAssertEqual(display.localizedNotBackedUp, L10n.string("backup.progress_not_backed_up \(3)"))
        XCTAssertEqual(status.titleKey, "backup.phase_waiting", "the macOS folder headline is the same")
        XCTAssertNil(status.localizedDetail)
    }

    /// Plain Proton waits next to long waits keep the Proton headline, its retry time and the waiting count.
    func testAMixOfLongAndPlainProtonWaitsKeepsTheProtonHeadline() async throws {
        let status = try await protonWaitStatus(longWaits: 3, plainWaits: 2)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.headlineKey, "backup.phase_waiting_proton")
        XCTAssertEqual(display.nextAttemptAt, status.nextAttemptAt)
        XCTAssertNotNil(display.localizedRetryDetail)
        XCTAssertEqual(display.localizedWaitingDetail, L10n.string("backup.progress_waiting \(2)"))
        XCTAssertEqual(display.localizedNotBackedUp, L10n.string("backup.progress_not_backed_up \(3)"))
    }

    /// One plain Proton wait next to long waits keeps the Proton headline and counts one file.
    func testOnePlainProtonWaitBesideLongWaitsKeepsTheProtonHeadline() async throws {
        let status = try await protonWaitStatus(longWaits: 3, plainWaits: 1)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.headlineKey, "backup.phase_waiting_proton")
        XCTAssertNotNil(display.localizedRetryDetail)
        XCTAssertEqual(display.waitingCount, 1)
        XCTAssertEqual(display.localizedWaitingDetail, L10n.string("backup.progress_waiting \(1)"))
    }

    /// A stored index preparation problem keeps its own headline, retry time and accessory beside week-long waits.
    func testAnIndexProblemKeepsItsHeadlineAndRetryTimeBesideLongWaits() async throws {
        let progress = try await protonWaitProjection(longWaits: 3, plainWaits: 0).progress
        let retryAt = Date().addingTimeInterval(1_800)
        let cases: [(BackupIssueKind, String, BackupStatusPresentation.Accessory)] = [
            (.network, "backup.phase_waiting_network", .waiting),
            (.accountStorage, "backup.phase_waiting_account_storage", .attention),
            (.remoteService, "backup.phase_waiting_proton", .waiting),
        ]
        for (kind, headline, accessory) in cases {
            var raw = progress
            raw.remoteIndexPreparationIssue = BackupIssueRecord(kind: kind, detail: "index", nextAttemptAt: retryAt)
            let status = BackupStatus(progress: raw, isScanning: false)
            XCTAssertEqual(status.phase, .waiting, "\(kind)")
            XCTAssertEqual(status.longWaitingCount, 3, "\(kind)")
            let display = BackupStatusPresentation(status)
            XCTAssertEqual(display.headlineKey, headline, "\(kind)")
            XCTAssertEqual(display.nextAttemptAt, retryAt, "\(kind)")
            XCTAssertNotNil(display.localizedRetryDetail, "\(kind)")
            XCTAssertEqual(display.accessory, accessory, "\(kind)")
        }
    }

    /// A pending Photos recheck is a shorter wait: beside week-long waits the row keeps its retry time.
    func testAPendingPhotosRecheckBesideLongWaitsKeepsTheRetryTime() async throws {
        let due = Date().addingTimeInterval(600)
        var recheck = entry(id: "dismissed", state: .discovered)
        recheck.updatedAt = due
        recheck.lastError =
            BackupIssueRecord(
                kind: .sourceMissing, detail: "source unavailable", nextAttemptAt: due, automaticRetryAttempt: 3
            ).persistedValue
        XCTAssertTrue(queue.upsert(recheck))
        let status = try await protonWaitStatus(longWaits: 3, plainWaits: 0)
        XCTAssertEqual(status.phase, .waiting)
        XCTAssertEqual(status.pendingSourceRechecks, 1)
        XCTAssertEqual(status.longWaitingCount, 3)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.waitingCount, 0)
        XCTAssertNotNil(status.nextAttemptAt)
        XCTAssertEqual(display.nextAttemptAt, status.nextAttemptAt)
        XCTAssertNotNil(display.localizedRetryDetail)
    }

    private static let weekAndADayAgo: TimeInterval = -8 * 24 * 3600

    private func folderStatus(longWaits: Int, plainWaits: Int) async throws -> BackupStatus {
        let weekOld = BackupIssueRecord(
            kind: .unknown, detail: BackupItemOutcome.sourceUnavailableDetail, automaticRetryAttempt: 3,
            waitingSince: Date().addingTimeInterval(Self.weekAndADayAgo))
        func file(_ id: String) -> UploadBackupSyncQueueEntry {
            var row = entry(id: id, state: .discovered)
            row.source = UploadSourceIdentity(kind: .fileURL, identifier: "/folder/\(id).jpg")
            return row
        }
        for index in 0..<longWaits {
            var row = file("long-\(index)")
            row.lastError = weekOld.persistedValue
            XCTAssertTrue(queue.upsert(row))
        }
        for index in 0..<plainWaits {
            XCTAssertTrue(queue.upsert(file("plain-\(index)")))
        }
        return try await projectedStatus()
    }

    private func protonWaitStatus(longWaits: Int, plainWaits: Int) async throws -> BackupStatus {
        try await protonWaitProjection(longWaits: longWaits, plainWaits: plainWaits).status
    }

    /// Library rows that wait for a proven temporary Proton failure; the long ones started more than a week ago.
    private func protonWaitProjection(longWaits: Int, plainWaits: Int) async throws -> BackupStatusProjection {
        let now = Date()
        let due = now.addingTimeInterval(600)
        func row(_ id: String, since: Date) -> UploadBackupSyncQueueEntry {
            var row = entry(id: id, state: .discovered)
            row.updatedAt = due
            row.lastError =
                BackupIssueRecord(
                    kind: .remoteService, detail: "busy", nextAttemptAt: due, automaticRetryAttempt: 3,
                    waitingSince: since
                ).persistedValue
            return row
        }
        for index in 0..<longWaits {
            XCTAssertTrue(queue.upsert(row("long-\(index)", since: now.addingTimeInterval(Self.weekAndADayAgo))))
        }
        for index in 0..<plainWaits {
            XCTAssertTrue(queue.upsert(row("plain-\(index)", since: now.addingTimeInterval(-3600))))
        }
        return try await projection()
    }

    private func projectedStatus() async throws -> BackupStatus {
        try await projection().status
    }

    private func projection() async throws -> BackupStatusProjection {
        let projector = BackupStatusProjector(queue: queue)
        let recorder = Recorder()
        await projector.start(generation: UUID(), context: .init()) { recorder.append($0) }
        let projection = try XCTUnwrap(recorder.values.last)
        await projector.stop()
        return projection
    }

    func testDismissedSourceRechecksUsePhotosWordingWithoutAProblemListAction() async throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let due = now.addingTimeInterval(600)
        var originals: [UploadBackupSyncQueueEntry] = []
        for (index, state) in [UploadBackupSyncQueueState.discovered, .checking].enumerated() {
            var row = entry(id: "dismissed-\(index)", state: state)
            row.updatedAt = due
            row.lastError =
                BackupIssueRecord(
                    kind: .sourceMissing, detail: "source unavailable", nextAttemptAt: due,
                    automaticRetryAttempt: 3
                ).persistedValue
            XCTAssertTrue(queue.upsert(row))
            originals.append(row)
        }
        queue.close()
        queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(url: tempDirectory.appendingPathComponent("queue.sqlite")))
        let projector = BackupStatusProjector(queue: queue, now: { now })
        let generation = UUID()
        let recorder = Recorder()
        await projector.start(generation: generation, context: .init()) { recorder.append($0) }
        let projection = try XCTUnwrap(recorder.values.last)
        let display = BackupStatusPresentation(projection.status)

        XCTAssertEqual(projection.progress.pendingSourceRechecks, 2)
        XCTAssertEqual(projection.progress.dismissedFailures, 2)
        XCTAssertTrue(projection.progress.hasOutstandingWork)
        XCTAssertEqual(projection.status.outstandingCount, 2)
        XCTAssertEqual(projection.status.nextAttemptAt, due)
        XCTAssertEqual(projection.status.phase, .waiting)
        XCTAssertEqual(projection.status.titleKey, "backup.phase_waiting_photos")
        XCTAssertNil(projection.status.localizedDetail)
        XCTAssertEqual(display.headlineKey, "backup.phase_waiting_photos")
        XCTAssertEqual(projection.status.localizedTitle, L10n.string("backup.phase_waiting_photos"))
        XCTAssertEqual(display.localizedHeadline, L10n.string("backup.phase_waiting_photos"))
        XCTAssertFalse(display.isActive)
        XCTAssertEqual(display.waitingCount, 0)
        XCTAssertNil(display.localizedWaitingDetail, "Both native hosts open the list only when this exists")
        XCTAssertNil(display.localizedAttention)
        XCTAssertEqual(display.attentionCount, 0)
        XCTAssertEqual(display.backedUp, 0)
        XCTAssertEqual(display.total, 2)
        XCTAssertEqual(display.nextAttemptAt, due)
        XCTAssertNotNil(display.localizedRetryDetail)
        try assertPhotosWording(display, english: "Waiting to check Photos", german: "Warten auf Prüfung in Fotos")
        XCTAssertEqual(
            BackupAutomaticRetryPlanner.nextAttempt(
                outstandingCount: projection.status.outstandingCount, queueDate: projection.status.nextAttemptAt,
                consecutiveNoProgressRuns: 0, now: now, retryPolicy: BackupRetryPolicy()), due)
        var failures: [BackupFailedItem] = []
        try queue.decisionForEachProblemEntry {
            failures.append(BackupFailedItem(entry: $0))
            return true
        }
        XCTAssertTrue(failures.isEmpty)
        XCTAssertFalse(failures.offersUserRetry)
        for original in originals {
            XCTAssertEqual(try queue.entry(for: original.source, revision: original.revision), original)
        }

        await projector.stop()
    }

    func testActiveDismissedSourceRecheckNamesPhotosInSharedProjection() async throws {
        var marker = entry(id: "active-dismissed", state: .checking)
        marker.lastError = BackupIssueRecord(kind: .sourceMissing, detail: "source unavailable").persistedValue
        XCTAssertTrue(queue.upsert(marker))
        let projector = BackupStatusProjector(queue: queue)
        let recorder = Recorder()
        await projector.start(generation: UUID(), context: .init(isRunning: true)) { recorder.append($0) }
        let running = try XCTUnwrap(recorder.values.last)
        let active = BackupStatusPresentation(running.status)
        XCTAssertEqual(running.status.phase, .checking)
        XCTAssertEqual(running.status.titleKey, "backup.phase_checking_photos")
        XCTAssertEqual(active.headlineKey, "backup.phase_checking_photos")
        XCTAssertEqual(running.status.localizedTitle, L10n.string("backup.phase_checking_photos"))
        XCTAssertEqual(active.localizedHeadline, L10n.string("backup.phase_checking_photos"))
        XCTAssertNil(running.status.localizedDetail)
        XCTAssertTrue(active.isActive)
        XCTAssertEqual(active.detailLayout, .progress)
        XCTAssertNil(active.localizedWaitingDetail)
        XCTAssertNil(active.localizedAttention)
        XCTAssertEqual(active.backedUp, 0)
        XCTAssertEqual(active.total, 1)
        try assertPhotosWording(active, english: "Checking Photos", german: "Fotos wird geprüft")
        await projector.stop()
    }

    func testMixedRechecksKeepOrdinaryWaitingDetailsAndTheirRetryActionRules() async throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var marker = entry(id: "dismissed", state: .discovered)
        marker.updatedAt = now.addingTimeInterval(600)
        marker.lastError = BackupIssueRecord(kind: .sourceMissing, detail: "source unavailable").persistedValue
        var draft = entry(id: "draft", state: .blockedByDraft)
        draft.updatedAt = now.addingTimeInterval(300)
        draft.lastError =
            BackupIssueRecord(
                kind: .remoteDraft, detail: "pending upload", nextAttemptAt: draft.updatedAt
            ).persistedValue
        XCTAssertTrue(queue.upsert(marker))
        XCTAssertTrue(queue.upsert(draft))
        let projector = BackupStatusProjector(queue: queue, now: { now })
        let recorder = Recorder()
        await projector.start(generation: UUID(), context: .init()) { recorder.append($0) }
        let projection = try XCTUnwrap(recorder.values.last)
        let display = BackupStatusPresentation(projection.status)
        XCTAssertEqual(projection.progress.pendingSourceRechecks, 1)
        XCTAssertEqual(projection.status.outstandingCount, 2)
        XCTAssertEqual(display.headlineKey, "backup.phase_waiting_draft")
        XCTAssertEqual(display.waitingCount, 1)
        XCTAssertNotNil(display.localizedWaitingDetail)
        XCTAssertEqual(display.nextAttemptAt, draft.updatedAt)
        var failures: [BackupFailedItem] = []
        try queue.decisionForEachProblemEntry {
            failures.append(BackupFailedItem(entry: $0))
            return true
        }
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?.issue, .remoteDraft)
        XCTAssertFalse(failures.offersUserRetry)
        await projector.stop()
    }

    func testRemoteIndexFailureStillNamesProtonWithoutAnEmptyPerPhotoList() async throws {
        var marker = entry(id: "dismissed", state: .discovered)
        marker.lastError = BackupIssueRecord(kind: .sourceMissing, detail: "source unavailable").persistedValue
        XCTAssertTrue(queue.upsert(marker))
        XCTAssertTrue(
            queue.setRuntimeIssue(
                BackupIssueRecord(kind: .remoteService, detail: "service unavailable"),
                for: .remoteIndexPreparation))
        let projector = BackupStatusProjector(queue: queue)
        let recorder = Recorder()
        await projector.start(generation: UUID(), context: .init()) { recorder.append($0) }
        let projection = try XCTUnwrap(recorder.values.last)
        let display = BackupStatusPresentation(projection.status)
        XCTAssertEqual(projection.status.outstandingCount, 1)
        XCTAssertEqual(display.headlineKey, "backup.phase_waiting_proton")
        XCTAssertNil(display.localizedSystemIssue)
        XCTAssertNil(display.localizedWaitingDetail)
        XCTAssertNil(display.localizedAttention)
        await projector.stop()
    }

    func testPhotosRecheckWordingPreservesPauseScanAndRemoteIndexPrecedence() {
        var progress = BackupSyncProgress()
        progress.total = 2
        progress.uploaded = 1
        progress.dismissedFailures = 1
        progress.pendingSourceRechecks = 1
        progress.outstanding = .init(count: 1, issue: .sourceMissing)
        XCTAssertEqual(BackupStatus(progress: progress, isScanning: true).titleKey, "backup.phase_scanning")
        XCTAssertEqual(
            BackupStatus(progress: progress, isScanning: false, isUserPaused: true).titleKey, "backup.phase_paused")
        progress.isRunning = true
        progress.isPausedByPolicy = true
        XCTAssertEqual(BackupStatus(progress: progress, isScanning: false).titleKey, "backup.phase_paused")
        progress.isWaitingForWiFi = true
        XCTAssertEqual(BackupStatus(progress: progress, isScanning: false).titleKey, "backup.phase_waiting_wifi")
        progress.isPausedByPolicy = false
        progress.isWaitingForWiFi = false
        progress.remoteIndexPreparation = .init(phase: .loading)
        let preparing = BackupStatus(progress: progress, isScanning: false)
        XCTAssertEqual(preparing.titleKey, "backup.phase_checking")
        XCTAssertEqual(BackupStatusPresentation(preparing).headlineKey, "backup.phase_checking")
        XCTAssertNotNil(preparing.localizedDetail)
        progress.remoteIndexPreparation = nil
        progress.isRunning = false
        progress.remoteIndexPreparationFailed = true
        let failed = BackupStatusPresentation(BackupStatus(progress: progress, isScanning: false))
        XCTAssertEqual(failed.headlineKey, "backup.phase_waiting")
        XCTAssertNil(failed.localizedSystemIssue)
        progress.remoteIndexPreparationFailed = false
        progress.remoteIndexPreparationIssue = .init(kind: .remoteService, detail: "service unavailable")
        let issue = BackupStatusPresentation(BackupStatus(progress: progress, isScanning: false))
        XCTAssertEqual(issue.headlineKey, "backup.phase_waiting_proton")
    }

    func testOrdinaryCheckingKeepsItsWordingBesideADismissedRecheck() {
        var progress = BackupSyncProgress()
        progress.total = 2
        progress.dismissedFailures = 1
        progress.pendingSourceRechecks = 1
        progress.waiting = 1
        progress.outstanding = .init(count: 2)
        progress.isRunning = true
        let status = BackupStatus(progress: progress, isScanning: false)
        XCTAssertEqual(status.titleKey, "backup.phase_checking")
        XCTAssertEqual(BackupStatusPresentation(status).headlineKey, "backup.phase_checking")
        XCTAssertNotNil(status.localizedDetail)
    }

    private func assertPhotosWording(
        _ display: BackupStatusPresentation, english: String, german: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        for (language, expected) in [("en", english), ("de", german)] {
            let bundle = L10n.resourceBundle
            let value: String?
            if let path = bundle.path(forResource: language, ofType: "lproj"),
                let localized = Bundle(path: path)
            {
                value = localized.localizedString(forKey: display.headlineKey, value: nil, table: nil)
            } else {
                // SwiftPM copies the catalog as data; Xcode compiles it into language bundles.
                let url = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "xcstrings"))
                let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
                let strings = catalog["strings"] as? [String: Any]
                let entry = strings?[display.headlineKey] as? [String: Any]
                let localizations = entry?["localizations"] as? [String: Any]
                let localization = localizations?[language] as? [String: Any]
                let unit = localization?["stringUnit"] as? [String: Any]
                value = unit?["value"] as? String
            }
            XCTAssertEqual(value, expected, language, file: file, line: line)
        }
    }

    /// Runner ticks publish from the last summary while no connection changed the queue, and read it again after any
    /// change, also one of another connection. A read that fails after a change still publishes nothing.
    func testRunnerTicksReadTheQueueAgainOnlyAfterItChanged() async throws {
        let queue = try XCTUnwrap(self.queue)
        XCTAssertTrue(queue.upsert(entry(id: "first", state: .discovered)))
        let projector = BackupStatusProjector(queue: queue, coalescingInterval: 0)
        let generation = UUID()
        let recorder = Recorder()
        await projector.start(generation: generation, context: BackupStatusProjectionContext(isRunning: true)) {
            recorder.append($0)
        }
        var progress = BackupSyncProgress(summary: try XCTUnwrap(queue.summary()), isRunning: true)
        func tick(_ name: String) async -> Bool {
            progress.currentItemName = name
            projector.submit(progress, generation: generation)
            return await waitUntil { recorder.values.last?.progress.currentItemName == name }
        }
        let warmed = await tick("first tick")
        XCTAssertTrue(warmed)

        let unchangedRead = try SQLiteReadInterrupt(in: queue, matching: "GROUP BY state, source_kind")
        let unchanged = await tick("unchanged queue")
        unchangedRead.stop()
        XCTAssertTrue(unchanged, "an unchanged queue publishes from the kept summary")
        XCTAssertFalse(unchangedRead.fired, "an unchanged queue is not read again")
        XCTAssertEqual(recorder.values.last?.progress.total, 1)

        let other = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(url: tempDirectory.appendingPathComponent("queue.sqlite")))
        defer { other.close() }
        XCTAssertTrue(other.upsert(entry(id: "second", state: .discovered)))
        let afterOtherWrite = await tick("written by another connection")
        XCTAssertTrue(afterOtherWrite)
        XCTAssertEqual(recorder.values.last?.progress.total, 2, "a write of another connection is read")

        let first = entry(id: "first", state: .discovered)
        XCTAssertTrue(
            queue.updateState(
                source: first.source, revision: first.revision, state: .checking, attempts: nil, lastError: nil,
                updatedAt: Date()))
        let afterChecking = await tick("first row checking")
        XCTAssertTrue(afterChecking)
        XCTAssertEqual(recorder.values.last?.progress.checking, 1, "a state update is read")
        XCTAssertTrue(
            queue.updateState(
                source: first.source, revision: first.revision, state: .completed, attempts: nil, lastError: nil,
                updatedAt: Date()))
        let afterCompletion = await tick("first row completed")
        XCTAssertTrue(afterCompletion)
        XCTAssertEqual(recorder.values.last?.progress.uploaded, 1, "the completed row is counted")
        XCTAssertEqual(recorder.values.last?.progress.checking, 0)

        XCTAssertTrue(queue.upsert(entry(id: "third", state: .discovered)))
        let changedRead = try SQLiteReadInterrupt(in: queue, matching: "GROUP BY state, source_kind")
        let published = await tick("changed queue, failed read")
        changedRead.stop()
        XCTAssertTrue(changedRead.fired, "a changed queue is read again")
        XCTAssertFalse(published, "an unknown summary publishes nothing")
        XCTAssertEqual(recorder.values.last?.progress.total, 2)
        await projector.stop()
    }

    /// An explicit projection always reads the queue, also when nothing changed since the last one, so its read can
    /// still report an unknown summary.
    func testAnExplicitProjectionReadsTheUnchangedQueueAgain() async throws {
        let queue = try XCTUnwrap(self.queue)
        XCTAssertTrue(queue.upsert(entry(id: "kept", state: .discovered)))
        let projector = BackupStatusProjector(queue: queue)
        let generation = UUID()
        await projector.start(generation: generation, context: BackupStatusProjectionContext(isRunning: true)) { _ in }
        let read = try SQLiteReadInterrupt(in: queue, matching: "GROUP BY state, source_kind")
        let result = await projector.projectNow(
            context: BackupStatusProjectionContext(isRunning: true), generation: generation, revision: 1)
        read.stop()
        XCTAssertTrue(read.fired, "the explicit projection read the queue")
        XCTAssertNil(result, "an unknown summary publishes nothing")
        await projector.stop()
    }

    private func waitUntil(
        timeout: TimeInterval = 1,
        condition: () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func setQueueState(id: String, state: UploadBackupSyncQueueState) -> Bool {
        let row = entry(id: id, state: state)
        return queue.updateState(
            source: row.source, revision: row.revision, state: state, attempts: nil, lastError: nil, updatedAt: Date())
    }

    /// The index issue that the queue stores reaches the projection. A read of it that fails keeps the issue that the
    /// runner reported and never clears it (#1154).
    func testAStoredIndexIssueReachesTheProjectionAndAFailedReadKeepsTheRunnersIssue() async throws {
        let stored = BackupIssueRecord(kind: .remoteService, detail: "stored")
        XCTAssertTrue(queue.setRuntimeIssue(stored, for: .remoteIndexPreparation))
        let projector = BackupStatusProjector(queue: queue, coalescingInterval: 0)
        let generation = UUID()
        let context = BackupStatusProjectionContext(isRunning: true)
        await projector.start(generation: generation, context: context) { _ in }
        let healthy = await projector.projectNow(context: context, generation: generation, revision: 1)
        XCTAssertEqual(healthy?.progress.remoteIndexPreparationIssue, stored)

        var live = BackupSyncProgress()
        live.isRunning = true
        live.remoteIndexPreparationIssue = BackupIssueRecord(kind: .remoteService, detail: "runner")
        projector.submit(live, generation: generation)
        await projector.drainSubmittedEvents()
        let fault = try SQLiteReadInterrupt(in: queue!, matching: "FROM backup_sync_runtime_issue")
        defer { fault.stop() }
        let failed = await projector.projectNow(context: context, generation: generation, revision: 2)

        XCTAssertTrue(fault.fired)
        XCTAssertEqual(failed?.progress.remoteIndexPreparationIssue?.detail, "runner")
        await projector.stop()
    }

    /// The time of the next attempt comes from the earliest runnable row. A read of that row that fails leaves the
    /// outstanding items without a time instead of guessing one (#1154).
    func testAFailedEarliestRowReadLeavesTheOutstandingItemsWithoutATime() async throws {
        let row = entry(id: "due", state: .discovered)
        XCTAssertTrue(queue.upsert(row))
        let projector = BackupStatusProjector(queue: queue, coalescingInterval: 0)
        let generation = UUID()
        let context = BackupStatusProjectionContext(isRunning: false)
        await projector.start(generation: generation, context: context) { _ in }
        let healthy = await projector.projectNow(context: context, generation: generation, revision: 1)
        let due = try XCTUnwrap(healthy?.progress.outstanding.nextAttemptAt)
        XCTAssertEqual(due.timeIntervalSince1970, row.updatedAt.timeIntervalSince1970, accuracy: 0.001)

        let fault = try SQLiteReadInterrupt(in: queue!, matching: "UNION ALL")
        defer { fault.stop() }
        let failed = await projector.projectNow(context: context, generation: generation, revision: 2)

        XCTAssertTrue(fault.fired)
        let progress = try XCTUnwrap(failed?.progress)
        XCTAssertEqual(progress.outstanding.count, 1)
        XCTAssertNil(progress.outstanding.nextAttemptAt)
        await projector.stop()
    }

    /// The status names a next attempt and a reason only when both rows that decide them were read. A failed read of
    /// either row leaves the outstanding items without a time and a reason: the later re-check of a draft row must not
    /// hide a runnable row that is due now (#1619). Each case uses its own store, so no case sees the failure of
    /// another case. After an unknown runnable read the draft read does not run, even when a fault waits for it.
    func testAFailedReadOfEitherEarliestRowLeavesTheOutstandingItemsWithoutATimeOrReason() async throws {
        final class StatementLog {
            var draftReads = 0
        }
        let due = Date(timeIntervalSince1970: 1_000_000)
        var runnable = entry(id: "due", state: .discovered)
        runnable.updatedAt = due
        var draft = entry(id: "draft", state: .blockedByDraft)
        draft.updatedAt = due.addingTimeInterval(300)
        draft.lastError =
            BackupIssueRecord(
                kind: .remoteDraft, detail: "pending upload", nextAttemptAt: draft.updatedAt
            ).persistedValue
        let runnableRead = "UNION ALL"
        let draftRead = "state='blockedByDraft' ORDER BY"
        let countOnly = BackupOutstandingSnapshot(count: 2)
        // `failing` names the reads that a fault interrupts; `draftReads` is how often the draft read starts.
        let cases: [(name: String, failing: [String], expected: BackupOutstandingSnapshot, draftReads: Int)] = [
            ("both reads complete", [], BackupOutstandingSnapshot(count: 2, issue: .unknown, nextAttemptAt: due), 1),
            ("runnable read unknown, draft row found", [runnableRead], countOnly, 0),
            ("draft read unknown, runnable row found", [draftRead], countOnly, 1),
            ("runnable read unknown: the draft read does not run", [runnableRead, draftRead], countOnly, 0),
        ]
        for (index, testCase) in cases.enumerated() {
            let store = try XCTUnwrap(
                UploadBackupSyncQueueManifestStore(url: tempDirectory.appendingPathComponent("case-\(index).sqlite")))
            defer { store.close() }
            XCTAssertTrue(store.upsert(runnable))
            XCTAssertTrue(store.upsert(draft))
            let projector = BackupStatusProjector(queue: store, coalescingInterval: 0)
            let generation = UUID()
            let context = BackupStatusProjectionContext(isRunning: false)
            await projector.start(generation: generation, context: context) { _ in }
            let failing = testCase.failing
            let log = StatementLog()
            // One shot more than the failing reads keeps the fault watching every statement after its last shot.
            let fault = try SQLiteReadInterrupt(
                in: store,
                matches: { sql in
                    if sql.contains(draftRead) { log.draftReads += 1 }
                    return failing.contains { sql.contains($0) }
                },
                shots: failing.count + 1)
            let projection = await projector.projectNow(context: context, generation: generation, revision: 1)
            fault.stop()
            await projector.stop()

            XCTAssertEqual(fault.fired, !failing.isEmpty, testCase.name)
            XCTAssertEqual(log.draftReads, testCase.draftReads, testCase.name)
            XCTAssertEqual(projection?.progress.outstanding, testCase.expected, testCase.name)
        }
    }

    private func entry(
        id: String,
        state: UploadBackupSyncQueueState
    ) -> UploadBackupSyncQueueEntry {
        UploadBackupSyncQueueEntry(
            source: UploadSourceIdentity(
                kind: .photoLibraryAsset,
                identifier: id,
                resource: .primary
            ),
            revision: UploadBackupRevision(date: Date(timeIntervalSinceReferenceDate: 42)),
            originalFilename: "\(id).heic",
            state: state,
            updatedAt: Date()
        )
    }
}

/// The large first backup guide follows the published status, whether or not the backup settings are open (#275).
extension BackupStatusProjectorTests {
    /// Scan and upload run in parallel: the first status of the pass makes the backup a candidate, photos uploaded
    /// while the scan runs keep it one, and the first check after the scan starts the guide. The backup settings stay closed.
    func testTheGuideFollowsEveryPublishedStatusWithoutABackupView() async throws {
        let suite = "BackupStatusProjectorGuide-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let guide = BackupFirstBackupGuideStore(defaults: defaults)
        let rows = (0..<(BackupFirstBackupGuide.largeBackupThreshold + 40)).map {
            entry(id: "photo-\($0)", state: .queuedForUpload)
        }
        XCTAssertTrue(queue.upsertBatch(rows))
        let projector = BackupStatusProjector(queue: queue, firstBackupGuide: guide)
        let generation = UUID()
        let recorder = Recorder()
        await projector.start(
            generation: generation, context: BackupStatusProjectionContext(isScanning: true, isRunning: true)
        ) { recorder.append($0) }
        XCTAssertEqual(recorder.values.last?.status.firstBackupGuide, .candidate)

        func settle(_ settled: ArraySlice<UploadBackupSyncQueueEntry>, as state: UploadBackupSyncQueueState) {
            for row in settled {
                XCTAssertTrue(
                    queue.updateState(
                        source: row.source, revision: row.revision, state: state, attempts: nil, lastError: nil,
                        updatedAt: Date()))
            }
        }
        settle(rows.prefix(30), as: .completed)
        _ = await projector.projectNow(
            context: BackupStatusProjectionContext(isScanning: true, isRunning: true), generation: generation,
            revision: 1)
        XCTAssertEqual(recorder.values.last?.status.uploaded, 30)
        XCTAssertEqual(recorder.values.last?.status.firstBackupGuide, .candidate, "uploads during the scan count not")

        settle(rows[30..<31], as: .uploading)
        _ = await projector.projectNow(
            context: BackupStatusProjectionContext(isRunning: true), generation: generation, revision: 2)
        XCTAssertEqual(recorder.values.last?.status.phase, .uploading)
        XCTAssertEqual(recorder.values.last?.status.firstBackupGuide, .running)

        settle(rows[30...], as: .completed)
        _ = await projector.projectNow(context: BackupStatusProjectionContext(), generation: generation, revision: 3)
        XCTAssertEqual(recorder.values.last?.status.phase, .completed)
        XCTAssertEqual(recorder.values.last?.status.firstBackupGuide, .completedUnseen)
        XCTAssertEqual(guide.state, .completedUnseen, "the step moved on while the backup settings were closed")
        await projector.stop()
    }

    /// A fresh first backup keeps new photos discovered and claims only a few at a time, so it reports checking while
    /// it uploads. The guide starts there, and the hint shows while the phase is still checking.
    func testTheGuideStartsWhileAFreshFirstBackupStillChecks() async throws {
        let suite = "BackupStatusProjectorGuideChecking-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let guide = BackupFirstBackupGuideStore(defaults: defaults)
        let discovered = (0..<(BackupFirstBackupGuide.largeBackupThreshold + 40)).map {
            entry(id: "discovered-\($0)", state: .discovered)
        }
        XCTAssertTrue(queue.upsertBatch(discovered + [entry(id: "claimed", state: .uploading)]))
        let projector = BackupStatusProjector(queue: queue, firstBackupGuide: guide)
        let generation = UUID()
        let recorder = Recorder()
        await projector.start(
            generation: generation, context: BackupStatusProjectionContext(isScanning: true, isRunning: true)
        ) { recorder.append($0) }
        XCTAssertEqual(recorder.values.last?.status.firstBackupGuide, .candidate)

        _ = await projector.projectNow(
            context: BackupStatusProjectionContext(isRunning: true), generation: generation, revision: 1)

        let status = try XCTUnwrap(recorder.values.last?.status)
        XCTAssertEqual(status.phase, .checking)
        XCTAssertEqual(status.firstBackupGuide, .running)
        XCTAssertTrue(BackupStatusPresentation(status).showsLargeBackupHint)
        await projector.stop()
    }

    /// A count that already reaches the threshold starts the guide while the photo total is still unknown; the row then
    /// reads "Checking" without a bar, and the hint shows. A smaller count keeps the candidate until a scan has counted
    /// every photo.
    func testTheGuideRunsWhileThePhotoTotalIsStillUnknown() async throws {
        let suite = "BackupStatusProjectorGuideUnknownTotal-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let guide = BackupFirstBackupGuideStore(defaults: defaults)
        let discovered = (0..<(BackupFirstBackupGuide.largeBackupThreshold + 40)).map {
            entry(id: "discovered-\($0)", state: .discovered)
        }
        XCTAssertTrue(queue.upsertBatch(Array(discovered.prefix(10)) + [entry(id: "claimed", state: .uploading)]))
        let projector = BackupStatusProjector(queue: queue, firstBackupGuide: guide)
        let generation = UUID()
        let recorder = Recorder()
        let unknown = BackupPhotoDisplayContext(cycleID: UUID())
        await projector.start(
            generation: generation,
            context: BackupStatusProjectionContext(isScanning: true, isRunning: true, photoDisplay: unknown)
        ) { recorder.append($0) }
        _ = await projector.projectNow(
            context: BackupStatusProjectionContext(isRunning: true, photoDisplay: unknown), generation: generation,
            revision: 1)
        XCTAssertEqual(recorder.values.last?.status.phase, .checking)
        XCTAssertEqual(
            recorder.values.last?.status.firstBackupGuide, .candidate, "a small partial count decides nothing")

        XCTAssertTrue(queue.upsertBatch(Array(discovered.dropFirst(10))))
        _ = await projector.projectNow(
            context: BackupStatusProjectionContext(isRunning: true, photoDisplay: unknown), generation: generation,
            revision: 2)

        let status = try XCTUnwrap(recorder.values.last?.status)
        XCTAssertEqual(status.firstBackupGuide, .running)
        XCTAssertEqual(status.photoDisplayProgress?.isTotalKnown, false)
        let display = BackupStatusPresentation(status)
        XCTAssertEqual(display.headlineKey, "backup.phase_checking")
        XCTAssertTrue(display.showsLargeBackupHint)
        XCTAssertNil(display.progressFraction)
        await projector.stop()
    }

    /// A pass that completes while the photo total is unknown, for example after a scan that failed, keeps the guide
    /// running without the hint. The completion after a scan that counted every photo shows the headline.
    func testACompletionWhileThePhotoTotalIsUnknownKeepsTheGuideRunning() async throws {
        let suite = "BackupStatusProjectorGuideUnknownCompletion-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(BackupFirstBackupGuide.State.running.rawValue, forKey: BackupFirstBackupGuide.defaultsKey)
        let guide = BackupFirstBackupGuideStore(defaults: defaults)
        XCTAssertTrue(queue.upsertBatch((0..<20).map { entry(id: "partial-\($0)", state: .completed) }))
        let projector = BackupStatusProjector(queue: queue, firstBackupGuide: guide)
        let generation = UUID()
        let recorder = Recorder()
        let cycle = UUID()
        await projector.start(
            generation: generation,
            context: BackupStatusProjectionContext(photoDisplay: BackupPhotoDisplayContext(cycleID: cycle))
        ) { recorder.append($0) }

        let partial = try XCTUnwrap(recorder.values.last?.status)
        XCTAssertEqual(partial.phase, .completed)
        XCTAssertEqual(partial.photoDisplayProgress?.isTotalKnown, false)
        XCTAssertEqual(partial.firstBackupGuide, .running)
        XCTAssertEqual(guide.state, .running)
        XCTAssertFalse(BackupStatusPresentation(partial).showsLargeBackupHint)

        _ = await projector.projectNow(
            context: BackupStatusProjectionContext(
                photoDisplay: BackupPhotoDisplayContext(cycleID: cycle, scanFinished: true)),
            generation: generation, revision: 1)
        XCTAssertEqual(recorder.values.last?.status.firstBackupGuide, .completedUnseen)
        await projector.stop()
    }

    /// A projector without a guide store, as every backup but the photo library backup has, never touches the guide.
    func testAProjectorWithoutAGuideStoreLeavesTheGuideAlone() async throws {
        XCTAssertTrue(queue.upsert(entry(id: "uploading", state: .uploading)))
        let projector = BackupStatusProjector(queue: queue)
        let recorder = Recorder()
        await projector.start(generation: UUID(), context: BackupStatusProjectionContext(isRunning: true)) {
            recorder.append($0)
        }

        XCTAssertNil(recorder.values.last?.status.firstBackupGuide)
        await projector.stop()
    }
}
