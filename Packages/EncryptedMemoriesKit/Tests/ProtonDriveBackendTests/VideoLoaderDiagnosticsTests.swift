import AVFoundation
import Foundation
import PhotosCore
import ProtonAuth
import ProtonCoreCryptoDrivePatchedGoImplementation
import ProtonCoreCryptoGoInterface
import Testing

@testable import ProtonDriveBackend

/// The `VideoStream` diagnostic of the video resource loader never carries the identifier of a
/// video, like the player diagnostics.
@Suite("Video loader diagnostics", .serialized)
struct VideoLoaderDiagnosticsTests {
    private let uid = PhotoUID(volumeID: "volume-secret-1", nodeID: "node-secret-2")
    private var revision: MediaRevision { MediaRevision(uid: uid, id: "revision") }

    /// A loader for ten blocks of 64 bytes.
    private func makeLoader(
        failingBlockIndices: Set<Int> = [], damagedBlockIndices: Set<Int> = [],
        storage: LibraryStoragePressure = .normal
    ) throws -> (ProtonVideoResourceLoader, VideoByteRangeCache, DiagnosticEventBox, root: URL) {
        injectDefaultCryptoImplementation()
        let key = try #require(CryptoGo.CryptoNewSessionKeyFromToken(Data(repeating: 5, count: 32), "aes256"))
        let clear = Data(repeating: 7, count: 64)
        LoaderDiagnosticBlockURLProtocol.configure(
            try key.encrypt(CryptoGo.CryptoNewPlainMessage(clear)), failingBlockIndices: failingBlockIndices,
            damagedBlockIndices: damagedBlockIndices)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = DriveSession(
            session: ProtonSession(uid: "test", accessToken: "test", refreshToken: "test", keyPassword: "test"),
            store: SessionKeychainStore(service: "tests.loader-diagnostics.unused"), accountCacheDirectory: root,
            urlProtocolClasses: [LoaderDiagnosticBlockURLProtocol.self])
        let crypto = DriveCrypto(addressKeys: [], signers: [])
        let blocks = (1...10).map { index in
            VideoBlock(
                index: index, url: "https://example.invalid/\(root.lastPathComponent)/\(index)", token: nil,
                clearOffset: (index - 1) * clear.count, clearSize: clear.count)
        }
        let events = DiagnosticEventBox()
        let runtimeState = LibraryRuntimeState()
        runtimeState.update { $0.storagePressure = storage }
        let cache = VideoByteRangeCache(
            rootDirectory: root.appendingPathComponent("blocks"), runtimeState: runtimeState)
        let loader = ProtonVideoResourceLoader(
            prepared: PreparedVideo(
                revision: revision, totalSize: blocks.count * clear.count, contentTypeUTI: "public.movie",
                blocks: blocks, sessionKey: key),
            source: PhotoVideoStreamSource(session: session, crypto: crypto, shareID: "test"),
            crypto: crypto, admission: JoinedShutdownGate(), cache: cache,
            diagnostics: { name, fields in events.append(name: name, fields: fields) })
        // Eight loads at the same time, as on a fast connection.
        loader.parallelLoads.canGrow = true
        for _ in 0..<6 { loader.parallelLoads.loaded(bytes: 1, seconds: 1, together: loader.parallelLoads.count) }
        return (loader, cache, events, root)
    }

    /// The player reads many places of a high-bitrate file in turn, and each one plans the read-ahead again. Blocks
    /// that are on disk already start no work there, or the reads delay the block that the player waits for.
    @Test func readAheadStartsNoWorkForDeepBlocksThatAreOnDisk() async throws {
        // A successful load would continue the read-ahead and could claim blocks before the call being tested.
        let failingBlocks = Set(1...10)
        let (loader, cache, _, root) = try makeLoader(failingBlockIndices: failingBlocks)
        defer {
            loader.close()
            try? FileManager.default.removeItem(at: root)
        }
        let owner = cache.captureOwnerGeneration()
        for block in 3...7 {
            #expect(
                cache.store(revision, block: block, encrypted: Data([1]), ticket: owner, ownerGeneration: owner))
        }

        // Two blocks are kept decrypted. Of the deep window, 3 to 8, only block 8 is missing on disk.
        #expect(loader.scheduleForwardPrefetch(afterClearOffset: 0, reason: "test") == [1, 2, 8])
        // A jump, as in scrubbing, loads only the two blocks at the new place.
        #expect(loader.scheduleForwardPrefetch(afterClearOffset: 4 * 64, reason: "test") == [5, 6])
        // A closed player keeps no clear content, also when a decrypt asks for its place late.
        _ = try await loader.decryptedBlocks.block(1) { Data([1]) }
        loader.close()
        await #expect(throws: CancellationError.self) { try await loader.decryptedBlocks.block(1) { Data() } }
        #expect(!loader.decryptedBlocks.contains(1))

