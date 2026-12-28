import Foundation
import XCTest
import os

@testable import PhotosCore

final class DragOutTests: XCTestCase {
    // MARK: - Fixtures

    private func uid(_ n: Int) -> PhotoUID {
        PhotoUID(volumeID: "vol", nodeID: "node-\(n)")
    }

    private func item(_ n: Int) -> PhotoItem {
        PhotoItem(
            uid: uid(n),
            captureTime: Date(timeIntervalSince1970: 1_700_000_000 + Double(n)),
            mediaType: "image/jpeg"
        )
    }

    private var stagingDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("DragOutTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    func testEachSessionStagesInAFreshSubfolderOfTheSharedDragOutFolder() {
        let first = DragOutStager.makeSessionStagingDirectory()
        let second = DragOutStager.makeSessionStagingDirectory()

        XCTAssertNotEqual(first, second, "two sessions must never share a directory")
        for directory in [first, second] {
            let shared = directory.deletingLastPathComponent()
            XCTAssertEqual(shared.lastPathComponent, "DragOut")
            XCTAssertEqual(
                shared.deletingLastPathComponent().standardizedFileURL,
                FileManager.default.temporaryDirectory.standardizedFileURL)
            XCTAssertNotNil(UUID(uuidString: directory.lastPathComponent))
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: directory.path), "the helper names the directory only")
        }
    }

    /// These byte-staging fixtures explicitly keep location; their payloads are not decodable images.
    /// Fake `OriginalFileProvider`: writes a temp file at the given destination, records
    /// concurrent-write peaks, and reports progress in bounded chunks.
    private final class FakeFileProvider: OriginalFileProvider, @unchecked Sendable {
        let bytes: Int
        let chunkDelay: UInt64
        private let peak = PeakCounter()

        init(bytes: Int, chunkDelay: UInt64 = 0) {
            self.bytes = bytes
            self.chunkDelay = chunkDelay
        }

        var peakConcurrent: Int { peak.value }

        func writeOriginal(
            for uid: PhotoUID,
            to destination: URL,
            onProgress: @escaping @Sendable (Double) -> Void
        ) async throws {
            peak.enter()
            defer { peak.leave() }

            FileManager.default.createFile(atPath: destination.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: destination) else {
                throw CocoaError(.fileNoSuchFile)
            }
            defer { try? handle.close() }

            let chunk = 4 * 1024
            let payload = Data(repeating: 0xAB, count: chunk)
            var written = 0
            while written < bytes {
                try Task.checkCancellation()
                try handle.write(contentsOf: payload)
                written += payload.count
                onProgress(Double(min(written, bytes)) / Double(bytes))
                if chunkDelay > 0 {
                    try? await Task.sleep(nanoseconds: chunkDelay)
                }
            }
        }
    }

    /// Synchronous atomic counter (no NSLock inside async contexts).
    private final class PeakCounter: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: CounterState())

        var value: Int { lock.withLock { $0.peak } }

        func enter() {
            lock.withLock { $0.enter() }
        }

        func leave() {
            lock.withLock { $0.leave() }
        }

        private struct CounterState {
            var current = 0
            var peak = 0

            mutating func enter() {
                current += 1
                peak = max(peak, current)
            }

            mutating func leave() {
                current -= 1
            }
        }
    }

    private func stagedFiles(in directory: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return Set(names)
    }

    override func tearDown() {
        super.tearDown()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DragOutTests", isDirectory: true)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Preflight policy

    func testPreflightAllowsWhenSizePlusMarginFits() {
        let decision = DragOutPolicy.preflight(totalKnownBytes: 1000, freeDiskBytes: 10_000, safetyMarginBytes: 500)
        XCTAssertTrue(decision.isAllowed)
        XCTAssertNil(decision.blockReason)
        XCTAssertEqual(decision.totalKnownBytes, 1000)
    }

    func testPreflightBlocksWhenSizePlusMarginExceedsFree() {
        let decision = DragOutPolicy.preflight(totalKnownBytes: 10_000, freeDiskBytes: 10_000, safetyMarginBytes: 1)
        XCTAssertFalse(decision.isAllowed)
        XCTAssertEqual(decision.blockReason, .insufficientDiskSpace(requiredIncludingMargin: 10_001, available: 10_000))
    }

    func testPreflightAllowsUnknownSizesRegardlessOfFreeDisk() {
        let decision = DragOutPolicy.preflight(totalKnownBytes: nil, freeDiskBytes: 0, safetyMarginBytes: 500)
        XCTAssertTrue(decision.isAllowed)
        XCTAssertNil(decision.blockReason)
        XCTAssertNil(decision.totalKnownBytes)
    }

    // MARK: - Staging success

    func testBeginPreflightStagesFilesWithUniqueNamesAndNoDownloadSuffix() async throws {
        let directory = stagingDirectory
        let provider = FakeFileProvider(bytes: 32)
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })

        let decision = await stager.beginPrefetch(items: [item(1), item(2)])
        XCTAssertTrue(decision.isAllowed)

        let first = try await stager.awaitStaged(uid: uid(1)).get()
        let second = try await stager.awaitStaged(uid: uid(2)).get()
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertNotEqual(first.lastPathComponent, second.lastPathComponent)
        XCTAssertFalse(first.pathExtension == "download")
        XCTAssertFalse(second.pathExtension == "download")
        XCTAssertTrue(first.path.hasPrefix(directory.path))

        await stager.finishAndCleanup()
    }

    /// A dragged Live Photo leaves as its still and its motion; the motion takes the name its still was staged under,
    /// so two stills with one name keep their own motions.
    func testALivePhotoMotionIsStagedUnderTheNameOfItsStill() async throws {
        let directory = stagingDirectory
        func live(_ node: String) -> PhotoItem {
            PhotoItem(
                uid: PhotoUID(volumeID: "vol", nodeID: node), captureTime: Date(timeIntervalSince1970: 1_700_000_000),
                mediaType: "image/heic", isLivePhoto: true, relatedVideoID: "\(node)-motion")
        }
        let items = OutboundMedia.files(for: [live("a"), live("b")]).map(\.item)
        let provider = FakeOriginalProvider(
            payloads: Dictionary(uniqueKeysWithValues: items.map { ($0.uid, Data($0.uid.nodeID.utf8)) }),
            metadata: Dictionary(
                uniqueKeysWithValues: items.map {
                    ($0.uid, PhotoMetadata(filename: $0.isVideo ? "FullSizeRender.mov" : "IMG_1.HEIC"))
                }))
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })

        _ = await stager.beginPrefetch(items: items)
        var staged: [String: String] = [:]
        for item in items {
            let url = try await stager.awaitStaged(uid: item.uid).get()
            staged[item.uid.nodeID] = url.lastPathComponent
        }

        XCTAssertEqual(Set(staged.values), ["IMG_1.HEIC", "IMG_1 2.HEIC", "IMG_1.mov", "IMG_1 2.mov"])
        for still in ["a", "b"] {
            let stillBase = (try XCTUnwrap(staged[still]) as NSString).deletingPathExtension
            XCTAssertEqual(staged["\(still)-motion"], "\(stillBase).mov")
        }
        await stager.finishAndCleanup()
    }

    private func livePair(_ node: String) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "vol", nodeID: node), captureTime: Date(timeIntervalSince1970: 1_700_000_000),
            mediaType: "image/heic", isLivePhoto: true, relatedVideoID: "\(node)-motion")
    }

    /// Keep the first two downloads open until cancellation and wait for both jobs to finish in the stager.
    func testCancelAllStartsNoQueuedDownloadAfterTheStop() async throws {
        let directory = stagingDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let provider = CancellingFileProvider()
        let runtimeState = LibraryRuntimeState()
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            runtimeState: runtimeState, removeLocationWhenSharing: { false })
        let items = (20..<28).map(item)

        let decision = await stager.beginPrefetch(items: items)
        XCTAssertTrue(decision.isAllowed)
        var starts = await provider.started.makeAsyncIterator()
        for _ in 0..<2 {
            let started = await starts.next()
            _ = try XCTUnwrap(started)
        }
        let writesBeforeStop = await provider.writes
        XCTAssertEqual(writesBeforeStop.count, 2)
        let activity = runtimeState.updates()
        await stager.cancelAll()
        let drained = await activity.first { $0.activeUserTransferCount == 0 }
        XCTAssertNotNil(drained)

        let writesAfterStop = await provider.writes
        XCTAssertEqual(writesAfterStop, writesBeforeStop, "no download starts after the stop began")
        XCTAssertEqual(stagedFiles(in: directory), Set<String>())
    }

    func testAMotionWhoseStillFailsStagesUnderItsOwnName() async throws {
        let directory = stagingDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = OutboundMedia.files(for: [livePair("broken")]).map(\.item)
        let provider = FakeOriginalProvider(
            payloads: [items[1].uid: Data("motion".utf8)],
            metadata: [
                items[0].uid: PhotoMetadata(filename: "IMG_1.HEIC"),
                items[1].uid: PhotoMetadata(filename: "FullSizeRender.mov"),
            ],
            failing: [items[0].uid])
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })
        _ = await stager.beginPrefetch(items: items)

        let staged = expectation(description: "the motion stages")
        Task {
            let result = await stager.awaitStaged(uid: items[1].uid)
            XCTAssertEqual(try? result.get().lastPathComponent, "FullSizeRender.mov")
            staged.fulfill()
        }
        await fulfillment(of: [staged], timeout: 5)
        if case .success = await stager.awaitStaged(uid: items[0].uid) { XCTFail("the still failed") }
        await stager.finishAndCleanup()
    }

    /// A drag lifts the still of a Live Photo while its free-space preflight fails; the same still joins a later
    /// staging call together with its motion, whose size is unknown so the preflight allows that call. The motion
    /// must not then wait without limit for a still name that its still's failed preflight never records.
    func testAMotionWhoseStillFailedThePreflightStagesUnderItsOwnNameInsteadOfWaiting() async throws {
        let directory = stagingDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = OutboundMedia.files(for: [livePair("preflight")]).map(\.item)
        let provider = PreflightSizedProvider(
            oversizedStill: items[0].uid,
            payloads: [items[1].uid: Data("motion".utf8)],
            metadata: [
                items[0].uid: PhotoMetadata(filename: "IMG_1.HEIC"),
                items[1].uid: PhotoMetadata(filename: "FullSizeRender.mov"),
            ])

        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })
        let refused = await stager.beginPrefetch(items: [items[0]])
        XCTAssertFalse(refused.isAllowed, "the known-oversized still alone must fail the preflight")
        XCTAssertEqual(stagedFiles(in: directory), [])

        // The still is already failed, so only the motion takes a new job; the motion pairs with its still.
        let allowed = await stager.beginPrefetch(items: items)
        XCTAssertTrue(allowed.isAllowed, "the motion's unknown size keeps the preflight open")

        let staged = expectation(description: "the motion stages without waiting for its still")
        Task {
            let result = await stager.awaitStaged(uid: items[1].uid)
            XCTAssertEqual(try? result.get().lastPathComponent, "FullSizeRender.mov")
            staged.fulfill()
        }
        await fulfillment(of: [staged], timeout: 5)

        guard case .failure(.diskSpaceInsufficient) = await stager.awaitStaged(uid: items[0].uid) else {
            return XCTFail("the still keeps its preflight failure")
        }
        XCTAssertEqual(stagedFiles(in: directory), ["FullSizeRender.mov"])
        await stager.finishAndCleanup()
    }

    /// The preflight-failed branch awaits the still-name recording for each failed item; a load handler that
    /// beats the stager onto the actor while that loop runs must still observe the concrete disk-space
    /// failure and never the bare cancelled failure of a registry gap.
    func testAWaitingLoadHandlerGetsTheDiskSpaceFailureWhenEveryItemFailsThePreflight() async throws {
        let directory = stagingDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        // Every item reports a known oversized size, so one preflight refuses the whole batch. The batch is
        // long enough that the per-item still-name recording suspends the preflight loop many times, which is
        // exactly the window a waiting load handler observes.
        let items = (0..<20000).map { item($0) }
        let watched = items[items.count - 1].uid
        let provider = PreflightSizedProvider(
            oversized: Set(items.map(\.uid)),
            payloads: [:])

        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })
        // The system's load handler can arrive before the preflight loop and waits through its pauses.
        let watcher = Task {
            await stager.awaitStaged(uid: watched)
        }
        let decision = await stager.beginPrefetch(items: items)
        XCTAssertFalse(decision.isAllowed, "the oversized batch must fail the preflight")

        let result = await watcher.value
        guard case .failure(.diskSpaceInsufficient) = result else {
            return XCTFail("the waiting load handler must see the disk-space failure, got \(result)")
        }
        await stager.finishAndCleanup()
    }

    /// A stager reused after its cleanup starts without the recorded still names of the ended session: the
    /// nil a preflight-failed still recorded must not win over the name its restaged still gets.
    func testACleanedUpStagerDoesNotCarryARecordedStillNameIntoItsNextSession() async throws {
        let directory = stagingDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = OutboundMedia.files(for: [livePair("reuse")]).map(\.item)
        let provider = PreflightSizedProvider(
            oversizedStill: items[0].uid,
            payloads: [items[0].uid: Data("still".utf8), items[1].uid: Data("motion".utf8)],
            metadata: [
                items[0].uid: PhotoMetadata(filename: "IMG_1.HEIC"),
                items[1].uid: PhotoMetadata(filename: "FullSizeRender.mov"),
            ])
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })

        let refused = await stager.beginPrefetch(items: [items[0]])
        XCTAssertFalse(refused.isAllowed, "the known-oversized still alone must fail the preflight")
        await stager.finishAndCleanup()

        // The same stager stages the pair in its next session; the still now delivers and the motion
        // pairs with its name.
        let allowed = await stager.beginPrefetch(items: items)
        XCTAssertTrue(allowed.isAllowed, "after the cleanup the pair passes the preflight again")
        let still = await stager.awaitStaged(uid: items[0].uid)
        XCTAssertEqual(try? still.get().lastPathComponent, "IMG_1.HEIC")
        let motion = await stager.awaitStaged(uid: items[1].uid)
        XCTAssertEqual(
            try? motion.get().lastPathComponent, "IMG_1.mov",
            "the motion takes the name of its restaged still")
        await stager.finishAndCleanup()
    }

    func testCancelAllEndsTheWaitOfAMotionWhoseStillIgnoresTheStop() async throws {
        try await assertAStopEndsTheWaitOfAMotion { await $0.cancelAll() }
    }

    func testFinishAndCleanupEndsTheWaitOfAMotionWhoseStillIgnoresTheStop() async throws {
        try await assertAStopEndsTheWaitOfAMotion { await $0.finishAndCleanup() }
    }

    /// The still stages before the stop; the motion's download ignores the stop, so the motion asks for the
    /// still's name only after the cleanup. It must get the answer its still recorded and end its transfer,
    /// instead of waiting for a still that answered before the cleanup.
    func testAMotionThatAsksForItsStillNameAfterTheCleanupEndsItsTransfer() async throws {
        let directory = stagingDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = OutboundMedia.files(for: [livePair("late")]).map(\.item)
        let provider = HeldWriteProvider(holding: items[1].uid)
        let runtimeState = LibraryRuntimeState()
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0, runtimeState: runtimeState,
            removeLocationWhenSharing: { false })
        _ = await stager.beginPrefetch(items: items)
        guard case .success = await stager.awaitStaged(uid: items[0].uid) else {
            return XCTFail("the still stages before the stop")
        }
        await provider.waitUntilBothStarted()

        await stager.finishAndCleanup()
        XCTAssertEqual(runtimeState.snapshot().activeUserTransferCount, 1, "only the held motion still transfers")
        provider.release()
        for _ in 0..<400 where runtimeState.snapshot().activeUserTransferCount > 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(runtimeState.snapshot().activeUserTransferCount, 0, "the late motion ends its transfer")
        XCTAssertEqual(
            stagedFiles(in: directory).filter { !$0.hasSuffix(".download") }, Set<String>(), "no file after the stop")
    }

    /// The still's download ignores cancellation, so only the stop can release its waiting motion. The motion then
    /// stages nothing and ends its transfer.
    private func assertAStopEndsTheWaitOfAMotion(stop: (DragOutStager) async -> Void) async throws {
        let directory = stagingDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = OutboundMedia.files(for: [livePair("held")]).map(\.item)
        let provider = HeldWriteProvider(holding: items[0].uid)
        let runtimeState = LibraryRuntimeState()
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0, runtimeState: runtimeState,
            removeLocationWhenSharing: { false })
        _ = await stager.beginPrefetch(items: items)
        await provider.waitUntilBothStarted()

        await stop(stager)
        for _ in 0..<400 where runtimeState.snapshot().activeUserTransferCount > 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(runtimeState.snapshot().activeUserTransferCount, 1, "only the held still still transfers")

        provider.release()
        for _ in 0..<400 where runtimeState.snapshot().activeUserTransferCount > 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(runtimeState.snapshot().activeUserTransferCount, 0)
        XCTAssertEqual(
            stagedFiles(in: directory).filter { !$0.hasSuffix(".download") }, Set<String>(), "no file after the stop")
    }

    func testProgressHandlerReachesOneMonotonically() async throws {
        let directory = stagingDirectory
        let provider = FakeFileProvider(bytes: 64 * 1024)
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })

        let recorder = ProgressRecorder()
        await stager.setProgressHandler(recorder.handler)
        _ = await stager.beginPrefetch(items: [item(3)])
        _ = try await stager.awaitStaged(uid: uid(3)).get()
        await stager.setProgressHandler(nil)
        await stager.finishAndCleanup()

        let fractions = recorder.fractions()
        XCTAssertFalse(fractions.isEmpty)
        XCTAssertEqual(fractions.last, 1.0)
        for (a, b) in zip(fractions, fractions.dropFirst()) {
            XCTAssertLessThanOrEqual(a, b + 1e-9, "progress must be non-decreasing")
        }
    }

    // MARK: - Disk-space failure

    func testBeginPreflightSurfacesDiskSpaceFailureForKnownOversizedItems() async throws {
        let directory = stagingDirectory
        // 512 MiB fake size vs a 128 KiB safety margin: preflight must refuse and never write.
        let provider = OversizedFakeProvider(sizeBytes: 512 * 1024 * 1024)
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 128 * 1024,
            removeLocationWhenSharing: { false })

        let decision = await stager.beginPrefetch(items: [item(4)])
        XCTAssertFalse(decision.isAllowed)
        let result = await stager.awaitStaged(uid: uid(4))
        guard case .failure(.diskSpaceInsufficient(let required, let available)) = result else {
            return XCTFail("expected .diskSpaceInsufficient, got \(result)")
        }
        XCTAssertEqual(required, 512 * 1024 * 1024 + 128 * 1024)
        XCTAssertGreaterThanOrEqual(available, 0, "real staging-volume free space (0 possible on exotic volumes)")
        XCTAssertEqual(stagedFiles(in: directory), [])
        await stager.finishAndCleanup()
    }

    /// Fakes the size seam (so preflight sees a huge known size); free space comes from the
    /// real staging volume, which is many orders of magnitude below the fake 512 MiB size.
    private final class OversizedFakeProvider: OriginalFileProvider, SizedOriginalFileProvider,
        @unchecked Sendable
    {
        let sizeBytes: Int

        init(sizeBytes: Int) { self.sizeBytes = sizeBytes }

        func size(of uid: PhotoUID) -> Int? { sizeBytes }

        func writeOriginal(
            for uid: PhotoUID,
            to destination: URL,
            onProgress: @escaping @Sendable (Double) -> Void
        ) async throws {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: - Cancellation

    func testActiveDragOwnsTransferDemandUntilCancellationFinishes() async throws {
        let directory = stagingDirectory
        defer { try? FileManager.default.removeItem(at: directory) }
        let provider = SlowFileProvider()
        let runtimeState = LibraryRuntimeState()
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory,
            safetyMarginBytes: 0, runtimeState: runtimeState, removeLocationWhenSharing: { false })
        _ = await stager.beginPrefetch(items: [item(5)])
        _ = await provider.started.first { _ in true }
        XCTAssertEqual(runtimeState.snapshot().activeUserTransferCount, 1)
        await stager.cancelAll()
        for _ in 0..<100 where runtimeState.snapshot().activeUserTransferCount != 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(runtimeState.snapshot().activeUserTransferCount, 0)
    }

    func testCancelAllFailsAwaitStagedWithCancelled() async throws {
        let directory = stagingDirectory
        let provider = SlowFileProvider()
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })

        _ = await stager.beginPrefetch(items: [item(5)])

        // Wait until the write actually started, then cancel everything.
        _ = await provider.started.first { _ in true }
        await stager.cancelAll()

        let result = await stager.awaitStaged(uid: uid(5))
        XCTAssertEqual(result, .failure(.cancelled))
    }

    /// The load handler of a drag hands the staged URL to the system through `awaitStaged`; the system copies the file
    /// for the receiver (file options `[]`). After the session, the stager's own copy must not stay on disk, whether a
    /// load took it or not.
    func testFinishAndCleanupDeletesTheFilesThatALoadTookAndTheOnesNoLoadTook() async throws {
        let directory = stagingDirectory
        let provider = FakeFileProvider(bytes: 32)
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })

        _ = await stager.beginPrefetch(items: [item(6), item(7)])
        let handedOver = try await stager.awaitStaged(uid: uid(6)).get()
        // Staged by the pump, but no load asked for this one.
        for _ in 0..<400 where stagedFiles(in: directory).count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(stagedFiles(in: directory).count, 2)

        await stager.finishAndCleanup()

        XCTAssertFalse(FileManager.default.fileExists(atPath: handedOver.path), "a handed-over file must not stay")
        XCTAssertEqual(stagedFiles(in: directory), [], "no staged copy of the session may stay")
    }

    /// A provider that ignores the cancellation can end its write after the cleanup. The stager owns no job any more
    /// then, so the file that the job completes must not stay on disk.
    func testAJobThatFinishesAfterTheCleanupLeavesNoFileBehind() async throws {
        let directory = stagingDirectory
        let provider = CancellationIgnoringFileProvider()
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })
        _ = await stager.beginPrefetch(items: [item(9)])
        _ = await provider.started.first { _ in true }

        await stager.finishAndCleanup()
        provider.release()
        _ = await provider.finished.first { _ in true }

        // The job still names, moves and reports its file; give it the time that these steps need.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(stagedFiles(in: directory), [], "a file that a cleaned-up job completed must not stay")
    }

    // MARK: - Sweep of abandoned sessions

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DragOutTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func leaveSession(named name: String, in temporaryDirectory: URL) throws -> URL {
        let session = DragOutStager.sharedStagingDirectory(temporaryDirectory: temporaryDirectory)
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try Data("plaintext".utf8).write(to: session.appendingPathComponent("IMG_0001.HEIC"))
        return session
    }

    func testTheSweepRemovesSessionsThatNoStagerOwns() throws {
        let temporary = try makeTemporaryDirectory()
        let first = try leaveSession(named: UUID().uuidString, in: temporary)
        let second = try leaveSession(named: UUID().uuidString, in: temporary)

        XCTAssertTrue(DragOutStager.sweepAbandonedSessions(temporaryDirectory: temporary))

        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testTheSweepOfAMissingFolderSucceedsAndCreatesNothing() throws {
        let temporary = try makeTemporaryDirectory()

        XCTAssertTrue(DragOutStager.sweepAbandonedSessions(temporaryDirectory: temporary))

        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: DragOutStager.sharedStagingDirectory(temporaryDirectory: temporary).path))
    }

    func testTheSweepLeavesTheSessionOfALiveStagerAndTakesItAfterItsCleanup() async throws {
        let temporary = try makeTemporaryDirectory()
        let live = DragOutStager.sharedStagingDirectory(temporaryDirectory: temporary)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stager = DragOutStager(
            fileProvider: FakeFileProvider(bytes: 32), stagingDirectory: live, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })
        _ = await stager.beginPrefetch(items: [item(8)])
        let staged = try await stager.awaitStaged(uid: uid(8)).get()
        let abandoned = try leaveSession(named: UUID().uuidString, in: temporary)

        XCTAssertTrue(DragOutStager.sweepAbandonedSessions(temporaryDirectory: temporary))

        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path), "a live session must keep its file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))

        await stager.finishAndCleanup()
        XCTAssertEqual(stagedFiles(in: live), [])
        try Data("late".utf8).write(to: live.appendingPathComponent("late.jpg"))

        XCTAssertTrue(DragOutStager.sweepAbandonedSessions(temporaryDirectory: temporary))

        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path), "a finished session is no longer owned")
    }

    /// The app quits: no grace cleanup runs after the process ends, so a session that still waits for its grace must
    /// go together with the abandoned ones.
    func testEndingAllSessionsRemovesALiveSessionAndAnAbandonedOne() async throws {
        let temporary = try makeTemporaryDirectory()
        let live = DragOutStager.sharedStagingDirectory(temporaryDirectory: temporary)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let stager = DragOutStager(
            fileProvider: FakeFileProvider(bytes: 32), stagingDirectory: live, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })
        _ = await stager.beginPrefetch(items: [item(10)])
        let staged = try await stager.awaitStaged(uid: uid(10)).get()
        let abandoned = try leaveSession(named: UUID().uuidString, in: temporary)

        XCTAssertTrue(DragOutStager.endAllSessions(temporaryDirectory: temporary))

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "a live session must not keep its file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        await stager.finishAndCleanup()
    }

    func testTheSweepNeverFollowsALinkOutOfTheFolder() throws {
        let temporary = try makeTemporaryDirectory()
        let outside = try makeTemporaryDirectory()
        let survivor = outside.appendingPathComponent("must-survive.txt")
        try Data("private".utf8).write(to: survivor)
        let root = DragOutStager.sharedStagingDirectory(temporaryDirectory: temporary)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let link = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        XCTAssertTrue(DragOutStager.sweepAbandonedSessions(temporaryDirectory: temporary))

        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: survivor.path))
    }

    // MARK: - Concurrency cap

    func testPeakConcurrentWritesRespectCap() async throws {
        let directory = stagingDirectory
        let provider = FakeFileProvider(bytes: 8 * 1024, chunkDelay: 5_000_000)
        let stager = DragOutStager(
            fileProvider: provider, stagingDirectory: directory, safetyMarginBytes: 0,
            removeLocationWhenSharing: { false })

        let items = (1...6).map { item($0 + 10) }
        _ = await stager.beginPrefetch(items: items)
        for entry in items {
            _ = try await stager.awaitStaged(uid: entry.uid).get()
        }
        await stager.finishAndCleanup()

        XCTAssertLessThanOrEqual(provider.peakConcurrent, 2, "peak writes must respect maxConcurrentWrites=2")
    }
}

