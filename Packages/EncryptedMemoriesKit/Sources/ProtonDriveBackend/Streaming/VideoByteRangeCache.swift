import CryptoKit
import Foundation
import MediaByteCache
import PhotosCore

/// One revision of a photo or video. Blocks of another revision hold other content.
struct MediaRevision: Hashable, Sendable {
    let uid: PhotoUID
    let id: String
}

/// On-disk cache of the *encrypted* blocks of opened videos and originals, keyed by revision + block index, so
/// opening one again (or seeking back over watched regions) reuses bytes instead of re-downloading. We persist
/// the encrypted block - not the decrypted plaintext - so no clear video content lands on disk; the
/// decrypt happens in memory on read (mirroring Proton Drive Web, which keeps decrypted bytes only in
/// the page's memory and never persists them). The limit follows the free storage and evicts the oldest file first.
///
/// Thread-safe (NSLock); the resource loader hits this from its serving queue + detached tasks.
public final class VideoByteRangeCache: @unchecked Sendable {
    public static let shared = VideoByteRangeCache()

    let root: URL
    private let lock = NSLock()
    /// Filesystem work runs on one dedicated queue so range-serving tasks never block the cooperative executor.
    private let ioQueue = DispatchQueue(label: "me.proton.photos.video-byte-range-cache", qos: .utility)
    private let limit: @Sendable (_ cacheBytes: Int64, _ directory: URL) -> Int64
    private let fm = FileManager.default
    /// Shared fence used by detached range fetches that can return after `clearAll()`.
    private let writerGeneration = CacheWriterGeneration()
    private let runtimeState: LibraryRuntimeState
    private var storageTask: Task<Void, Never>?
    private var sizeOnDisk: Int?

    struct Lookup: Sendable {
        fileprivate let file: CacheFileRead?
        let ticket: CacheWriterGeneration.Token

        var encrypted: Data? { file?.data }
    }

    struct EncryptedBlock: Sendable {
        let data: Data
        var cached: Lookup?
    }

    init(
        rootDirectory: URL? = nil,
        runtimeState: LibraryRuntimeState = .shared,
        limit: @escaping @Sendable (_ cacheBytes: Int64, _ directory: URL) -> Int64 = {
            VideoByteRangeCache.limit(cacheBytes: $0, directory: $1)
        }
    ) {
        self.limit = limit
        self.runtimeState = runtimeState
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.root =
            rootDirectory
            ?? caches.appendingPathComponent("EncryptedMemories/video-blocks", isDirectory: true)
        // Reads do not require the directory. The first store or clear creates it on the I/O queue.
        storageTask = Task { [weak self, runtimeState] in
            var cleared = false
            for await snapshot in runtimeState.updates() {
                if snapshot.storagePressure != .critical {
                    cleared = false
                } else if !cleared {
                    // An event that arrived too late does not count, so the next critical event still clears.
                    cleared = await self?.clearIfStorageIsCritical() ?? true
                }
            }
        }
    }

    deinit { storageTask?.cancel() }

    /// Every limit is at least the floor, so a smaller cache fits without a look at the free space. The floor also
    /// applies while the free space is unknown.
    static func limit(
        cacheBytes: Int64, directory: URL,
        availableCapacity: (URL) -> Int64? = DeviceStorage.availableCapacity(at:)
    ) -> Int64 {
        let floor = DiskCacheBudgetPolicy.openedMediaFloorBytes
        guard cacheBytes > floor else { return floor }
        return DiskCacheBudgetPolicy.openedMediaLimit(
            cacheBytes: cacheBytes, directory: directory, availableCapacity: availableCapacity) ?? floor
    }

    /// Stable, filesystem-safe directory name for a revision (SHA-256 hex of volume~node~revision).
    private func dir(for revision: MediaRevision) -> URL {
        let digest = SHA256.hash(
            data: Data("\(revision.uid.volumeID)~\(revision.uid.nodeID)~\(revision.id)".utf8))
        return root.appendingPathComponent(digest.lowercaseHexString, isDirectory: true)
    }

    private func file(for revision: MediaRevision, block: Int) -> URL {
        dir(for: revision).appendingPathComponent("\(block).blk")
    }