        // While the disk takes no blocks, the planner asks for eight blocks for the memory window.
        let (full, _, _, fullRoot) = try makeLoader(failingBlockIndices: failingBlocks, storage: .low)
        defer {
            full.close()
            try? FileManager.default.removeItem(at: fullRoot)
        }
        full.useReadAhead(forPlaybackDuration: 1)
        #expect(full.scheduleForwardPrefetch(afterClearOffset: 0, reason: "test") == Array(1...8))
    }

    /// A block that does not become ready waits for the next block that the player reads. Loading it again at once would
    /// never end, also while the video is paused.
    @Test func aBlockThatDoesNotBecomeReadyIsRequestedOnce() async throws {
        let (loader, cache, _, root) = try makeLoader(failingBlockIndices: [1, 2], damagedBlockIndices: [9, 10])
        defer {
            loader.close()
            try? FileManager.default.removeItem(at: root)
        }
        func requestsAfterReadAhead(from offset: Int) async -> [Int] {
            loader.scheduleForwardPrefetch(afterClearOffset: offset, reason: "test")
            // The later rounds wait for the loads that a finished load starts.
            for _ in 0..<5 {
                for load in loader.lock.withLock({ Array(loader.prefetchTasks.values) }) { await load.task.value }
            }
            return LoaderDiagnosticBlockURLProtocol.takeRequests(of: root.lastPathComponent)
        }
        #expect(await requestsAfterReadAhead(from: 8 * 64) == [9, 10], "Both load, but they never decrypt")
        // After the cache was cleared, the disk refuses the blocks of an open player.
        cache.clearAll()
        #expect(await requestsAfterReadAhead(from: 0) == Array(1...8), "1 and 2 fail, and the disk refuses the rest")
    }

    #if DEBUG
        @Test func aFailedVideoReadKeepsTheReplacementBlock() async throws {
            let (loader, cache, _, root) = try makeLoader(failingBlockIndices: [1])
            defer {
                loader.close()
                try? FileManager.default.removeItem(at: root)
            }
            let revision = self.revision
            let owner = cache.captureOwnerGeneration()
            let block = VideoBlock(
                index: 1, url: "https://example.invalid/\(root.lastPathComponent)/1", token: nil, clearOffset: 0,
                clearSize: 64)
            let replacement = LoaderDiagnosticBlockURLProtocol.encryptedFixture
            #expect(
                cache.store(revision, block: block.index, encrypted: Data([1]), ticket: owner, ownerGeneration: owner))
            await #expect(throws: (any Error).self) {
                try await loader.decryptedBlock(block, priority: .immediate)
            }
            #expect(!cache.contains(revision, block: block.index))

            #expect(
                cache.store(revision, block: block.index, encrypted: Data([1]), ticket: owner, ownerGeneration: owner))
            await #expect(throws: (any Error).self) {
                try await PreparedVideo.$didReadCachedBlockForTesting.withValue(
                    {
                        _ = cache.store(
                            revision, block: block.index, encrypted: replacement, ticket: owner, ownerGeneration: owner)
                    },
                    operation: {
                        try await loader.decryptedBlock(block, priority: .immediate)
                    })
            }

            #expect(cache.lookup(revision, block: block.index).encrypted == replacement)
            let (clear, hit) = try await loader.decryptedBlock(block, priority: .immediate)
            #expect(hit)
            #expect(clear == Data(repeating: 7, count: 64))
        }
    #endif

    /// `total` is the rate of the connection, and `each` is the most that the server gives one request, in blocks per
    /// second.
    @Test(arguments: [
        (total: 0.15, each: 2.0, loads: 4), (total: 4, each: 2, loads: 4), (total: 99, each: 0.3, loads: 8),
    ])
    func moreBlocksLoadTogetherOnlyWhileThatIsFaster(total: Double, each: Double, loads: Int) {
        var parallel = VideoParallelLoads()
        func load(rounds: Int, total: Double) {
            for _ in 0..<rounds {
                let together = parallel.count
                let seconds = 1 / min(each, total / Double(together))
                for load in 0..<together {
                    parallel.loaded(bytes: 1, seconds: load == 0 ? 10_000 : seconds, together: together)
                }
            }
        }
        load(rounds: 3, total: total)
        #expect(parallel.count == 2, "Nothing joins the two blocks that opening needs")
        parallel.canGrow = true
        load(rounds: 6, total: total)
        #expect(parallel.count == loads)
        load(rounds: 6, total: 0.01)
        #expect(parallel.count == 4, "The connection became slow")
    }

    /// The error events of the deep-warm and prefetch strategies report only the error's type,
    /// never its description: a `URLError` description carries the failing block URL, and a URL
    /// component cannot be proven free of identifiers.
    @Test func loaderDiagnosticsErrorsCarryOnlyTheErrorType() async throws {
        // Ten blocks keep read-ahead over the hot window, so blocks past it are deep-warmed; the
        // deep blocks answer HTTP 500, which fails both the deep warm and the opening tail
        // prefetch while the head blocks still serve bytes.
        let (loader, _, events, root) = try makeLoader(failingBlockIndices: [9, 10])
        defer { try? FileManager.default.removeItem(at: root) }
        defer { loader.close() }
        loader.useReadAhead(forPlaybackDuration: 1)
        loader.primePlaybackStart()
        let asset = AVURLAsset(url: URL(string: "protonvideo://diagnostics/loader.mov")!)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "tests.loader-diagnostics"))
        let load = Task { _ = try? await asset.load(.duration) }
        defer {
            asset.cancelLoading()
            load.cancel()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(events.hasErrored(strategy: "deepWarm") && events.hasErrored(strategy: "prefetch")),
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(10))
        }
        let all = events.all
        #expect(!events.strategies.isEmpty, "\(events.strategies)")
        #expect(
            all.contains { $0.fields["strategy"] == "deepWarm" && $0.fields["error"] != nil },
            "the deep-warm error event was observed")
        #expect(
            all.contains { $0.fields["strategy"] == "prefetch" && $0.fields["error"] != nil },
            "the prefetch error event was observed")
        for event in all {
            #expect(event.name == "VideoStream", "\(event.name)")
            #expect(event.fields["uid"] == nil, "\(event.fields)")
            for value in event.fields.values {
                #expect(!value.contains(uid.volumeID) && !value.contains(uid.nodeID), "\(value)")
                // An interpolated error description would carry `block fetch HTTP 500`.
                #expect(!value.contains("block fetch"), "\(value)")
            }
        }
    }
}