// MARK: - Test helpers

/// Records progress callbacks synchronously and thread-safely.
private final class ProgressRecorder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [Double]())

    var handler: @Sendable (PhotoUID, Double) -> Void {
        { [self] _, fraction in
            lock.withLock { $0.append(fraction) }
        }
    }

    func fractions() -> [Double] {
        lock.withLock { $0 }
    }
}

/// Signals once its write started, then sleeps until cancelled.
private final class SlowFileProvider: OriginalFileProvider, @unchecked Sendable {
    private let startedContinuation: AsyncStream<Void>.Continuation
    let started: AsyncStream<Void>

    init() {
        var continuation: AsyncStream<Void>.Continuation!
        let stream = AsyncStream<Void> { c in continuation = c }
        self.startedContinuation = continuation
        self.started = stream
    }

    func writeOriginal(
        for uid: PhotoUID,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        startedContinuation.yield(())
        startedContinuation.finish()
        try await Task.sleep(nanoseconds: 60_000_000_000)  // hangs until cancelled
        throw CocoaError(.fileWriteUnknown)
    }
}

/// Keeps a write pending until its task is cancelled, without a clock that could complete it first.
private actor CancellingFileProvider: OriginalFileProvider {
    private let starts = AsyncStream<PhotoUID>.makeStream()
    private(set) var writes: [PhotoUID] = []
    var started: AsyncStream<PhotoUID> { starts.stream }

    func writeOriginal(
        for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        writes.append(uid)
        try Data(uid.nodeID.utf8).write(to: destination)
        let (pending, hold) = AsyncStream<Void>.makeStream()
        defer { hold.finish() }
        starts.continuation.yield(uid)
        var wait = pending.makeAsyncIterator()
        _ = await wait.next()
        try Task.checkCancellation()
    }
}

