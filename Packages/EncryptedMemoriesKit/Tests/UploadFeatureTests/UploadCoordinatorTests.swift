import Foundation
import PhotosCore
import XCTest

@testable import UploadCore
@testable import UploadFeature

private actor UploadCoordinatorGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        pending.forEach { $0.resume() }
    }
}

private actor FolderEnqueueProbe {
    private let firstRelease = UploadCoordinatorGate()
    private var started: [String] = []
    private var activeCount = 0
    private var peakActiveCount = 0
    private var failures: Set<String> = []

    func fail(_ name: String) {
        failures.insert(name)
    }

    func run(url: URL) async throws {
        started.append(url.lastPathComponent)
        activeCount += 1
        peakActiveCount = max(peakActiveCount, activeCount)
        if started.count == 1 {
            await firstRelease.wait()
        }
        activeCount -= 1
        if failures.contains(url.lastPathComponent) {
            throw FolderEnumerationError(
                operation: .readDirectory,
                url: url,
                failureClass: .permissionDenied,
                domain: NSPOSIXErrorDomain,
                code: 13
            )
        }
    }

    func releaseFirst() async {
        await firstRelease.open()
    }

    func snapshot() -> (started: [String], peakActiveCount: Int) {
        (started, peakActiveCount)
    }
}

final class UploadCoordinatorTests: XCTestCase {
    @MainActor
    func testUploadPickerShowsTheLatestPublishedAlbumChoices() {
        let uploads = UploadCoordinator(
            manager: UploadManager(uploader: MockUploader(deliverProgress: false)),
            uploadCapabilities: .sdkUploader,
            canCreateAlbum: true,
            canAddToAlbum: true,
            canSetAlbumCover: true
        )
        let oldAlbum = UploadAlbumDestination(id: "old", title: "Old")
        let newAlbum = UploadAlbumDestination(id: "new", title: "New")
        var publishedAlbums = [oldAlbum]
        let picker = UploadDestinationSheet(coordinator: uploads, albums: { publishedAlbums })
        XCTAssertEqual(picker.albumChoices, [oldAlbum])
        let pickedFile = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        uploads.chooseDestination(files: [pickedFile])

        publishedAlbums = [newAlbum]
        XCTAssertEqual(picker.albumChoices, [newAlbum])
        picker.confirm(.existingAlbum(oldAlbum.id))
        XCTAssertTrue(uploads.isDestinationSheetPresented)
        XCTAssertFalse(uploads.isQueueVisible)

        picker.confirm(.existingAlbum(newAlbum.id))
        XCTAssertFalse(uploads.isDestinationSheetPresented)
        XCTAssertTrue(uploads.isQueueVisible, "the original file choice survives the rejected destination")
    }

    func testSnapshotMailboxDropsOutOfOrderOldValueBeforeConsumerRuns() async {
        let (stream, continuation) = AsyncStream.makeStream(
            of: UInt64.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let mailbox = UploadCallbackMailbox(
            continuation: continuation,
            sequence: { $0 }
        )

        XCTAssertTrue(mailbox.deliver(10))
        XCTAssertTrue(mailbox.deliver(12))
        XCTAssertFalse(mailbox.deliver(11))
        mailbox.finish()

        var values: [UInt64] = []
        for await value in stream { values.append(value) }
        XCTAssertEqual(values, [12])
    }

    @MainActor
    func testOlderDeferredSnapshotCannotOverwriteNewerTerminalPair() {
        let manager = UploadManager(uploader: MockUploader(deliverProgress: false))
        let coordinator = UploadCoordinator(
            manager: manager,
            uploadCapabilities: .sdkUploader,
            canCreateAlbum: false,
            canAddToAlbum: false,
            canSetAlbumCover: false
        )
        let url = URL(fileURLWithPath: "/terminal.jpg")
        let id = UUID()
        let queued = UploadItem(
            id: id, ordinal: 0, fileURL: url, displayName: "terminal.jpg",
            mediaType: "image/jpeg", byteCount: 1, state: .queued
        )
        var terminal = queued
        terminal.state = .completed
        var terminalStats = UploadQueueStats()
        terminalStats.completed = 1

        coordinator.applySnapshot(.init(sequence: 10, items: [queued], stats: .init()))
        coordinator.applySnapshot(.init(sequence: 11, items: [terminal], stats: terminalStats))
        coordinator.applySnapshot(.init(sequence: 10, items: [queued], stats: .init()))

        XCTAssertEqual(coordinator.items, [terminal])
        XCTAssertEqual(coordinator.stats, terminalStats)
    }

    @MainActor
    func testLatestFolderConfirmationClearsAnOlderError() async {
        let probe = FolderEnqueueProbe()
        await probe.fail("first")
        let manager = UploadManager(uploader: MockUploader(deliverProgress: false))
        let coordinator = UploadCoordinator(
            manager: manager,
            uploadCapabilities: .sdkUploader,
            canCreateAlbum: false,
            canAddToAlbum: false,
            canSetAlbumCover: false,
            folderEnqueueOperation: { url, _ in
                try await probe.run(url: url)
                return []
            }
        )

        coordinator.chooseDestination(folder: URL(fileURLWithPath: "/first"))
        coordinator.confirm(destination: .library)
        while true {
            let snapshot = await probe.snapshot()
            if snapshot.started.count >= 1 { break }
            await Task.yield()
        }
        await probe.releaseFirst()
        while coordinator.latestFolderEnumerationError == nil {
            await Task.yield()
        }

        coordinator.chooseDestination(folder: URL(fileURLWithPath: "/second"))
        coordinator.confirm(destination: .library)
        XCTAssertNil(coordinator.latestFolderEnumerationError)
        while true {
            let snapshot = await probe.snapshot()
            if snapshot.started.count >= 2 { break }
            await Task.yield()
        }

        let result = await probe.snapshot()
        XCTAssertEqual(result.started, ["first", "second"])
    }
}
