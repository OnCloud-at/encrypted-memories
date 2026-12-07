import Foundation
import PhotosCore
import XCTest

@testable import UploadCore

/// The "N left · speed" line of the backup status: when it shows, what it says, and that no phase that waits
/// ever shows a speed.
final class BackupLeftAndSpeedPresentationTests: XCTestCase {
    /// Seven rows left: five queued for upload and two uploading. This makes the phase `.uploading`.
    private func runningProgress() -> BackupSyncProgress {
        var progress = BackupSyncProgress()
        progress.total = 10
        progress.waiting = 5
        progress.uploadQueued = 5
        progress.uploading = 2
        progress.uploaded = 3
        progress.isRunning = true
        return progress
    }

    private func presentation(
        _ progress: BackupSyncProgress, isUserPaused: Bool = false, speed: Double?
    ) -> BackupStatusPresentation {
        var status = BackupStatus(progress: progress, isScanning: false, isUserPaused: isUserPaused)
        status.uploadSpeedBytesPerSecond = speed
        return BackupStatusPresentation(status)
    }

    func testWithoutSpeedTheLineShowsOnlyTheCount() {
        let display = presentation(runningProgress(), speed: nil)
        XCTAssertEqual(display.localizedLeftLine, L10n.string("backup.detail_left \(7)"))
        XCTAssertEqual(display.localizedLeftAccessibilityLabel, display.localizedLeftLine)
        XCTAssertEqual(
            presentation(runningProgress(), speed: 0.4).localizedLeftLine, display.localizedLeftLine,
            "less than one byte per second is no speed")
    }

    func testCheckingShowsTheSpeedToo() {
        var progress = runningProgress()
        progress.uploadQueued = 0
        progress.uploading = 0
        progress.checking = 2
        let display = presentation(progress, speed: 1_000_000)
        XCTAssertEqual(display.headlineKey, "backup.phase_checking")
        XCTAssertEqual(
            display.localizedLeftLine, L10n.string("backup.detail_left_speed \(7) \(L10n.fileSize(1_000_000))"))
    }

    func testPausedKeepsTheCountButNeverShowsASpeed() {
        let policy = {
            var progress = self.runningProgress()
            progress.isPausedByPolicy = true
            return progress
        }()
        for display in [
            presentation(policy, speed: 5_000_000),
            presentation(runningProgress(), isUserPaused: true, speed: 5_000_000),
        ] {
            XCTAssertEqual(display.headlineKey, "backup.phase_paused")
            XCTAssertEqual(display.localizedLeftLine, L10n.string("backup.detail_left \(7)"))
        }
    }

    func testWaitingForWiFiOfflineWaitingCompletedAndScanningShowNoSpeedAndNoLine() {
        var wifi = runningProgress()
        wifi.isPausedByPolicy = true
        wifi.isWaitingForWiFi = true
        var waiting = runningProgress()
        waiting.isRunning = false
        waiting.uploading = 0
        var completed = BackupSyncProgress()
        completed.total = 4
        completed.uploaded = 4
        for progress in [wifi, waiting, completed] {
            let display = presentation(progress, speed: 5_000_000)
            XCTAssertNil(display.uploadSpeedBytesPerSecond, "\(display.headlineKey) carries no speed")
            XCTAssertNil(display.localizedLeftLine, "\(display.headlineKey) has no left line")
        }
        var scanning = BackupStatus(progress: runningProgress(), isScanning: true)
        scanning.uploadSpeedBytesPerSecond = 5_000_000
        let display = BackupStatusPresentation(scanning)
        XCTAssertNil(display.uploadSpeedBytesPerSecond)
        XCTAssertNil(display.localizedLeftLine)
    }

    func testNothingLeftShowsNoLine() {
        var progress = runningProgress()
        progress.waiting = 0
        progress.uploadQueued = 0
        progress.uploading = 0
        progress.checking = 0
        progress.pendingSourceRechecks = 1
        XCTAssertNil(presentation(progress, speed: 1_000_000).localizedLeftLine)
    }
}

/// The projector measures the speed from the runner's counter with its injected clock.
final class BackupSpeedProjectorTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = Date(timeIntervalSinceReferenceDate: 0)
        var now: Date { lock.withLock { time } }
        func set(_ seconds: TimeInterval) { lock.withLock { time = Date(timeIntervalSinceReferenceDate: seconds) } }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [BackupStatusProjection] = []
        func append(_ projection: BackupStatusProjection) { lock.withLock { storage.append(projection) } }
        var last: BackupStatusProjection? { lock.withLock { storage.last } }
    }

    private var tempDirectory: URL!
    private var queue: UploadBackupSyncQueueManifestStore!

    override func setUpWithError() throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("backup-speed-projector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        queue = try XCTUnwrap(
            UploadBackupSyncQueueManifestStore(url: tempDirectory.appendingPathComponent("queue.sqlite")))
        XCTAssertTrue(
            queue.upsert(
                UploadBackupSyncQueueEntry(
                    source: UploadSourceIdentity(kind: .photoLibraryAsset, identifier: "moving", resource: .primary),
                    revision: UploadBackupRevision(date: Date(timeIntervalSinceReferenceDate: 42)),
                    originalFilename: "moving.heic",
                    state: .uploading,
                    updatedAt: Date()
                )))
    }

    override func tearDownWithError() throws {
        queue?.close()
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func runnerProgress(bytes: Int64, isRunning: Bool = true) -> BackupSyncProgress {
        var progress = BackupSyncProgress(summary: queue.summary()!, isRunning: isRunning)
        progress.transferredByteCount = bytes
        return progress
    }

    /// A backup that keeps running drives the runner in short passes. The end of one pass is not a pause: the speed
    /// keeps its history while the backup still sends (#1583).
    func testTheEndOfAShortRunnerPassKeepsTheSpeedWhileTheBackupRuns() async throws {
        let clock = Clock()
        let projector = BackupStatusProjector(queue: queue, now: { clock.now })
        let generation = UUID()
        let recorder = Recorder()
        let running = BackupStatusProjectionContext(isRunning: true)
        await projector.start(generation: generation, context: running) { recorder.append($0) }

        // One megabyte per second, then one pass ends and the next continues the same counter.
        for (second, isRunning) in [(0.0, true), (1, true), (2, true), (3, true), (4, true), (4.5, false), (5, true)] {
            clock.set(second)
            let bytes = 1_000 + Int64(second * 1_000_000)
            projector.submit(runnerProgress(bytes: bytes, isRunning: isRunning), generation: generation)
            let seen = await waitUntil { recorder.last?.progress.transferredByteCount == bytes }
            XCTAssertTrue(seen, "second \(second) was not published")
            if !isRunning {
                XCTAssertEqual(recorder.last?.status.phase, .uploading, "the backup still runs after the pass ended")
            }
        }
        let projection = await projector.projectNow(context: running, generation: generation, revision: 1)
        let status = try XCTUnwrap(projection).status
        XCTAssertEqual(status.phase, .uploading)
        XCTAssertEqual(try XCTUnwrap(status.uploadSpeedBytesPerSecond), 1_000_000, accuracy: 1)
        await projector.stop()
    }
}
