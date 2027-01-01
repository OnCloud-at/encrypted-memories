import CryptoKit
import Foundation
import PhotosCore
import Testing

@testable import MediaByteCache

private let byteCacheTestKey = SymmetricKey(size: .bits256)

private actor AsyncLatch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func signal() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll(keepingCapacity: false)
        for waiter in pending {
            waiter.resume()
        }
    }
}

@Suite("MediaByteCache")
struct MediaByteCacheTests {
    private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47])

    private func png() -> Data {
        var data = Self.pngSignature
        data.append(Data([0x0D, 0x0A, 0x1A, 0x0A]))
        data.append(Data((0..<512).map { UInt8($0 % 251) }))
        return data
    }

    private func uniqueNamespace() -> String {
        "byte-cache-\(UUID().uuidString)"
    }

    private func uniqueRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EncryptedMemoriesKit-byte-cache-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func uid(_ id: String = "node-1") -> PhotoUID {
        PhotoUID(volumeID: "vol-1", nodeID: id)
    }

    @Test func originalsTrimUsesItsOwnListingAndTheFreeSpaceReadAfterIt() throws {
        let root = uniqueRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = ThumbnailCache(
            namespace: "original", derivative: "original", rootDirectory: root, runtimeState: LibraryRuntimeState())
        let directory = root.appendingPathComponent("original.enc")
        for index in 0..<32 {  // 32 sparse files of 128 MiB: 4 GiB of size without the bytes, oldest first.
            let blob = directory.appendingPathComponent("\(index).blob")
            FileManager.default.createFile(atPath: blob.path, contents: nil)
            let handle = try FileHandle(forWritingTo: blob)
            try handle.truncate(atOffset: 128 << 20)
            try handle.close()
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(index))], ofItemAtPath: blob.path)
        }
        func remaining() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: directory.path).count }

        #expect(!original.enforceOriginalsLimit(availableCapacity: { _ in nil }))  // Unknown free space: no trim.
        #expect(try remaining() == 32)

        // This pass reads 8 GiB free after its listing, but another pass trims before the reading arrives. The other
        // pass keeps 9 files (limit 8/10 + 4/10 GiB, target 64 MiB lower). The late reading removes nothing more.
        original.enforceOriginalsLimit(availableCapacity: { _ in
            original.enforceOriginalsLimit(availableCapacity: { _ in 8 << 30 })
            return 8 << 30
        })
        #expect(try remaining() == 9)

        // A failed listing is not an empty cache: it removes nothing and leaves no total for the next pass to skip on.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        #expect(!original.enforceOriginalsLimit(availableCapacity: { _ in 0 }))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(original.enforceOriginalsLimit(availableCapacity: { _ in 0 }))
        #expect(try remaining() == 3)  // The 512 MiB floor, target 480 MiB.
    }

    @Test func lateCriticalStorageEventKeepsTheFilesOfTheNextAccount() async {
        let root = uniqueRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = ThumbnailCache(
            namespace: "original", derivative: "original", rootDirectory: root, runtimeState: LibraryRuntimeState())
        original.configure(accountUID: "acct-B", key: byteCacheTestKey)
        let photo = uid("next-account")
        original.storeToDisk(png(), for: photo)

        #expect(await !original.clearIfStorageIsCritical())  // The pressure ended before the event arrived.
        #expect(original.diskData(for: photo) == png())
    }

    @Test func storagePressurePausesOptionalWritesAndEvictsThemAtCritical() async throws {
        let root = uniqueRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = LibraryRuntimeState()
        let thumbnail = ThumbnailCache(
            namespace: "thumb", derivative: "thumbnail", rootDirectory: root, runtimeState: runtime)
        let preview = ThumbnailCache(
            namespace: "preview", derivative: "preview", rootDirectory: root, runtimeState: runtime)
        let original = ThumbnailCache(
            namespace: "original", derivative: "original", rootDirectory: root, runtimeState: runtime)
        let photo = uid("pressure")
        for cache in [thumbnail, preview, original] {
            cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
            #expect(cache.storeToDisk(png(), for: photo, ifCurrent: cache.captureWriterGeneration()) == .stored)
        }

        runtime.update { $0.storagePressure = .low }
        #expect(
            thumbnail.storeToDisk(png(), for: uid("low"), ifCurrent: thumbnail.captureWriterGeneration()) == .stored)
        for cache in [preview, original] {
            #expect(
                cache.storeToDisk(png(), for: uid("low"), ifCurrent: cache.captureWriterGeneration()) == .storagePaused)
            #expect(cache.diskData(for: photo) == png())
        }

        for cache in [preview, original] {
            #expect(cache.trackedDiskSizeBytes() > 0)
            let directory = cache.diskURL(for: photo).deletingLastPathComponent()
            try Data().write(to: directory.appendingPathComponent("empty.blob"))
            try Data().write(to: directory.appendingPathComponent(".hidden"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 3)
        }

        runtime.update { $0.storagePressure = .critical }
        #expect(
            thumbnail.storeToDisk(png(), for: uid("critical"), ifCurrent: thumbnail.captureWriterGeneration())
                == .storagePaused)
        for _ in 0..<100 {
            let previewFiles = try? FileManager.default.contentsOfDirectory(
                atPath: preview.diskURL(for: photo).deletingLastPathComponent().path)
            let originalFiles = try? FileManager.default.contentsOfDirectory(
                atPath: original.diskURL(for: photo).deletingLastPathComponent().path)
            if previewFiles?.isEmpty == true && originalFiles?.isEmpty == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for cache in [preview, original] {
            #expect(
                try FileManager.default.contentsOfDirectory(
                    atPath: cache.diskURL(for: photo).deletingLastPathComponent().path
                ).isEmpty)
            #expect(cache.diskSizeBytes() == 0)
            #expect(cache.trackedDiskSizeBytes() == 0)
        }
        #expect(thumbnail.diskData(for: photo) == png())
        await thumbnail.store(png(), for: uid("ram"))
        #expect(await thumbnail.data(for: uid("ram")) == png())
        #expect(thumbnail.diskData(for: uid("ram")) == nil)

        runtime.update { $0.storagePressure = .normal }
        #expect(
            original.storeToDisk(png(), for: uid("recovered"), ifCurrent: original.captureWriterGeneration()) == .stored
        )
    }

    private func sourceGraph(
        retaining uids: [PhotoUID],
        authoritative: Bool
    ) -> (graph: LibrarySourceGraph, scope: ThumbnailRetentionDerivedDataScope) {
        let source = LibrarySource(
            id: SourceID("cache-source"),
            capabilities: .readThumbnail
        )
        let graph = LibrarySourceGraph()
        let sourceSetLease = graph.beginSourceSetRefresh()
        _ = graph.commitSourceSet([source], using: sourceSetLease)
        let refresh = graph.beginRefresh(source.id)!
        _ = graph.commit(
            uids.enumerated().map { offset, uid in
                .complete(
                    PhotoItem(
                        uid: uid,
                        captureTime: Date(timeIntervalSince1970: TimeInterval(offset)),
                        mediaType: "image/jpeg"
                    )
                )
            },
            validationToken: nil,
            using: refresh
        )
        if !authoritative { _ = graph.beginRefresh(source.id) }
        return (graph, graph.snapshot().thumbnailRetentionScope)
    }

    @Test func encryptedBlobHasNoPlaintextAndRoundTrips() throws {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)

        let plaintext = png()
        cache.storeToDisk(plaintext, for: uid())

        let blob = try Data(contentsOf: cache.diskURL(for: uid()))
        #expect(!blob.isEmpty)
        #expect(blob != plaintext)
        #expect(blob.range(of: plaintext) == nil)
        #expect(blob.range(of: Self.pngSignature) == nil)
        #expect(blob.count >= plaintext.count + 12 + 16)  // nonce(12) + ciphertext + tag(16)
        #expect(cache.diskData(for: uid()) == plaintext)
    }

    @Test func configuredCacheSurvivesAcrossInstances() {
        let namespace = uniqueNamespace()
        let root = uniqueRoot()
        let first = ThumbnailCache(namespace: namespace, rootDirectory: root)
        first.configure(accountUID: "acct-A", key: byteCacheTestKey)
        first.storeToDisk(png(), for: uid())

        let relaunched = ThumbnailCache(namespace: namespace, rootDirectory: root)
        relaunched.configure(accountUID: "acct-A", key: byteCacheTestKey)

        #expect(relaunched.has(uid()) == true)
        #expect(relaunched.diskData(for: uid()) == png())
    }

    @Test func oneAccountContextConfiguresEveryDerivativeWithTheSameKey() {
        let root = uniqueRoot()
        let context = LocalMediaCacheContext(accountUID: "acct-context", keyPassword: "key-password")
        let thumbnail = ThumbnailCache(namespace: "context", derivative: "thumbnail", rootDirectory: root)
        let preview = ThumbnailCache(namespace: "context", derivative: "preview", rootDirectory: root)
        context.configure(thumbnail, preview)

        thumbnail.storeToDisk(png(), for: uid("thumbnail"))
        preview.storeToDisk(png(), for: uid("preview"))

        #expect(thumbnail.diskData(for: uid("thumbnail")) == png())
        #expect(preview.diskData(for: uid("preview")) == png())
    }

    @Test func missingKeyIsCacheMissNotCrash() {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: nil)
        cache.storeToDisk(png(), for: uid())

        #expect(cache.has(uid()) == false)
        #expect(cache.diskData(for: uid()) == nil)
    }

    @Test func corruptBlobIsMissAndDeleted() throws {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        cache.storeToDisk(png(), for: uid())

        let url = cache.diskURL(for: uid())
        try Data([1, 2, 3, 4, 5, 6, 7, 8]).write(to: url)

        #expect(cache.diskData(for: uid()) == nil)
        #expect(FileManager.default.fileExists(atPath: url.path) == false)
    }

    #if DEBUG
        @Test(arguments: [false, true], ["thumbnail", "preview", "original"])
        func aCorruptReadKeepsTheReplacementWrittenDuringAuthentication(probing: Bool, derivative: String) throws {
            let root = uniqueRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let cache = ThumbnailCache(namespace: uniqueNamespace(), derivative: derivative, rootDirectory: root)
            cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
            let photo = uid()
            let replacement = png()
            try Data([1]).write(to: cache.diskURL(for: photo))

            let stale = ThumbnailCache.$didReadDiskBlobForTesting.withValue(
                { cache.storeToDisk(replacement, for: photo) },
                operation: { probing ? cache.hasAuthenticatedDiskData(photo) : cache.diskData(for: photo) != nil })

            #expect(!stale)
            #expect(cache.diskData(for: photo) == replacement)
            #expect(cache.hasUsableDiskData(photo))
        }

        @Test(arguments: [false, true])
        func anOlderValidReadCannotProveItsReplacement(probing: Bool) throws {
            let root = uniqueRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let namespace = uniqueNamespace()
            let writer = ThumbnailCache(namespace: namespace, rootDirectory: root)
            let reader = ThumbnailCache(namespace: namespace, rootDirectory: root)
            writer.configure(accountUID: "acct-A", key: byteCacheTestKey)
            reader.configure(accountUID: "acct-A", key: byteCacheTestKey)
            let photo = uid()
            writer.storeToDisk(png(), for: photo)
            let path = reader.diskURL(for: photo)
            let replacement = Data([2])

            let stale = ThumbnailCache.$didReadDiskBlobForTesting.withValue(
                { try? replacement.write(to: path, options: .atomic) },
                operation: { probing ? reader.hasAuthenticatedDiskData(photo) : reader.diskData(for: photo) != nil })

            #expect(try Data(contentsOf: path) == replacement)
            #expect(!stale)
            #expect(!reader.hasUsableDiskData(photo))
        }
    #endif

    @Test func validatedPresenceDoesNotSurviveAnUnreadableReplacement() throws {
        let root = uniqueRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: root)
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let photo = uid("memoized-presence")
        let token = cache.captureWriterGeneration()
        let url = cache.diskURL(for: photo)
        #expect(cache.storeToDisk(png(), for: photo, ifCurrent: token) == .stored)
        #if DEBUG
            ThumbnailCache.$didReadDiskBlobForTesting.withValue(
                { Issue.record("A matching validation proof should not reopen the file") },
                operation: { #expect(cache.hasUsableDiskData(photo)) })
        #else
            #expect(cache.hasUsableDiskData(photo))
        #endif

        try FileManager.default.removeItem(at: url)
        #expect(!cache.hasUsableDiskData(photo))
        #expect(cache.storeToDisk(png(), for: photo, ifCurrent: token) == .stored)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(cache.diskData(for: photo) == nil)
        #expect(!cache.hasUsableDiskData(photo))

        try FileManager.default.removeItem(at: url)
        #expect(cache.storeToDisk(png(), for: photo, ifCurrent: token) == .stored)
        try Data([1]).write(to: url, options: .atomic)
        #expect(!cache.hasUsableDiskData(photo))
    }

    @Test func storeReportsIoFailureWhenCacheDirectoryCannotBeWritten() throws {
        let root = uniqueRoot()
        let blockedDirectory = root.appendingPathComponent("forced.enc")
        try Data([0x01]).write(to: blockedDirectory)
        let cache = ThumbnailCache(namespace: "forced", rootDirectory: root)
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)

        let result = cache.storeToDisk(png(), for: uid("io-failure"), ifCurrent: cache.captureWriterGeneration())

        #expect(result == .ioFailure)
    }

    @Test func configurationSanitizesMemoryBudget() {
        #expect(ThumbnailCacheConfiguration(dataMemoryBudgetBytes: 0).dataMemoryBudgetBytes == 1)
        #expect(ThumbnailCacheConfiguration(dataMemoryBudgetBytes: 42).dataMemoryBudgetBytes == 42)
        #expect(ThumbnailCacheConfiguration(diskByteBudgetBytes: -1).diskByteBudgetBytes == 0)
        #expect(ThumbnailCache.defaultDiskByteBudget(for: "thumbnail") == nil)
        #expect(ThumbnailCacheConfiguration.defaultPreviewDiskBudgetBytes == 2_147_483_648)
        #expect(
            ThumbnailCache.defaultDiskByteBudget(for: "preview")
                == ThumbnailCacheConfiguration.defaultPreviewDiskBudgetBytes)
    }

    @Test func automaticThumbnailDiskCapKeepsNewestDataWithinBound() async throws {
        let cache = ThumbnailCache(
            namespace: uniqueNamespace(),
            derivative: "thumbnail",
            configuration: ThumbnailCacheConfiguration(diskByteBudgetBytes: 200),
            rootDirectory: uniqueRoot()
        )
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let old = uid("automatic-cap-old")
        let keepA = uid("automatic-cap-a")
        let keepB = uid("automatic-cap-b")

        cache.storeToDisk(Data(repeating: 0x11, count: 64), for: old)
        cache.storeToDisk(Data(repeating: 0x22, count: 64), for: keepA)
        cache.storeToDisk(Data(repeating: 0x33, count: 64), for: keepB)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)],
            ofItemAtPath: cache.diskURL(for: old).path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2)],
            ofItemAtPath: cache.diskURL(for: keepA).path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 3)],
            ofItemAtPath: cache.diskURL(for: keepB).path
        )

        await cache.flushAutomaticDiskCap()

        #expect(cache.diskSizeBytes() <= 200)
        #expect(cache.diskData(for: old) == nil)
        #expect(cache.diskData(for: keepB) != nil)
    }

    @Test func byteCapDoesNotAccountForAFileThatCouldNotBeDeleted() throws {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let photo = uid("failed-cap-deletion")
        let generation = cache.captureWriterGeneration()
        #expect(cache.storeToDisk(png(), for: photo, ifCurrent: generation) == .stored)

        let blobURL = cache.diskURL(for: photo)
        let cacheDirectory = blobURL.deletingLastPathComponent()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: cacheDirectory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: cacheDirectory.path
            )
        }

        #expect(cache.enforceByteCap(0, ifCurrent: generation) == false)
        #expect(FileManager.default.fileExists(atPath: blobURL.path))
        #expect(cache.diskSizeBytes() > 0)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: cacheDirectory.path
        )
        #expect(cache.enforceByteCap(0, ifCurrent: generation))
        #expect(FileManager.default.fileExists(atPath: blobURL.path) == false)
        #expect(cache.diskSizeBytes() == 0)
    }

    @Test func reusedInstanceDoesNotReturnAccountADataToAccountB() async {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        let photo = uid("reused-account")
        let accountAData = Data("account-a".utf8)
        let accountBData = Data("account-b".utf8)
        let accountBKey = SymmetricKey(size: .bits256)

        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        await cache.store(accountAData, for: photo)
        #expect(await cache.data(for: photo) == accountAData)

        cache.configure(accountUID: "acct-B", key: accountBKey)
        #expect(await cache.data(for: photo) == nil)
        await cache.store(accountBData, for: photo)
        #expect(await cache.data(for: photo) == accountBData)
    }

    @Test func capturedWriterCannotLandAfterDestructiveClear() async {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let photo = uid("late-writer")
        let token = cache.captureWriterGeneration()
        let entered = AsyncLatch()
        let release = AsyncLatch()

        let lateWriter = Task.detached {
            await entered.signal()
            await release.wait()
            return cache.storeToDisk(Data("late".utf8), for: photo, ifCurrent: token)
        }
        await entered.wait()
        await cache.clear()
        await release.signal()

        #expect(await lateWriter.value == .stale)
        #expect(cache.has(photo) == false)
    }

    @Test func destructiveClearRejectsLatePreviewWriter() async {
        let cache = ThumbnailCache(
            namespace: uniqueNamespace(),
            derivative: "preview",
            rootDirectory: uniqueRoot()
        )
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let photo = uid("late-preview")
        let token = cache.captureWriterGeneration()
        let entered = AsyncLatch()
        let release = AsyncLatch()

        let lateWriter = Task.detached {
            await entered.signal()
            await release.wait()
            return cache.storeToDisk(Data("late-preview".utf8), for: photo, ifCurrent: token)
        }
        await entered.wait()
        await cache.clear()
        await release.signal()

        #expect(await lateWriter.value == .stale)
        #expect(cache.has(photo) == false)
    }

    @Test func nonAuthoritativeScopeCannotDeleteEncryptedBlobs() async {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let retained = uid("retained-cached")
        let unknown = uid("unknown-cached")
        cache.storeToDisk(png(), for: retained)
        cache.storeToDisk(png(), for: unknown)
        let source = sourceGraph(retaining: [retained], authoritative: false)
        let session = cache.captureSessionLease()
        #expect(cache.bindDerivedDataEpoch(source.graph.runtimeEpoch, sessionLease: session))

        let result = cache.reconcile(with: source.scope)

        #expect(result == .deferred)
        #expect(cache.diskData(for: retained) == png())
        #expect(cache.diskData(for: unknown) == nil)
        #expect(FileManager.default.fileExists(atPath: cache.diskURL(for: unknown).path))
    }

    /// A Recently Deleted report that can lack trashed photos (the stored listing could not be read, #1617) holds
    /// the thumbnail sweep: the first sweep after it waits, and the complete report that follows keeps the listed
    /// trash. A complete report keeps the earlier behavior: the first sweep removes every thumbnail it does not name.
    @Test func anIncompleteTrashReportHoldsTheFirstSweepUntilACompleteReport() async {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let library = uid("library-photo")
        let trashed = uid("trashed-photo")
        let orphan = uid("orphan-photo")
        for photo in [library, trashed, orphan] { cache.storeToDisk(png(), for: photo) }
        let source = sourceGraph(retaining: [library], authoritative: true)
        let session = cache.captureSessionLease()
        #expect(cache.bindDerivedDataEpoch(source.graph.runtimeEpoch, sessionLease: session))

        let held = source.graph.setIdentitiesOutsideInventory([], isComplete: false)
        #expect(held?.thumbnailRetentionScope.isAuthoritative == false)
        #expect(cache.reconcile(with: source.graph.snapshot().thumbnailRetentionScope) == .deferred)
        // An unnamed file stays on disk but is not readable through the scope, so the check reads the disk.
        #expect(
            FileManager.default.fileExists(atPath: cache.diskURL(for: trashed).path),
            "an incomplete trash report sweeps no trashed thumbnail")
        #expect(
            FileManager.default.fileExists(atPath: cache.diskURL(for: orphan).path),
            "the held sweep removes nothing at all")

        _ = source.graph.setIdentitiesOutsideInventory([trashed], isComplete: true)
        #expect(
            cache.reconcile(with: source.graph.snapshot().thumbnailRetentionScope)
                == .reconciled(removedEntries: 1))
        #expect(cache.diskData(for: library) == png())
        #expect(cache.diskData(for: trashed) == png(), "the complete report keeps the listed trash")
        #expect(cache.diskData(for: orphan) == nil, "the first complete sweep removes what no scope names")
        #expect(!FileManager.default.fileExists(atPath: cache.diskURL(for: orphan).path))
    }

    @Test func aCompleteEmptyTrashReportLetsTheFirstSweepRemoveUnlistedThumbnails() async {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let library = uid("library-photo-absent")
        let trashed = uid("trashed-photo-absent")
        for photo in [library, trashed] { cache.storeToDisk(png(), for: photo) }
        let source = sourceGraph(retaining: [library], authoritative: true)
        let session = cache.captureSessionLease()
        #expect(cache.bindDerivedDataEpoch(source.graph.runtimeEpoch, sessionLease: session))

        _ = source.graph.setIdentitiesOutsideInventory([], isComplete: true)
        #expect(
            cache.reconcile(with: source.graph.snapshot().thumbnailRetentionScope)
                == .reconciled(removedEntries: 1))
        #expect(cache.diskData(for: library) == png())
        #expect(
            !FileManager.default.fileExists(atPath: cache.diskURL(for: trashed).path),
            "a complete report keeps the earlier first sweep")
    }

    @Test func authoritativeScopePurgesOrphansAndRejectsCapturedWriter() async throws {
        let root = uniqueRoot()
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: root)
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let retained = uid("retained-authoritative")
        let removed = uid("removed-authoritative")
        cache.storeToDisk(png(), for: retained)
        cache.storeToDisk(png(), for: removed)
        let staleWriter = cache.captureWriterGeneration()
        let checkpoint = cache.coverageCheckpointDirectory()
        try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        try Data("checkpoint".utf8).write(to: checkpoint.appendingPathComponent("state"))
        let source = sourceGraph(retaining: [retained], authoritative: true)
        let session = cache.captureSessionLease()
        #expect(cache.bindDerivedDataEpoch(source.graph.runtimeEpoch, sessionLease: session))

        let result = cache.reconcile(with: source.scope)

        #expect(result == .reconciled(removedEntries: 1))
        #expect(cache.diskData(for: retained) == png())
        #expect(cache.diskData(for: removed) == nil)
        #expect(FileManager.default.fileExists(atPath: checkpoint.path) == false)
        #expect(cache.storeToDisk(png(), for: removed, ifCurrent: staleWriter) == .stale)
    }

    @Test func delayedOlderScopeCannotRemoveResourcesAcceptedByNewerScope() async {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let retained = uid("retained")
        let added = uid("added-later")
        await cache.store(png(), for: retained)
        await cache.store(png(), for: added)
        let source = sourceGraph(retaining: [retained], authoritative: true)
        let older = source.scope
        let sourceID = SourceID("cache-source")
        let refresh = source.graph.beginRefresh(sourceID)!
        let newer = source.graph.commit(
            [retained, added].enumerated().map { offset, uid in
                .complete(
                    PhotoItem(
                        uid: uid,
                        captureTime: Date(timeIntervalSince1970: TimeInterval(offset)),
                        mediaType: "image/jpeg"
                    )
                )
            },
            validationToken: nil,
            using: refresh
        )!.thumbnailRetentionScope
        let session = cache.captureSessionLease()
        #expect(cache.bindDerivedDataEpoch(source.graph.runtimeEpoch, sessionLease: session))

        #expect(cache.reconcile(with: newer) == .reconciled(removedEntries: 0))
        #expect(cache.reconcile(with: older) == .staleScope)

        #expect(await cache.data(for: retained) == png())
        #expect(await cache.data(for: added) == png())
    }

    @Test func authoritativeAddOnlyScopeKeepsTheWriterGenerationAndCoverageCheckpoint() throws {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let retained = uid("retained-add-only")
        let added = uid("added-only")
        cache.storeToDisk(png(), for: retained)
        let source = sourceGraph(retaining: [retained], authoritative: true)
        let session = cache.captureSessionLease()
        #expect(cache.bindDerivedDataEpoch(source.graph.runtimeEpoch, sessionLease: session))
        #expect(cache.reconcile(with: source.scope) == .reconciled(removedEntries: 0))
        let existingWriter = cache.captureWriterGeneration()
        let checkpoint = cache.coverageCheckpointDirectory()
        try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        try Data("checkpoint".utf8).write(to: checkpoint.appendingPathComponent("state"))

        let refresh = source.graph.beginRefresh(SourceID("cache-source"))!
        let addedScope = source.graph.commit(
            [retained, added].enumerated().map { offset, uid in
                .complete(
                    PhotoItem(
                        uid: uid,
                        captureTime: Date(timeIntervalSince1970: TimeInterval(offset)),
                        mediaType: "image/jpeg"
                    )
                )
            },
            validationToken: nil,
            using: refresh
        )!.thumbnailRetentionScope

        #expect(cache.reconcile(with: addedScope) == .reconciled(removedEntries: 0))
        #expect(cache.storeToDisk(png(), for: retained, ifCurrent: existingWriter) == .stored)
        #expect(FileManager.default.fileExists(atPath: checkpoint.path))
    }

    @Test func secondCapPassUnderBudgetSkipsDirectoryEnumeration() async throws {
        let cache = ThumbnailCache(
            namespace: uniqueNamespace(),
            configuration: ThumbnailCacheConfiguration(diskByteBudgetBytes: 1_000_000),
            rootDirectory: uniqueRoot()
        )
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let a = uid("skip-scan-a")
        let b = uid("skip-scan-b")
        let generation = cache.captureWriterGeneration()

        #expect(cache.storeToDisk(png(), for: a, ifCurrent: generation) == .stored)
        #expect(cache.enforceByteCap(1_000_000, ifCurrent: generation))
        #expect(cache.diskUsageEstimateForTesting() == cache.diskSizeBytes())
        let afterFirstPass = cache.diskUsageEstimateForTesting()

        #expect(cache.enforceByteCap(1_000_000, ifCurrent: generation))
        #expect(cache.diskUsageEstimateForTesting() == afterFirstPass)
        #expect(cache.diskData(for: a) != nil)

        let beforeSecondStore = try #require(cache.diskUsageEstimateForTesting())
        #expect(cache.storeToDisk(png(), for: b, ifCurrent: generation) == .stored)
        let afterSecondStore = try #require(cache.diskUsageEstimateForTesting())
        #expect(afterSecondStore - beforeSecondStore > 0)
        #expect(cache.diskData(for: b) != nil)

        await cache.clear()
        #expect(cache.diskUsageEstimateForTesting() == 0)
    }

    @Test func explicitCapPassAfterFurtherStoresStillEvicts() throws {
        // Originals have no automatic budget and rely on explicit passes. Stored bytes must still count, or a
        // pass after further writes would trust a stale under-budget estimate and leave the cache over its cap.
        let cache = ThumbnailCache(namespace: uniqueNamespace(), derivative: "original", rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let first = uid("explicit-cap-a")
        let second = uid("explicit-cap-b")

        cache.storeToDisk(Data(repeating: 0x11, count: 300), for: first)
        #expect(cache.enforceByteCap(1_000_000, ifCurrent: cache.captureWriterGeneration()))
        let firstSize = try #require(cache.diskUsageEstimateForTesting())
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: cache.diskURL(for: first).path)

        cache.storeToDisk(Data(repeating: 0x22, count: 300), for: second)
        #expect(try #require(cache.diskUsageEstimateForTesting()) > firstSize)
        #expect(cache.enforceByteCap(firstSize + 1, ifCurrent: cache.captureWriterGeneration()))

        #expect(cache.diskData(for: first) == nil)
        #expect(cache.diskData(for: second) != nil)
        #expect(cache.diskUsageEstimateForTesting() == cache.diskSizeBytes())
    }

    @Test func failedClearLeavesEstimateUnknownAndNextCapPassEvicts() async throws {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), derivative: "original", rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let first = uid("failed-clear-a")

        cache.storeToDisk(Data(repeating: 0x11, count: 300), for: first)

        let directory = cache.diskURL(for: first).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }

        await cache.clear()

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        #expect(cache.diskData(for: first) != nil)
        #expect(cache.diskUsageEstimateForTesting() == nil)
        #expect(cache.enforceByteCap(0, ifCurrent: cache.captureWriterGeneration()))
        #expect(cache.diskSizeBytes() == 0)
    }

    @Test func failedSignOutClearLeavesEstimateUnknown() throws {
        let cache = ThumbnailCache(namespace: uniqueNamespace(), derivative: "original", rootDirectory: uniqueRoot())
        cache.configure(accountUID: "acct-A", key: byteCacheTestKey)
        let first = uid("failed-signout-clear-a")

        cache.storeToDisk(Data(repeating: 0x11, count: 300), for: first)

        let directory = cache.diskURL(for: first).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }

        cache.clearForSignOut()

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        #expect(cache.diskUsageEstimateForTesting() == nil)
        #expect(cache.diskSizeBytes() > 0)

        #expect(cache.enforceByteCap(0, ifCurrent: cache.captureWriterGeneration()))
        #expect(cache.diskSizeBytes() == 0)
    }
}

