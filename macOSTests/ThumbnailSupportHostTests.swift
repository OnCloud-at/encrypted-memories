import Darwin
import Foundation
import PhotosCore
import ProtonAuth
import ProtonDriveBackend
import XCTest

final class ThumbnailSupportHostTests: XCTestCase {
    private func makeRoot() throws -> URL {
        var path = Array((NSTemporaryDirectory() + "issue919-host-XXXXXXXX").utf8CString)
        return try path.withUnsafeMutableBufferPointer { bytes in
            guard let base = bytes.baseAddress, let result = mkdtemp(base) else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return URL(fileURLWithPath: String(cString: result), isDirectory: true)
        }
    }

    @MainActor private func makeManager(
        root: URL, defaults: UserDefaults
    ) -> (OfflineLibraryManager, SupportDiagnosticsSources) {
        let sources = SupportDiagnosticsSources(trail: SupportEventTrail())
        return (OfflineLibraryManager(testRoot: root, testSources: sources, testDefaults: defaults), sources)
    }

    /// Stores one 31-byte block of an opened original in the shared block cache.
    private func storeBlocks() throws -> URL {
        let blocks = URL.cachesDirectory.appending(path: "EncryptedMemories/video-blocks/fixture")
        try FileManager.default.createDirectory(at: blocks, withIntermediateDirectories: true)
        try Data(repeating: 4, count: 31).write(to: blocks.appending(path: "0.blk"))
        return blocks
    }

