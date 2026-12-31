import CryptoKit
import Foundation
import PhotosCore
import Testing

@testable import MediaByteCache

/// A `FullMediaProvider` spy that counts `originalData` calls and emits deterministic byte progress,
/// so tests can assert the cache-first helper never hits the network on a warm cache.
private actor SpyMediaProvider: FullMediaProvider {
    let bytes: Data
    private(set) var originalCallCount = 0
    private(set) var previewCallCount = 0

    init(bytes: Data) { self.bytes = bytes }

    func preview(for uid: PhotoUID) async throws -> Data {
        previewCallCount += 1
        return bytes
    }

    func originalData(
        for uid: PhotoUID,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        originalCallCount += 1
        onProgress(0.5)
        onProgress(1.0)
        return bytes
    }
}

/// Delivers an original only after the test releases it. This models the SDK path that ignores task
/// cancellation while a cache clear advances the writer generation.
private actor BlockingOriginalProvider: FullMediaProvider {
    let bytes: Data
    private var continuation: CheckedContinuation<Void, Never>?

    init(bytes: Data) { self.bytes = bytes }

    func preview(for uid: PhotoUID) async throws -> Data {
        try await originalData(for: uid, onProgress: { _ in })
    }

    func originalData(
        for uid: PhotoUID,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        await withCheckedContinuation { continuation = $0 }
        onProgress(1)
        return bytes
    }

    func hasEntered() -> Bool { continuation != nil }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

/// Thread-safe holder for the last progress value the closure observed (the closure is `@Sendable`
/// and synchronous, so it can't await an actor).
private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _last: Double = -1
    var last: Double {
        lock.lock()
        defer { lock.unlock() }
        return _last
    }
    func set(_ v: Double) {
        lock.lock()
        _last = v
        lock.unlock()
    }
}

@Suite struct EncryptedOriginalProviderTests {
    private func uniqueRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("eop-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeCache() -> ThumbnailCache {
        // Default init uses a process-ephemeral key, so store to read round-trips within one instance work.
        ThumbnailCache(namespace: "originals-\(UUID().uuidString.prefix(8))", rootDirectory: uniqueRoot())
    }

    private func uid(_ id: String) -> PhotoUID { PhotoUID(volumeID: "vol-1", nodeID: id) }

    @Test func aCancelledPreviewDoesNotDecodeOrWriteLateBytes() async {
        let cache = makeCache()
        let provider = BlockingOriginalProvider(bytes: Data([1]))
        let source = EncryptedOriginalProvider(media: provider, cache: cache, policy: .persisting)
        let photo = uid("late-preview")
        let task = Task {
            try await source.preview(for: photo) { _ in
                Issue.record("a hidden preview started decoding")
                return true
            }
        }
        while !(await provider.hasEntered()) { await Task.yield() }
        task.cancel()
        await provider.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(cache.diskData(for: photo) == nil)
    }

    /// Cache hits return cached bytes and do not call `FullMediaProvider.originalData`.
    @Test func cacheHitAvoidsOriginalData() async throws {
        let cache = makeCache()
        let u = uid("hit")
        let cached = Data("cached-original-bytes".utf8)
        cache.storeToDisk(cached, for: u)  // prime the encrypted cache

        let spy = SpyMediaProvider(bytes: Data("network".utf8))
        let box = ProgressBox()
        let helper = EncryptedOriginalProvider(media: spy, cache: cache, policy: .readOnly)

        let out = try await helper.originalData(for: u, onProgress: { box.set($0) })

        #expect(out == cached)
        #expect(await spy.originalCallCount == 0)  // the key guarantee
        #expect(box.last == 1.0)  // a warm hit "completes" for progress UIs
        #expect(cache.diskData(for: u) == cached)  // LRU touch didn't corrupt the blob
    }

    /// Cache miss downloads via the provider, then seals the bytes into the encrypted cache when persisting.
    @Test func cacheMissDownloadsThenStoresWhenEnabled() async throws {
        let cache = makeCache()
        let u = uid("miss")
        let net = Data("network-original-bytes".utf8)
        let spy = SpyMediaProvider(bytes: net)
        let helper = EncryptedOriginalProvider(media: spy, cache: cache, policy: .persisting)

        let out = try await helper.originalData(for: u)

        #expect(out == net)
        #expect(await spy.originalCallCount == 1)
        #expect(cache.diskData(for: u) == net)  // stored for later viewer/export reuse
    }

    /// A preview loads once, and again when the cached one does not decode. A photo that is not in Proton yet never
    /// enters the cache.
    @Test func aPreviewLoadsOnceAndAPendingPhotoIsNotStored() async throws {
        let cache = makeCache()
        let spy = SpyMediaProvider(bytes: Data("preview".utf8))
        let helper = EncryptedOriginalProvider(media: spy, cache: cache, policy: .persisting)
        let decode: @Sendable (Data) -> String? = { $0 == spy.bytes ? "preview" : nil }
        let pending = PhotoUID(localPending: .photoLibrary, identifier: "pending")
        for _ in 0..<2 {
            #expect(try await helper.preview(for: uid("photo"), decode: decode) == "preview")
            #expect(try await helper.preview(for: pending, decode: decode) == "preview")
        }
        #expect(await spy.previewCallCount == 3)
        #expect(!cache.has(pending))

        cache.storeToDisk(Data("damaged".utf8), for: uid("photo"))
        #expect(try await helper.preview(for: uid("photo"), decode: decode) == "preview")
        #expect(cache.diskData(for: uid("photo")) == spy.bytes)
    }