    /// False while the device is almost full; then a loaded block does not reach the disk.
    var storesBlocks: Bool { runtimeState.snapshot().storagePressure.permitsDiskWrite(for: .video) }

    /// Whether the block is on disk, without reading it. A block that is removed right after only loads again.
    func contains(_ revision: MediaRevision, block: Int) -> Bool {
        fm.fileExists(atPath: file(for: revision, block: block).path)
    }

    /// The encrypted bytes of one block: from disk (`hit`), else from `load`. With an owner they are then kept on disk.
    func encryptedBlock(
        _ revision: MediaRevision, block: Int, ownerGeneration: CacheWriterGeneration.Token?,
        publicationOwner: VideoCacheWriteOwner? = nil, load: () async throws -> Data
    ) async throws -> EncryptedBlock {
        let lookup = await lookupAsync(revision, block: block)
        if let encrypted = lookup.encrypted { return EncryptedBlock(data: encrypted, cached: lookup) }
        let encrypted = try await load()
        if let ownerGeneration {
            await storeAsync(
                revision, block: block, encrypted: encrypted, ticket: lookup.ticket,
                ownerGeneration: ownerGeneration, publicationOwner: publicationOwner)
        }
        return EncryptedBlock(data: encrypted)
    }

    /// Captures one ticket before checking disk. The caller passes the same ticket to `store`, so concurrent
    /// misses for one block cannot consume another request's generation.
    func lookup(_ revision: MediaRevision, block: Int) -> Lookup {
        let url = file(for: revision, block: block)
        let ticket = writerGeneration.capture()
        let file: CacheFileRead? = lock.withLock {
            guard let read = CacheFileRead(at: url) else {
                return nil
            }
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.deletingLastPathComponent().path)
            return read
        }
        return Lookup(file: file, ticket: ticket)
    }

    /// Async cache lookup for range-serving paths. The synchronous method remains for diagnostics and tests.
    func lookupAsync(_ revision: MediaRevision, block: Int) async -> Lookup {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(returning: self.lookup(revision, block: block))
            }
        }
    }

    /// Captures the generation owned by one long-lived prefetch or resource-loader lifetime. Every later
    /// block store must carry this owner token in addition to its per-miss lookup ticket.
    func captureOwnerGeneration() -> CacheWriterGeneration.Token {
        writerGeneration.capture()
    }

    /// Persists a block's encrypted bytes for the exact lookup ticket, then enforces the limit. A missing,
    /// failed, or cancelled request carries no cache-side reservation and therefore cannot leak state.
    @discardableResult
    func store(
        _ revision: MediaRevision,
        block: Int,
        encrypted: Data,
        ticket: CacheWriterGeneration.Token,
        ownerGeneration: CacheWriterGeneration.Token,
        publicationOwner: VideoCacheWriteOwner? = nil
    ) -> Bool {
        // A fresh post-clear lookup must not let an old owner write. Equality also rejects a stale miss
        // ticket when a caller mixes requests from different generations.
        guard ticket == ownerGeneration else { return false }
        guard storesBlocks else { return false }
        let d = dir(for: revision)
        // Keep the generation fence across the complete write and limit pass. This establishes the one
        // lock order used by this cache: generation first, then cache. clearAll uses the same order.
        return writerGeneration.performIfCurrent(ownerGeneration) {
            lock.withLock { () -> Bool in
                guard storesBlocks else { return false }
                try? fm.createDirectory(at: d, withIntermediateDirectories: true)
                let url = d.appendingPathComponent("\(block).blk")
                let previousTotal = sizeOnDiskLocked()
                let oldSize = fileSize(url)
                let publish = { () -> Bool in
                    do {
                        try encrypted.write(to: url, options: .atomic)
                    } catch {
                        return false
                    }
                    self.sizeOnDisk = max(0, previousTotal - oldSize + encrypted.count)
                    return true
                }
                // The owner fence covers publication, not the later limit scan. Close waits at most
                // for this block's write, and queued writes recheck ownership on the I/O queue.
                let published = publicationOwner.map { $0.performIfOpen(publish) ?? false } ?? publish()
                guard published else { return false }
                enforceLimitLocked(keep: d.lastPathComponent)
                return true
            }
        } ?? false
    }

    /// Async cache store for range-serving paths. Size accounting and eviction stay serialized with writes.
    @discardableResult
    func storeAsync(
        _ revision: MediaRevision,
        block: Int,
        encrypted: Data,
        ticket: CacheWriterGeneration.Token,
        ownerGeneration: CacheWriterGeneration.Token,
        publicationOwner: VideoCacheWriteOwner? = nil
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                continuation.resume(
                    returning: self.store(
                        revision,
                        block: block,
                        encrypted: encrypted,
                        ticket: ticket,
                        ownerGeneration: ownerGeneration,
                        publicationOwner: publicationOwner
                    ))
            }
        }
    }

    /// Clears the whole block cache (wired to the existing "delete cache" Settings action).
    public func clearAll() {
        // Advance before deleting. Tickets are per lookup, so late old requests cannot consume a new miss.
        writerGeneration.invalidateAndPerform {
            lock.withLock { removeAllLocked() }
        }
        PhotoDiagnostics.shared.emit("VideoCache", ["action": "clearAll"])
    }

    /// The size is measured again afterwards, because a removal can fail.
    private func removeAllLocked() {
        try? fm.removeItem(at: root)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        sizeOnDisk = nil
    }

    /// Removes the unusable block only if it is still the file that the lookup read.
    func remove(_ revision: MediaRevision, block: Int, matching lookup: Lookup) {
        _ = writerGeneration.performIfCurrent(lookup.ticket) {
            lock.withLock {
                let url = file(for: revision, block: block)
                guard lookup.file?.matchesFile(at: url) == true else { return }
                try? fm.removeItem(at: url)
                sizeOnDisk = nil
            }
        }
    }

    /// Async reset for UI-facing cache controls. It joins the dedicated I/O queue before returning.
    public func clearAllAsync() async {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                self.clearAll()
                continuation.resume()
            }
        }
    }

    func sizeOnDiskAsync() async -> Int64 {
        await withCheckedContinuation { continuation in
            ioQueue.async { continuation.resume(returning: Int64(self.lock.withLock { self.sizeOnDiskLocked() })) }
        }
    }

    private func clearIfStorageIsCritical() async -> Bool {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                // Keep the owner generation so an open player can cache new blocks after recovery.
                let generation = self.writerGeneration.capture()
                let cleared = self.writerGeneration.performIfCurrent(generation) {
                    self.lock.withLock { () -> Bool in
                        guard self.runtimeState.snapshot().storagePressure == .critical else { return false }
                        self.removeAllLocked()
                        return true
                    }
                }
                continuation.resume(returning: cleared ?? false)
            }
        }
    }

    // MARK: - Limit

    /// Evicts least-recently-used directories until under the limit. Coarse-grained (per file, by
    /// the directory's newest mtime) - cheap and good enough; the blocks of one file live or die
    /// together, which keeps a partially-played file fully reusable.
    private func enforceLimitLocked(keep: String) {
        var total = sizeOnDiskLocked()
        let limit = limit(Int64(total), root)
        guard total > limit else { return }
        let dirs =
            (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]))
            ?? []
        let sorted =
            dirs
            .filter { $0.lastPathComponent != keep }  // never evict the file being opened
            .sorted { mtime($0) < mtime($1) }  // oldest first
        for d in sorted where total > limit {
            let size = directorySize(d)
            guard (try? fm.removeItem(at: d)) != nil else { continue }
            total = max(0, total - size)
            sizeOnDisk = total
            PhotoDiagnostics.shared.emit(
                "VideoCache",
                [
                    "action": "evict", "dir": d.lastPathComponent, "freed": "\(size)", "sizeOnDisk": "\(total)",
                ])
        }
    }

    private func sizeOnDiskLocked() -> Int {
        if let sizeOnDisk { return sizeOnDisk }
        let measured = directorySize(root)
        sizeOnDisk = measured
        return measured
    }

    private func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    private func mtime(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func directorySize(_ url: URL) -> Int {
        guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let f as URL in e {
            total += (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }
}

extension ThumbnailCacheGroup {
    /// The bytes of these caches and of the blocks of opened videos and originals, for the cache size in Settings.
    public func diskSizeBytesWithBlocks() async -> Int64 {
        await diskSizeBytes() + VideoByteRangeCache.shared.sizeOnDiskAsync()
    }
}