/// Collects the loader events from several queues without losing any.
private final class DiagnosticEventBox: @unchecked Sendable {
    struct Event {
        let name: String
        let fields: [String: String]
    }
    private let lock = NSLock()
    private var stored: [Event] = []
    var all: [Event] { lock.withLock { stored } }
    var strategies: Set<String> { lock.withLock { Set(stored.compactMap { $0.fields["strategy"] }) } }
    func hasErrored(strategy: String) -> Bool {
        lock.withLock {
            stored.contains { $0.fields["strategy"] == strategy && $0.fields["error"] != nil }
        }
    }
    func append(name: String, fields: [String: String]) {
        lock.withLock { stored.append(Event(name: name, fields: fields)) }
    }
}

/// Answers requests with the configured encrypted bytes, like the streaming-lifetime fixture.
/// Configured block indices fail with HTTP 500, which `DriveSession.fetchBlock` reports as an
/// `apiError` whose message interpolates the status.
private final class LoaderDiagnosticBlockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bytes = Data()
    nonisolated(unsafe) private static var failingBlockIndices: Set<Int> = []
    nonisolated(unsafe) private static var damagedBlockIndices: Set<Int> = []
    nonisolated(unsafe) private static var requests: [URL] = []
    static var encryptedFixture: Data { lock.withLock { bytes } }

    static func configure(_ data: Data, failingBlockIndices: Set<Int>, damagedBlockIndices: Set<Int>) {
        lock.withLock {
            self.bytes = data
            self.failingBlockIndices = failingBlockIndices
            self.damagedBlockIndices = damagedBlockIndices
        }
    }
    /// The requested blocks of one loader since the last call, in the order of the file. A loader of an earlier test can
    /// still send its last requests.
    static func takeRequests(of loader: String) -> [Int] {
        lock.withLock {
            defer { requests = [] }
            return requests.filter { $0.pathComponents.contains(loader) }.map(blockIndex).sorted()
        }
    }
    private static func blockIndex(_ url: URL) -> Int { Int(url.lastPathComponent) ?? -1 }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let index = Self.blockIndex(request.url!)
        let (data, failing) = Self.lock.withLock {
            Self.requests.append(request.url!)
            return (Self.damagedBlockIndices.contains(index) ? Data([1]) : Self.bytes, Self.failingBlockIndices)
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: failing.contains(index) ? 500 : 200,
            httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