    @Test func aPausedWriteDoesNotTrimOlderOriginals() async throws {
        let runtime = LibraryRuntimeState()
        let root = uniqueRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ThumbnailCache(
            namespace: "test", derivative: "original", rootDirectory: root, runtimeState: runtime)
        let old = uid("older")
        let bytes = Data("old".utf8)
        cache.storeToDisk(bytes, for: old)
        let provider = EncryptedOriginalProvider(
            media: SpyMediaProvider(bytes: bytes), cache: cache, policy: .persisting)
        runtime.update { $0.storagePressure = .low }
        let result = try await provider.data(
            for: uid("new"), limit: { _, _ in Issue.record("a paused write must not trim older copies") },
            decode: { $0 }, load: { bytes })
        await result.persist?()
        #expect(result.decoded == bytes)
        #expect(cache.diskData(for: old) == bytes)
        #expect(!cache.has(uid("new")))
        runtime.update { $0.storagePressure = .normal }
        try FileManager.default.removeItem(at: root)
        let failed = try await provider.data(
            for: uid("new"), limit: { _, _ in Issue.record("a failed write must not trim older copies") },
            decode: { $0 }, load: { bytes })
        await failed.persist?()
        #expect(failed.decoded == bytes)
        #expect(!cache.has(uid("new")))
    }

    @Test func cancellingDuringDecodeLeavesTheDiskUntouched() async throws {
        let root = uniqueRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ThumbnailCache(namespace: "test", derivative: "original", rootDirectory: root)
        let provider = EncryptedOriginalProvider(
            media: SpyMediaProvider(bytes: Data("new".utf8)), cache: cache, policy: .persisting)
        let photo = uid("cancelled")
        let decoding = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let task = Task {
            defer { decoding.continuation.finish() }
            let result = try await provider.originalBytes(for: photo, onProgress: { _ in }) { bytes in
                decoding.continuation.yield()
                resume.wait()
                return bytes
            }
            await result.persist?()
            return result.decoded
        }
        for await _ in decoding.stream { break }
        task.cancel()
        resume.signal()
        _ = try await task.value
        #expect(!cache.has(photo))
    }

    @Test func aClearDuringTheCacheLookupRejectsTheMissWriter() async throws {
        let root = uniqueRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ThumbnailCache(namespace: "test", derivative: "preview", rootDirectory: root)
        let photo = uid("cleared-during-lookup")
        cache.storeToDisk(Data("bad".utf8), for: photo)
        let spy = SpyMediaProvider(bytes: Data("network".utf8))
        let provider = EncryptedOriginalProvider(media: spy, cache: cache, policy: .persisting)
        let lookup = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let read = Task {
            defer { lookup.continuation.finish() }
            return try await provider.preview(for: photo) { bytes -> String? in
                if bytes == spy.bytes { return "network" }
                lookup.continuation.yield()
                resume.wait()
                return nil
            }
        }
        for await _ in lookup.stream { break }
        await cache.clear()
        resume.signal()
        #expect(try await read.value == "network")
        #expect(cache.diskData(for: photo) == nil)
    }

    /// Read-only policy reuses a warm cache without growing it on a miss.
    @Test func readOnlyPolicyDoesNotStoreOnMiss() async throws {
        let cache = makeCache()
        let u = uid("readonly")
        let net = Data("net-bytes".utf8)
        let spy = SpyMediaProvider(bytes: net)
        let helper = EncryptedOriginalProvider(media: spy, cache: cache, policy: .readOnly)

        let out = try await helper.originalData(for: u)

        #expect(out == net)
        #expect(await spy.originalCallCount == 1)
        #expect(cache.diskData(for: u) == nil)  // export read must not seed the cache
    }

    @Test func destructiveClearRejectsLateOriginalWriter() async throws {
        let cache = makeCache()
        let provider = BlockingOriginalProvider(bytes: Data("late-original".utf8))
        let helper = EncryptedOriginalProvider(media: provider, cache: cache, policy: .persisting)
        let uid = uid("late-original")
        let load = Task { try await helper.originalData(for: uid) }

        for _ in 0..<40 {
            if await provider.hasEntered() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await provider.hasEntered())
        await cache.clear()
        await provider.release()
        _ = try await load.value

        #expect(cache.diskData(for: uid) == nil)
    }

    @Test func accountChangeRejectsLateOriginalOwner() async throws {
        let cache = makeCache()
        cache.configure(accountUID: "acct-A", key: SymmetricKey(size: .bits256))
        let provider = BlockingOriginalProvider(bytes: Data("account-a".utf8))
        let helper = EncryptedOriginalProvider(media: provider, cache: cache, policy: .persisting)
        let photo = uid("account-change")
        let load = Task { try await helper.originalData(for: photo) }

        for _ in 0..<40 {
            if await provider.hasEntered() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await provider.hasEntered())
        cache.configure(accountUID: "acct-B", key: SymmetricKey(size: .bits256))
        await provider.release()

        do {
            _ = try await load.value
            Issue.record("An account-A owner must fail after account-B configuration")
        } catch let error as EncryptedOriginalProviderError {
            #expect(error == .sessionInvalidated)
        }
        #expect(cache.diskData(for: photo) == nil)
    }
}