    @MainActor func testPrepareRejectsInFlightRetiringSource() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "issue919-host-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (manager, sources) = makeManager(root: root, defaults: defaults)
        await manager.previewCache.flushAutomaticDiskCap()
        let source = CallbackSource { await MainActor.run { manager.prepareForAccountTeardown() } }
        manager.installSupportSourceForTesting(source)
        let result = await sources.thumbnailCacheSnapshot(deadline: .now.advanced(by: .seconds(30)))
        XCTAssertEqual(source.calls, 1, "source must run the real manager's preparation")
        XCTAssertEqual(result, .unavailable)
        await manager.stopForAccountTeardown()
        await manager.previewCache.flushAutomaticDiskCap()
    }

    @MainActor func testPrepareOldOwnerDoesNotUnregisterReplacement() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "issue919-host-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (manager, sources) = makeManager(root: root, defaults: defaults)
        await manager.previewCache.flushAutomaticDiskCap()
        let old = CallbackSource {}
        let replacement = CallbackSource {}
        manager.installSupportSourceForTesting(old)
        sources.registerThumbnailCaches(replacement)
        manager.prepareForAccountTeardown()
        let snapshot = await sources.thumbnailCacheSnapshot(deadline: .now.advanced(by: .seconds(30)))
        XCTAssertEqual(snapshot.availability, .complete)
        XCTAssertEqual(replacement.calls, 1)
        await manager.stopForAccountTeardown()
        await manager.previewCache.flushAutomaticDiskCap()
        let afterStop = await sources.thumbnailCacheSnapshot(deadline: .now.advanced(by: .seconds(30)))
        XCTAssertEqual(afterStop.availability, .complete)
    }

    @MainActor func testConfigureRegistersRealGroupAndPrepareRetiresIt() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "issue919-host-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (manager, sources) = makeManager(root: root, defaults: defaults)
        await manager.previewCache.flushAutomaticDiskCap()
        let blob = root.appendingPathComponent("media/thumbnails.enc/probe.blob")
        try Data([0x41]).write(to: blob)
        manager.configure(
            session: ProtonSession(
                uid: "fixture", accessToken: "fixture", refreshToken: "fixture", keyPassword: "fixture"))
        let before = await sources.thumbnailCacheSnapshot(deadline: .now.advanced(by: .seconds(30)))
        XCTAssertEqual(before.availability, .complete, "setup must scan the isolated caches")
        XCTAssertEqual(before.caches.map(\.kind), [.thumbnail, .preview, .original])
        XCTAssertEqual(before.caches.first?.blobCount, 1)
        manager.prepareForAccountTeardown()
        let after = await sources.thumbnailCacheSnapshot(deadline: .now.advanced(by: .seconds(30)))
        XCTAssertEqual(after, .unavailable)
        await manager.stopForAccountTeardown()
        await manager.previewCache.flushAutomaticDiskCap()
    }

    @MainActor func testStatusReportsEachCacheSizeAndClearsAtTeardown() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "issue919-host-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (manager, _) = makeManager(root: root, defaults: defaults)
        manager.configure(
            session: ProtonSession(
                uid: "fixture", accessToken: "fixture", refreshToken: "fixture", keyPassword: "fixture"))
        VideoByteRangeCache.shared.clearAll()
        let uid = PhotoUID(volumeID: "volume", nodeID: "photo")
        manager.cache.storeToDisk(Data(repeating: 1, count: 11), for: uid)
        manager.previewCache.storeToDisk(Data(repeating: 2, count: 19), for: uid)
        manager.originalsCache.storeToDisk(Data(repeating: 3, count: 29), for: uid)
        let thumbnailBytes = manager.cache.trackedDiskSizeBytes()
        let previewBytes = manager.previewCache.trackedDiskSizeBytes()
        let originalBytes = manager.originalsCache.trackedDiskSizeBytes()
        XCTAssertGreaterThan(thumbnailBytes, 0)
        XCTAssertGreaterThan(previewBytes, 0)
        XCTAssertGreaterThan(originalBytes, 0)
        // An original can also be stored as blocks, which the size and the removal of the originals include.
        let blocks = try storeBlocks()
        let status = await manager.refreshStatus()
        XCTAssertEqual(status.cacheSizeBytes, thumbnailBytes)
        XCTAssertEqual(status.previewCacheSizeBytes, previewBytes)
        XCTAssertEqual(status.originalsCacheSizeBytes, originalBytes + 31)
        XCTAssertEqual(status.totalCacheSizeBytes, thumbnailBytes + previewBytes + originalBytes + 31)
        await manager.purgeOriginalsCache().value
        XCTAssertEqual(manager.status.originalsCacheSizeBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: blocks.path))
        manager.prepareForAccountTeardown()
        let cleared = await manager.refreshStatus()
        XCTAssertEqual(cleared.totalCacheSizeBytes, 0)
        await manager.stopForAccountTeardown()
        await manager.previewCache.flushAutomaticDiskCap()
    }

    @MainActor func testSettingsRemovalsOfTheOldSessionKeepTheFilesOfTheNextSession() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "issue1931-host-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (manager, _) = makeManager(root: root, defaults: defaults)
        func session(_ uid: String) -> ProtonSession {
            ProtonSession(uid: uid, accessToken: "fixture", refreshToken: "fixture", keyPassword: "fixture")
        }
        manager.configure(session: session("old"))
        manager.prepareForAccountTeardown()
        await manager.stopForAccountTeardown()
        let removals = [manager.deleteOfflineCache(), manager.purgeOriginalsCache()]

        // No suspension until the next session has stored its files: the removals start after the handover.
        manager.configure(session: session("next"))
        let uid = PhotoUID(volumeID: "volume", nodeID: "photo")
        manager.previewCache.storeToDisk(Data([1]), for: uid)
        manager.originalsCache.storeToDisk(Data([2]), for: uid)
        let blocks = try storeBlocks()
        defer { try? FileManager.default.removeItem(at: blocks) }
        for removal in removals { await removal.value }

        XCTAssertEqual(manager.previewCache.diskData(for: uid), Data([1]))
        XCTAssertEqual(manager.originalsCache.diskData(for: uid), Data([2]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocks.path))
        await manager.stopForAccountTeardown()
        await manager.previewCache.flushAutomaticDiskCap()
    }
}

private final class CallbackSource: ThumbnailCacheSupportSource, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let action: @Sendable () async -> Void
    init(_ action: @escaping @Sendable () async -> Void) { self.action = action }
    var calls: Int { lock.withLock { count } }
    func thumbnailCacheSupportSnapshot(deadline: ContinuousClock.Instant) async -> ThumbnailCacheSupportSnapshot {
        lock.withLock { count += 1 }
        await action()
        return ThumbnailCacheSupportSnapshot(
            availability: .complete,
            caches: [.init(kind: .thumbnail, blobCount: 1, buckets: [1, 0, 0, 0, 0, 0], totalMiB: 1, readErrors: 0)])
    }
}
