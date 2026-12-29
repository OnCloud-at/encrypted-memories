import Foundation
import PhotosCore
import UploadCore

/// Fills the file name index from `links/fetch_metadata` responses.
///
/// The timeline metadata pass hands over the names of the links it read anyway. A library that finished its pass
/// before names were kept gets one backfill: the photos without a stored name, 150 per request, at maintenance
/// priority. Each batch commits on its own, so an app end loses at most the batch in flight.
enum PhotoNameFill {
    struct Outcome: Equatable, Sendable {
        var requests = 0
        var recorded = 0
        /// Names not written because a rename or removal arrived while their batch was read.
        var superseded = 0
        /// The backfill stopped before it covered every photo: the runtime withdrew permission.
        var deferred = false
    }

    typealias PageReader = ([AlbumPhotoLinkBody], Set<String>, String) -> [PhotoUID: String]

    /// Each fetched page unlocks the parent lazily and clears it before the store write or another request.
    static func reader(crypto: DriveCrypto, parent: UnlockableKey) -> PageReader {
        { links, requested, volumeID in
            crypto.withParentRing(parent) { ring in
                names(in: links, requested: requested, volumeID: volumeID, decrypt: { try? ring.decryptName($0) })
            }
        }
    }

    /// The names of the requested links of one response, by photo. A name that does not decrypt is recorded empty,
    /// so that photo is not requested again until an event changes it.
    static func names(
        in links: [AlbumPhotoLinkBody], requested: Set<String>, volumeID: String, decrypt: (String) -> String?
    ) -> [PhotoUID: String] {
        var names: [PhotoUID: String] = [:]
        for link in links {
            guard let linkID = link.linkID, requested.contains(linkID) else { continue }
            names[PhotoUID(volumeID: volumeID, nodeID: linkID)] = link.name.flatMap(decrypt) ?? ""
        }
        return names
    }

    /// Reads the names of the given photos that have no stored name. It stops without an error when `permits`
    /// turns false and continues in a later pass. `nameKey` is asked once, before the first request, and only when
    /// a name is missing.
    static func backfill(
        nodeIDs: [String],
        volumeID: String,
        store: PhotoNameStore,
        permits: () async -> Bool,
        nameKey: () async throws -> PageReader,
        fetch: ([String]) async throws -> [AlbumPhotoLinkBody],
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> Outcome {
        var outcome = Outcome()
        guard await permits() else {
            outcome.deferred = true
            return outcome
        }
        guard let recorded = store.recordedNodeIDs(volumeID: volumeID) else { return outcome }
        let missing = Array(Set(nodeIDs).subtracting(recorded)).sorted()
        guard !missing.isEmpty else { return outcome }
        try Task.checkCancellation()
        guard await permits() else {
            outcome.deferred = true
            return outcome
        }
        let readPage = try await nameKey()
        let size = UploadDedupePipeline.protonDuplicateBatchSize
        for start in stride(from: 0, to: missing.count, by: size) {
            try Task.checkCancellation()
            guard await permits() else {
                outcome.deferred = true
                return outcome
            }
            let batch = Array(missing[start..<min(start + size, missing.count)])
            let token = store.forgetToken
            let links = try await ProtonRequestContext.$priority.withValue(.maintenance) {
                try await fetch(batch)
            }
            outcome.requests += 1
            try Task.checkCancellation()
            var names = readPage(links, Set(batch), volumeID)
            // A photo that the response lacks has no readable name now; an event or rename brings it back.
            for nodeID in batch where names[PhotoUID(volumeID: volumeID, nodeID: nodeID)] == nil {
                names[PhotoUID(volumeID: volumeID, nodeID: nodeID)] = ""
            }
            switch store.record(names, unlessForgottenSince: token) {
            case .written: outcome.recorded += names.count
            // A rename or removal arrived during the read; the batch stays without rows and the next backfill reads it.
            case .superseded: outcome.superseded += names.count
            case .failed: throw PhotoNameFillError.storeUnavailable
            }
            await Task.yield()
        }
        return outcome
    }
}

enum PhotoNameFillError: Error {
    case storeUnavailable
}

/// Runs the name backfill as its own task, after the metadata pass that scheduled it returned. The pass therefore
/// publishes its page results, and a newer inventory starts its pass, without waiting for name reads. A newer backfill
/// cancels the running one and starts after it ended; nothing starts after `close()`.
final class PhotoNameBackfillQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var completion: WorkCompletion?
    private var closed = false

    var isRunning: Bool { lock.withLock { task != nil } }

    func schedule(_ operation: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard !closed else { return }
            let previous = task
            previous?.cancel()
            let completion = WorkCompletion()
            self.completion = completion
            task = Task(priority: .background) { [weak self] in
                defer { completion.finish() }
                await previous?.value
                if !Task.isCancelled { await operation() }
                self?.lock.withLock {
                    if self?.completion === completion { self?.task = nil }
                }
            }
        }
    }

    /// Cancels the running backfill and admits no new one.
    func close() {
        let current = lock.withLock {
            closed = true
            return task
        }
        current?.cancel()
    }

    /// Returns when the last scheduled backfill ended.
    func wait() async {
        let current = lock.withLock { task }
        await current?.value
    }

    func waitOrCancellation() async {
        let current = lock.withLock { completion }
        await current?.wait()
    }
}