/// Holds the download of one item until `release`, ignoring cancellation; every other file downloads at once.
private final class HeldWriteProvider: OriginalFileProvider, @unchecked Sendable {
    private let heldUID: PhotoUID
    private let lock = NSLock()
    private var started = 0
    private var held: CheckedContinuation<Void, Never>?
    private var released = false

    init(holding uid: PhotoUID) { heldUID = uid }

    func writeOriginal(
        for uid: PhotoUID, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try Data(uid.nodeID.utf8).write(to: destination)
        lock.withLock { started += 1 }
        guard uid == heldUID else { return }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                held = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func waitUntilBothStarted() async {
        for _ in 0..<400 where lock.withLock({ started < 2 }) { try? await Task.sleep(for: .milliseconds(5)) }
        // The item that is not held downloads at once and goes on staging.
        try? await Task.sleep(for: .milliseconds(50))
    }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { held = nil }
            return held
        }
        continuation?.resume()
    }
}

/// One or more uids report a known oversized size, so a staging call holding only them fails the free-space
/// preflight; every other uid is unsized, so a later call that adds them is allowed regardless of the disk.
private final class PreflightSizedProvider: OriginalFileProvider, SizedOriginalFileProvider,
    PhotoMetadataProvider, @unchecked Sendable
{
    private let oversized: Set<PhotoUID>
    private let payloads: [PhotoUID: Data]
    private let metadataByUID: [PhotoUID: PhotoMetadata]

    init(oversizedStill: PhotoUID, payloads: [PhotoUID: Data], metadata: [PhotoUID: PhotoMetadata]) {
        self.oversized = [oversizedStill]
        self.payloads = payloads
        self.metadataByUID = metadata
    }

    init(oversized: Set<PhotoUID>, payloads: [PhotoUID: Data], metadata: [PhotoUID: PhotoMetadata] = [:]) {
        self.oversized = oversized
        self.payloads = payloads
        self.metadataByUID = metadata
    }

    func size(of uid: PhotoUID) -> Int? { oversized.contains(uid) ? 512 * 1024 * 1024 : nil }

    func writeOriginal(
        for uid: PhotoUID,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let payload = payloads[uid] else { throw CocoaError(.fileNoSuchFile) }
        try payload.write(to: destination)
        onProgress(1)
    }

    func metadata(for uid: PhotoUID) async throws -> PhotoMetadata {
        guard let metadata = metadataByUID[uid] else { throw CocoaError(.fileNoSuchFile) }
        return metadata
    }
}

/// Waits for `release()` without honoring the cancellation, then writes its file and returns.
private final class CancellationIgnoringFileProvider: OriginalFileProvider, @unchecked Sendable {
    private let startedContinuation: AsyncStream<Void>.Continuation
    let started: AsyncStream<Void>
    private let finishedContinuation: AsyncStream<Void>.Continuation
    let finished: AsyncStream<Void>
    private let state = OSAllocatedUnfairLock(initialState: GateState())

    private struct GateState {
        var released = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    init() {
        var started: AsyncStream<Void>.Continuation!
        self.started = AsyncStream<Void> { started = $0 }
        self.startedContinuation = started
        var finished: AsyncStream<Void>.Continuation!
        self.finished = AsyncStream<Void> { finished = $0 }
        self.finishedContinuation = finished
    }

    func release() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            state.released = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func writeOriginal(
        for uid: PhotoUID,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        startedContinuation.yield(())
        startedContinuation.finish()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                if state.released { return true }
                state.waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
        try Data(repeating: 0xAB, count: 32).write(to: destination)
        finishedContinuation.yield(())
        finishedContinuation.finish()
    }
}
