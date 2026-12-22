import Foundation
import PhotosCore
import Testing

@testable import ProtonDriveBackend

@Suite("Video byte-range cache generations")
struct VideoByteRangeCacheTests {
    @Test func staleLookupTicketCannotWriteWithCurrentOwner() {
        let fixture = makeCache()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = fixture.cache
        let photo = revision("stale-ticket-current-owner")
        let staleTicket = cache.lookup(photo, block: 1).ticket
        cache.clearAll()
        let currentOwner = cache.captureOwnerGeneration()

        #expect(
            !cache.store(
                photo, block: 1, encrypted: Data([42]), ticket: staleTicket,
                ownerGeneration: currentOwner))
        #expect(cache.lookup(photo, block: 1).encrypted == nil)
    }

    @Test func theLimitControlsEvictionAndPreservesCurrentVideo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = VideoByteRangeCache(rootDirectory: root, limit: { _, _ in 10 })
        let old = revision("policy-old")
        let current = revision("policy-current")
        let oldTicket = cache.lookup(old, block: 0).ticket
        #expect(
            cache.store(
                old, block: 0, encrypted: Data(repeating: 1, count: 6), ticket: oldTicket,
                ownerGeneration: oldTicket))
        let currentTicket = cache.lookup(current, block: 0).ticket
        #expect(
            cache.store(
                current, block: 0, encrypted: Data(repeating: 2, count: 11), ticket: currentTicket,
                ownerGeneration: currentTicket))
        #expect(cache.lookup(old, block: 0).encrypted == nil)
        #expect(cache.lookup(current, block: 0).encrypted == Data(repeating: 2, count: 11))
        // The floor holds while the free space is unknown.
        #expect(
            VideoByteRangeCache.limit(cacheBytes: 1 << 40, directory: root, availableCapacity: { _ in nil })
                == 512 << 20)
    }

    @Test func aBlockOfAnotherRevisionIsNeverServedAndLocalDataDeletionRemovesAll() {
        let fixture = makeCache()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let photo = PhotoUID(volumeID: "volume", nodeID: "edited")
        let first = MediaRevision(uid: photo, id: "first")
        let second = MediaRevision(uid: photo, id: "second")
        let owner = fixture.cache.captureOwnerGeneration()
        #expect(fixture.cache.store(first, block: 1, encrypted: Data([1]), ticket: owner, ownerGeneration: owner))
        #expect(!fixture.cache.contains(second, block: 1))
        #expect(fixture.cache.lookup(second, block: 1).encrypted == nil)
        #expect(fixture.cache.lookup(first, block: 1).encrypted == Data([1]))
        #expect(
            BackupLocalDataPurge.localDataRoots(widgetFolder: nil).contains {
                VideoByteRangeCache().root.path.hasPrefix($0.path + "/")
            })
    }

    @Test func evictionStartsOnlyAboveTheLimitAndRemovesOldest() throws {
        let fixture = makeCache(limit: 10)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = fixture.cache
        let oldest = revision("oldest")
        let newer = revision("newer")
        let exact = revision("exact")
        let trigger = revision("trigger")
        func put(_ photo: MediaRevision, _ size: Int) {
            let ticket = cache.lookup(photo, block: 0).ticket
            #expect(
                cache.store(
                    photo, block: 0, encrypted: Data(repeating: 1, count: size), ticket: ticket,
                    ownerGeneration: ticket))
        }
        put(oldest, 4)
        let firstDirectory = try #require(
            FileManager.default.contentsOfDirectory(at: fixture.root, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: firstDirectory.path)
        put(newer, 4)
        put(exact, 2)
        #expect(cache.lookup(oldest, block: 0).encrypted != nil)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: firstDirectory.path)
        put(trigger, 2)
        #expect(cache.lookup(oldest, block: 0).encrypted == nil)
        #expect(cache.lookup(newer, block: 0).encrypted != nil)
        #expect(cache.lookup(exact, block: 0).encrypted != nil)
        #expect(cache.lookup(trigger, block: 0).encrypted != nil)
    }

    @Test func storagePressurePausesWritesAndEvictsAtCritical() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EncryptedMemories-video-pressure-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = LibraryRuntimeState()
        let cache = VideoByteRangeCache(rootDirectory: root, runtimeState: runtime)
        let photo = revision("pressure")
        let first = cache.lookup(photo, block: 1)
        #expect(
            cache.store(
                photo, block: 1, encrypted: Data([1]), ticket: first.ticket,
                ownerGeneration: first.ticket))

        runtime.update { $0.storagePressure = .low }
        let low = cache.lookup(photo, block: 2)
        #expect(
            !cache.store(
                photo, block: 2, encrypted: Data([2]), ticket: low.ticket,
                ownerGeneration: low.ticket))
        #expect(cache.lookup(photo, block: 1).encrypted == Data([1]))

        runtime.update { $0.storagePressure = .critical }
        for _ in 0..<100 where cache.lookup(photo, block: 1).encrypted != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(cache.lookup(photo, block: 1).encrypted == nil)
        runtime.update { $0.storagePressure = .normal }
        let recovered = cache.lookup(photo, block: 3)
        #expect(
            cache.store(
                photo, block: 3, encrypted: Data([3]), ticket: recovered.ticket,
                ownerGeneration: first.ticket))
    }
    @Test func closedPlayerCannotPublishQueuedBytesOrInvalidateAnotherPlayer() async {
        let fixture = makeCache()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = fixture.cache
        let photo = revision("closed-player")
        let owner = VideoCacheWriteOwner()
        let other = VideoCacheWriteOwner()
        let generation = cache.captureOwnerGeneration()
        let lookup = cache.lookup(photo, block: 1)
        let queue = DispatchQueue(label: "tests.video-cache.queued-write")
        queue.suspend()
        let stored = await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(
                    returning: cache.store(
                        photo, block: 1, encrypted: Data([1]), ticket: lookup.ticket,
                        ownerGeneration: generation, publicationOwner: owner))
            }
            owner.close()
            queue.resume()
        }
        #expect(stored == false)
        #expect(cache.lookup(photo, block: 1).encrypted == nil)
        #expect(
            await cache.storeAsync(
                photo, block: 1, encrypted: Data([2]), ticket: lookup.ticket,
                ownerGeneration: generation, publicationOwner: other))
        #expect(cache.lookup(photo, block: 1).encrypted == Data([2]))
    }

    private func makeCache(limit: Int64 = 1024 * 1024) -> (cache: VideoByteRangeCache, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "EncryptedMemories-VideoByteRangeCacheTests-\(UUID().uuidString)", isDirectory: true)
        return (VideoByteRangeCache(rootDirectory: root, limit: { _, _ in limit }), root)
    }

    private func revision(_ node: String) -> MediaRevision {
        MediaRevision(uid: PhotoUID(volumeID: "video-cache-test-volume", nodeID: node), id: "revision")
    }

    @Test func newerRequestWinsWhenOlderRequestCompletesLast() {
        let fixture = makeCache()
        let cache = fixture.cache
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let photo = revision("new-first-old-last")

        let oldOwner = cache.captureOwnerGeneration()
        let oldRequest = cache.lookup(photo, block: 1)
        #expect(oldRequest.encrypted == nil)

        cache.clearAll()
        let newOwner = cache.captureOwnerGeneration()
        let newRequest = cache.lookup(photo, block: 1)
        #expect(newRequest.encrypted == nil)
        #expect(
            cache.store(
                photo,
                block: 1,
                encrypted: Data("new".utf8),
                ticket: newRequest.ticket,
                ownerGeneration: newOwner
            ))
        #expect(
            cache.store(
                photo,
                block: 1,
                encrypted: Data("old".utf8),
                ticket: oldRequest.ticket,
                ownerGeneration: oldOwner
            ) == false)

        #expect(cache.lookup(photo, block: 1).encrypted == Data("new".utf8))
    }

    @Test func abandonedMissDoesNotReserveOrConsumeTheNextRequest() {
        let fixture = makeCache()
        let cache = fixture.cache
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let photo = revision("abandoned-miss")

        let owner = cache.captureOwnerGeneration()
        // This request models a failed or cancelled network operation. It captures no cache-side
        // reservation, and therefore has no state that the next successful request can consume.
        _ = cache.lookup(photo, block: 2)
        let successfulRequest = cache.lookup(photo, block: 2)

        #expect(
            cache.store(
                photo,
                block: 2,
                encrypted: Data("survivor".utf8),
                ticket: successfulRequest.ticket,
                ownerGeneration: owner
            ))
        #expect(cache.lookup(photo, block: 2).encrypted == Data("survivor".utf8))
    }

    @Test func staleOwnerCannotUsePostClearLookup() {
        let fixture = makeCache()
        let cache = fixture.cache
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let photo = revision("stale-owner-post-clear")

        let staleOwner = cache.captureOwnerGeneration()
        cache.clearAll()
        let freshOwner = cache.captureOwnerGeneration()
        let freshLookup = cache.lookup(photo, block: 3)

        #expect(
            cache.store(
                photo,
                block: 3,
                encrypted: Data("stale".utf8),
                ticket: freshLookup.ticket,
                ownerGeneration: staleOwner
            ) == false)
        #expect(cache.lookup(photo, block: 3).encrypted == nil)
        #expect(
            cache.store(
                photo,
                block: 3,
                encrypted: Data("fresh".utf8),
                ticket: freshLookup.ticket,
                ownerGeneration: freshOwner
            ))
        #expect(cache.lookup(photo, block: 3).encrypted == Data("fresh".utf8))
    }

    @Test func asyncRangeCacheRoundTripUsesTheSameGenerationContract() async throws {
        let fixture = makeCache()
        let cache = fixture.cache
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let photo = revision("async-round-trip")
        let owner = cache.captureOwnerGeneration()
        let lookup = await cache.lookupAsync(photo, block: 1)

        #expect(
            await cache.storeAsync(
                photo,
                block: 1,
                encrypted: Data("async-payload".utf8),
                ticket: lookup.ticket,
                ownerGeneration: owner
            ))
        let result = await cache.lookupAsync(photo, block: 1)
        #expect(result.encrypted == Data("async-payload".utf8))
        #expect(await cache.sizeOnDiskAsync() == 13)

        // A block that cannot be removed still counts.
        let files = FileManager.default
        let folder = try #require(files.contentsOfDirectory(at: fixture.root, includingPropertiesForKeys: nil).first)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        await cache.clearAllAsync()
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(await cache.sizeOnDiskAsync() == 13)
        await cache.clearAllAsync()
        #expect(await cache.sizeOnDiskAsync() == 0)
    }
}
