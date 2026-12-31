import Foundation
import PhotosCore
import UploadCore
import XCTest

@testable import UploadFeature

final class UnsupportedUploadRetryPresentationTests: XCTestCase {
    @MainActor
    func testAnOfflineRetryKeepsItsFailureAndShowsOneConnectionHint() {
        let item = UploadItem(
            id: UploadQueueItemID(), ordinal: 0, fileURL: URL(fileURLWithPath: "/sample.jpg"),
            displayName: "sample.jpg", mediaType: "image/jpeg", byteCount: 1, state: .failed(message: "Upload failed"))
        let offline = UploadQueuePanel.status(for: item, isOnline: false)

        XCTAssertEqual(offline.message, item.statusLabel)
        XCTAssertEqual(offline.hint, L10n.string("offline.content_title"))
        XCTAssertNil(UploadQueuePanel.status(for: item, isOnline: true).hint)
    }

    func testEnqueuedUnsupportedFilesKeepTheirReasonWithoutRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeTempFiles(["notes.txt", "archive.zip", "without-extension"], in: directory)
        let uploader = MockUploader(deliverProgress: false)
        let manager = UploadManager(uploader: uploader)

        let ids = await manager.enqueueFiles(urls, destination: .library)
        let items = await manager.snapshot()

        XCTAssertEqual(items.count, urls.count)
        for item in items {
            let reason = try XCTUnwrap(UploadError.unsupportedFile(item.displayName).errorDescription)
            XCTAssertEqual(item.state, .failed(message: reason))
            XCTAssertEqual(
                UploadQueuePresentation.rowActions(for: item, capabilities: uploader.capabilities), [],
                "An unsupported file must keep its reason without offering a retry that does nothing")
        }
        for id in ids { await manager.retry(id) }
        let afterRetry = await manager.snapshot()
        XCTAssertEqual(afterRetry, items)
        XCTAssertTrue(uploader.requests.isEmpty)
        await manager.shutdown()
    }

    func testBlockedUploadsShowOnlyTheirCause() async throws {
        let failures: [String: any Error] = [
            "gone.jpg": UploadError.fileMissing("gone.jpg"), "private.jpg": UploadError.permissionDenied("private.jpg"),
            "unreadable.jpg": CocoaError(.fileReadNoPermission),
        ]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeTempFiles(Array(failures.keys), in: directory)
        let modified = Date(timeIntervalSince1970: 1_000)
        let path = directory.appendingPathComponent("gone.jpg").path
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
        let uploader = MockUploader()
        let resolver = FakeIdentityResolver()
        resolver.errorsByFilename = failures
        let manager = UploadManager(uploader: uploader, identityResolver: resolver)
        await manager.enqueueFiles(urls, destination: .library)
        let items = await waitForAllTerminal(manager)
        XCTAssertEqual(items.count, failures.count)
        for item in items {
            let failure = try XCTUnwrap(failures[item.displayName])
            XCTAssertEqual(item.state, .failed(message: failure.localizedDescription))
            XCTAssertEqual(UploadQueuePresentation.rowActions(for: item, capabilities: uploader.capabilities), [])
        }
        let gone = try XCTUnwrap(items.first { $0.displayName == "gone.jpg" })
        let original = directory.appendingPathComponent("original")
        try FileManager.default.setAttributes([.modificationDate: modified.addingTimeInterval(1)], ofItemAtPath: path)
        await manager.recheckBlockedUploads()
        let changed = await manager.snapshot()
        XCTAssertEqual(changed.first { $0.id == gone.id }, gone)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: gone.fileURL.path)
        try FileManager.default.moveItem(at: gone.fileURL, to: original)
        try Data([0]).write(to: gone.fileURL)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
        await manager.recheckBlockedUploads()
        let replaced = await manager.snapshot()
        XCTAssertEqual(replaced.first { $0.id == gone.id }, gone)
        try FileManager.default.removeItem(at: gone.fileURL)
        try FileManager.default.moveItem(at: original, to: gone.fileURL)
        resolver.errorsByFilename = [:]
        await manager.recheckBlockedUploads()
        let restored = await manager.snapshot()
        XCTAssertEqual(restored.map(\.id), items.map(\.id))
        for item in restored {
            XCTAssertEqual(UploadQueuePresentation.rowActions(for: item, capabilities: uploader.capabilities), [.retry])
        }
        XCTAssertTrue(uploader.requests.isEmpty)
        try FileManager.default.moveItem(at: gone.fileURL, to: original)
        try Data([1]).write(to: gone.fileURL)
        let attempts = resolver.resolved
        await manager.retry(gone.id)
        let refused = await waitForAllTerminal(manager)
        XCTAssertEqual(resolver.resolved, attempts)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(refused.first { $0.id == gone.id }, gone)
        try FileManager.default.removeItem(at: gone.fileURL)
        try FileManager.default.moveItem(at: original, to: gone.fileURL)
        await manager.recheckBlockedUploads()
        resolver.afterResolve = { url in try FileManager.default.moveItem(at: url, to: original) }
        await manager.retry(gone.id)
        let missingBeforeSend = await waitForAllTerminal(manager)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(missingBeforeSend.first { $0.id == gone.id }?.failureCause, .sourceGone)
        resolver.afterResolve = { url in
            try FileManager.default.moveItem(at: url, to: original)
            throw URLError(.timedOut)
        }
        try FileManager.default.moveItem(at: original, to: gone.fileURL)
        await manager.recheckBlockedUploads()
        await manager.retry(gone.id)
        let disconnected = await waitForAllTerminal(manager)
        let failed = try XCTUnwrap(disconnected.first { $0.id == gone.id })
        XCTAssertEqual(UploadQueuePresentation.rowActions(for: failed, capabilities: uploader.capabilities), [])
        resolver.afterResolve = nil
        try FileManager.default.moveItem(at: original, to: gone.fileURL)
        await manager.recheckBlockedUploads()
        await manager.retry(gone.id)
        let finished = await waitForAllTerminal(manager)
        XCTAssertEqual(finished.first { $0.id == gone.id }?.state, .completed)
        await manager.shutdown()
    }

    func testQuotaBlocksBytesUntilTheSameAlbumUploadCanFit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeTempFiles(["photo.jpg"], in: directory)
        let uploader = MockUploader(workDuration: .zero, deliverProgress: false)
        uploader.remoteCapacityBytes = 0
        let albums = MockAlbumAttaching()
        let manager = UploadManager(uploader: uploader, albums: albums)
        let ids = await manager.enqueueFiles(urls, destination: .init(target: .existingAlbum(id: "a", title: "Trip")))
        let first = await waitForAllTerminal(manager)
        let item = try XCTUnwrap(first.first)
        XCTAssertTrue(uploader.requests.isEmpty)
        XCTAssertEqual(UploadQueuePresentation.rowActions(for: item, capabilities: uploader.capabilities), [])
        uploader.remoteCapacityBytes = nil
        await manager.recheckBlockedUploads()
        let unknown = await manager.snapshot()
        XCTAssertEqual(unknown, first)
        uploader.remoteCapacityBytes = item.byteCount
        await manager.recheckBlockedUploads()
        let ready = await manager.snapshot()
        XCTAssertEqual(ready.first?.id, ids.first)
        XCTAssertEqual(UploadQueuePresentation.rowActions(for: ready[0], capabilities: uploader.capabilities), [.retry])
        XCTAssertTrue(uploader.requests.isEmpty)
        uploader.remoteCapacityBytes = 0
        await manager.retry(ids[0])
        let fullAgain = await waitForAllTerminal(manager)
        XCTAssertEqual(fullAgain.first?.failureCause, .accountStorage)
        XCTAssertTrue(uploader.requests.isEmpty)
        uploader.remoteCapacityBytes = item.byteCount
        await manager.recheckBlockedUploads()
        await manager.retry(ids[0])
        let retried = await waitForAllTerminal(manager)
        XCTAssertEqual(retried.first?.state, .completed)
        XCTAssertEqual(albums.addedSnapshot.map { $0.1 }, ["a"])
        XCTAssertEqual(uploader.quotaRefreshes, 3)
        await manager.recheckBlockedUploads()
        XCTAssertEqual(uploader.quotaRefreshes, 3, "a completed row needs no quota refresh")
        await manager.shutdown()
    }

    func testSupportedFailureStillOffersRetryThatCanSucceed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try makeTempFiles(["retry.JPG"], in: directory)
        let uploader = MockUploader(deliverProgress: false, transientFailures: ["retry.JPG": 1])
        let manager = UploadManager(uploader: uploader)
        let ids = await manager.enqueueFiles(urls, destination: .library)
        let firstAttempt = await waitForAllTerminal(manager)
        let failed = try XCTUnwrap(firstAttempt.first)

        guard case .failed = failed.state else {
            await manager.shutdown()
            return XCTFail("The first supported upload must fail before the explicit retry")
        }
        XCTAssertEqual(
            UploadQueuePresentation.rowActions(for: failed, capabilities: uploader.capabilities), [.retry])

        XCTAssertEqual(
            UploadQueuePresentation.rowActions(for: failed, capabilities: uploader.capabilities, isOnline: false), [])
        await manager.retry(try XCTUnwrap(ids.first))
        let retried = await waitForAllTerminal(manager)
        XCTAssertEqual(retried.map(\.state), [.completed])
        XCTAssertEqual(uploader.requests.count, 2)
        await manager.shutdown()
    }

    func testUploadedItemKeepsSettlementRetryForUnsupportedFilename() {
        let item = UploadItem(
            id: UUID(), ordinal: 0, fileURL: URL(fileURLWithPath: "/fixture/item.txt"),
            displayName: "item.txt", mediaType: "application/octet-stream", byteCount: 1,
            state: .failed(message: "The remaining upload steps failed"), uploadedUID: testUID("uploaded"))
        XCTAssertEqual(UploadQueuePresentation.rowActions(for: item, capabilities: .unavailable), [.retry])
    }
}