@Suite("ThumbnailCacheDiskUsage")
struct ThumbnailCacheDiskUsageTests {
    @Test func writesAfterTheListingAreReAddedToTheScanResult() {
        let usage = ThumbnailCacheDiskUsage()
        let scan = usage.beginScan()
        usage.add(5)
        usage.finishScan(total: 100, token: scan)
        #expect(usage.get() == 105)
    }

    @Test func removalDuringScanDiscardsTheScanResult() {
        let usage = ThumbnailCacheDiskUsage()
        let scan = usage.beginScan()
        usage.invalidate()
        usage.finishScan(total: 100, token: scan)
        #expect(usage.get() == nil)
    }

    @Test func clearDuringScanKeepsZero() {
        let usage = ThumbnailCacheDiskUsage()
        let scan = usage.beginScan()
        usage.reset()
        usage.finishScan(total: 100, token: scan)
        #expect(usage.get() == 0)
    }
}

@Suite("ThumbnailCacheDiskCapPolicy")
struct ThumbnailCacheDiskCapPolicyTests {
    @Test func evictionTargetKeepsExactCapBelowHysteresisFloor() {
        #expect(ThumbnailCacheDiskCapPolicy.evictionTarget(capBytes: 0) == 0)
        #expect(ThumbnailCacheDiskCapPolicy.evictionTarget(capBytes: 4096) == 4096)
        #expect(ThumbnailCacheDiskCapPolicy.evictionTarget(capBytes: 63 * 1024 * 1024) == 63 * 1024 * 1024)
    }

    @Test func evictionTargetAppliesHysteresisAboveFloor() {
        let twoGiB: Int64 = 2 * 1024 * 1024 * 1024
        let fiveHundredTwelveMiB: Int64 = 512 * 1024 * 1024
        let sixtyFourMiB: Int64 = 64 * 1024 * 1024
        let thirtyTwoMiB: Int64 = 32 * 1024 * 1024

        #expect(ThumbnailCacheDiskCapPolicy.evictionTarget(capBytes: twoGiB) == twoGiB - sixtyFourMiB)
        #expect(
            ThumbnailCacheDiskCapPolicy.evictionTarget(capBytes: fiveHundredTwelveMiB)
                == fiveHundredTwelveMiB - thirtyTwoMiB)
    }
}
