import Foundation

// MARK: - Drag-out staging

/// Failure surfaced by ``DragOutStager``.
public enum DragOutStagingFailure: Error, Sendable, Equatable {
    case cancelled
    case diskSpaceInsufficient(required: Int64, available: Int64)
    case writeFailed(String)
}

/// Stages decrypted originals for an active drag session, platform-neutral (Foundation only).
///
/// Strategy A: `beginPreflight`+staging start immediately at drag begin, bounded by
/// `maxConcurrentWrites`. Completed items sit as stable plaintext files inside
/// `stagingDirectory` until cleanup. Plaintext lives only as transient files on disk; the receiver of a
/// drop gets its own copy (`NSItemProvider` file options `[]`), so `finishAndCleanup()` removes every
/// file of the session, handed-over ones included.
public actor DragOutStager {
    private let fileProvider: any OriginalFileProvider
    private let stagingDirectory: URL
    private let safetyMarginBytes: Int64
    private let maxConcurrentWrites: Int
    private let runtimeState: LibraryRuntimeState
    /// Read when a file is written, so a setting changed during a long drag applies to every later file.
    private let removeLocationWhenSharing: @Sendable () -> Bool

    private enum JobState {
        case pending
        case running(Task<Void, Never>)
        case staged(URL)
        case failed(DragOutStagingFailure)
    }

    private var jobs: [PhotoUID: JobState] = [:]
    private var queue: [PhotoUID] = []
    private var runningCount = 0
    private var progressHandler: (@Sendable (PhotoUID, Double) -> Void)?
    /// Nonisolated progress fan-out; updated from the actor whenever the handler changes.
    private let progressRelay = ProgressRelay()
    /// True once `beginPrefetch` entered this stager; distinguishes "registry not built yet"
    /// from "job already cleaned up" in `awaitStaged`.
    private var didBeginPrefetch = false
    /// True after `cancelAll`/`finishAndCleanup`; ends pre-prefetch parking in `awaitStaged`.
    private var isCancelled = false
    /// The still of each Live Photo motion of this session, by the motion's UID; the motion takes the name that its
    /// still received (`OriginalFileNaming.livePhotoMotionFilename`).
    private var stillOfMotion: [PhotoUID: PhotoUID] = [:]
    /// The still names of the current session. Every job answers and asks the store of the session that started it,
    /// and a cleanup starts a new store: a job that ends after the cleanup still finds its session's names, and the
    /// next session of a reused stager starts without them.
    private var stillNames = OutboundStillNames()

    public init(
        fileProvider: any OriginalFileProvider,
        stagingDirectory: URL,
        safetyMarginBytes: Int64 = 128 * 1024 * 1024,
        maxConcurrentWrites: Int = 2,
        runtimeState: LibraryRuntimeState = .shared,
        removeLocationWhenSharing: @escaping @Sendable () -> Bool = { PrivacyExportPolicy.isEnabled() }
    ) {
        self.fileProvider = fileProvider
        self.stagingDirectory = stagingDirectory
        self.safetyMarginBytes = safetyMarginBytes
        self.maxConcurrentWrites = max(1, maxConcurrentWrites)
        self.runtimeState = runtimeState
        self.removeLocationWhenSharing = removeLocationWhenSharing
    }

    deinit {
        // A stager that goes away without a cleanup leaves its files for the next sweep.
        DragOutSessionRegistry.shared.remove(stagingDirectory)
    }

    /// The shared `DragOut` folder of the temporary directory: it holds one subfolder for each drag session. Sign-out
    /// removes it, and `sweepAbandonedSessions` empties it of sessions that no stager owns.
    public static func sharedStagingDirectory(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> URL {
        temporaryDirectory.standardizedFileURL.appendingPathComponent("DragOut", isDirectory: true)
    }

    /// A fresh staging directory for one drag session, below the shared `DragOut` folder of the temporary
    /// directory. A per-session subdirectory keeps concurrent sessions from sweeping each other's in-flight
    /// downloads: a cleanup removes only the folder of its own session.
    public static func makeSessionStagingDirectory() -> URL {
        sharedStagingDirectory().appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// Removes every entry of the shared `DragOut` folder that no live stager owns: the files that a session left
    /// behind when the app ended before its cleanup ran, or when its stager went away without one. A session that
    /// still stages, and one that waits for its delivery grace, stays untouched. Links are removed, never followed.
    /// Returns false when an entry could not be removed.
    @discardableResult
    public static func sweepAbandonedSessions(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> Bool {
        removeSessions(in: temporaryDirectory) { !DragOutSessionRegistry.shared.contains($0) }
    }

    /// The app quits: removes every entry of the shared `DragOut` folder, also the sessions that still stage or wait
    /// for their delivery grace, because no grace cleanup runs after the process ends. A receiver that already got its
    /// file keeps it: it holds its own copy. Links are removed, never followed. Returns false when an entry could not be
    /// removed.
    @discardableResult
    public static func endAllSessions(
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> Bool {
        removeSessions(in: temporaryDirectory) { _ in true }
    }

    private static func removeSessions(in temporaryDirectory: URL, where shouldRemove: (URL) -> Bool) -> Bool {
        let root = sharedStagingDirectory(temporaryDirectory: temporaryDirectory)
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil)
        else { return !FileManager.default.fileExists(atPath: root.path) }
        var swept = true
        for entry in entries where shouldRemove(entry) {
            do {
                try TransientPlaintextPurge.removeWithoutFollowingLinks(at: entry, boundary: root)
            } catch {
                swept = false
            }
        }
        return swept
    }

    // MARK: - Public API

    /// Sums known item sizes, checks the staging volume, then starts staging every item
    /// immediately (FIFO, bounded by `maxConcurrentWrites`). Unknown size ⇒ `nil`
    /// `totalKnownBytes` and the preflight allows (progress UI handles sizing).
    @discardableResult
    public func beginPrefetch(items: [PhotoItem]) async -> DragOutPreflightDecision {
        precondition(!items.isEmpty, "DragOutStager.beginPrefetch needs at least one item")
        // Marks the session as started for `awaitStaged`'s pre-prefetch parking. Every job of this call is
        // marked before the first await, so once this flag is observable each waiting load handler sees a
        // final job state, never the half-filled registry of an in-progress call.
        didBeginPrefetch = true
        isCancelled = false
        DragOutSessionRegistry.shared.insert(stagingDirectory)
        var totalKnownBytes: Int64? = 0
        for item in items {
            if let size = size(for: item) {
                totalKnownBytes = (totalKnownBytes ?? 0) + Int64(size)
            } else {
                totalKnownBytes = nil
                break
            }
        }
        let free = DeviceStorage.availableCapacity(at: stagingDirectory) ?? 0
        let decision = DragOutPolicy.preflight(
            totalKnownBytes: totalKnownBytes,
            freeDiskBytes: free,
            safetyMarginBytes: safetyMarginBytes
        )
        if !decision.isAllowed, case .insufficientDiskSpace(let required, let available)? = decision.blockReason {
            // Mark every preflight-failed job before the first await: a load handler that beats this stager
            // onto the actor while the still-name recording below suspends must observe the concrete
            // disk-space failure, never a registry gap that reads as cancelled.
            let refused = items.filter { jobs[$0.uid] == nil }
            for item in refused {
                jobs[item.uid] = .failed(.diskSpaceInsufficient(required: required, available: available))
            }
            // A preflight-failed item never stages, so no job ever records the result its Live Photo
            // motion waits for. Record the nil result directly, as every other session item does.
            let stillNames = self.stillNames
            for item in refused {
                await stillNames.record(nil, for: item.uid)
            }
            return decision
        }

        // Directory must exist before the first .download file appears.
        try? FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        stillOfMotion.merge(OutboundMedia.stillsByMotion(in: items)) { first, _ in first }
        for item in items {
            guard jobs[item.uid] == nil else { continue }
            jobs[item.uid] = .pending
            queue.append(item.uid)
        }
        pumpQueue()
        return decision
    }

    /// Suspends until the item's file is fully staged. Success is a stable plaintext URL inside
    /// `stagingDirectory`.
    public func awaitStaged(uid: PhotoUID) async -> Result<URL, DragOutStagingFailure> {
        var parkedTooLong = 0
        while true {
            switch jobs[uid] {
            case .staged(let url):
                if FileManager.default.fileExists(atPath: url.path) {
                    return .success(url)
                }
                // File vanished underneath us; cleanup took it.
                return .failure(.cancelled)
            case .failed(let failure):
                return .failure(failure)
            case nil:
                if !didBeginPrefetch, !isCancelled {
                    // The system's load handler can beat this stager's `beginPrefetch` task onto
                    // the actor; park briefly until the job registry exists. Bounded so a stager
                    // whose prefetch never arrives fails the drop instead of hanging it.
                    parkedTooLong += 1
                    if parkedTooLong <= 400 {  // ~2 s at 5 ms per pass
                        try? await Task.sleep(nanoseconds: 5_000_000)
                        continue
                    }
                }
                // Job finished and was cleaned up (cancelAll/finishAndCleanup), or prefetch
                // never arrived in time.
                return .failure(.cancelled)
            case .pending, .running:
                // Park briefly; the job's completion mutates state in this actor.
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }

    /// Sets per-item progress, fraction 0…1. Passing `nil` clears the handler.
    public func setProgressHandler(_ handler: (@Sendable (PhotoUID, Double) -> Void)?) {
        progressHandler = handler
        progressRelay.update(handler)
    }

    /// Drag session ended: cancel in-flight work and delete every staged file, also the ones that a load handed to
    /// the system. The caller waits its delivery grace first; the receiver of a drop holds its own copy by then.
    public func finishAndCleanup() async {
        await cancelAll()
    }

    /// Cancel everything (drag cancelled) and delete all staged files.
    public func cancelAll() async {
        isCancelled = true
        cancelJobsLocked()
        for (_, state) in jobs {
            if case .staged(let url) = state {
                try? FileManager.default.removeItem(at: url)
            }
        }
        jobs.removeAll()
        queue.removeAll()
        removeOrphanDownloadFiles()
        // From here no file of the session is left, so a sweep may take the folder.
        DragOutSessionRegistry.shared.remove(stagingDirectory)
        // Last: this await lets finishing jobs into the actor, and the registry is already empty then.
        await endStillNameSession()
    }

    // MARK: - Internals

    /// Ends every still-name wait of this session and gives the next session a new store. A job of the ended
    /// session keeps its own store, so its motion still gets the name its still recorded before the stop.
    private func endStillNameSession() async {
        let ended = stillNames
        stillNames = OutboundStillNames()
        await ended.abandonAll()
    }

    /// Looks up a size via `OriginalFileProvider`'s sibling metadata when the concrete provider
    /// also conforms to `PhotoMetadataProvider`; the stager itself stays provider-agnostic.
    private func size(for item: PhotoItem) -> Int? {
        if let sized = fileProvider as? any SizedOriginalFileProvider {
            return sized.size(of: item.uid)
        }
        return nil
    }

    private func pumpQueue() {
        // A stopped session starts nothing, even when a cancelled job finishes into the actor.
        guard !isCancelled else { return }
        while runningCount < maxConcurrentWrites, !queue.isEmpty {
            let uid = queue.removeFirst()
            guard let destination = uniqueDownloadURL() else {
                jobs[uid] = .failed(.writeFailed("cannot create staging .download path"))
                continue
            }
            runningCount += 1
            let stillNames = self.stillNames
            jobs[uid] = .running(Task { await runJob(uid: uid, destination: destination, stillNames: stillNames) })
        }
    }

    private func runJob(uid: PhotoUID, destination: URL, stillNames: OutboundStillNames) async {
        let staged = await stage(uid: uid, destination: destination, stillNames: stillNames)
        await stillNames.record(staged?.lastPathComponent, for: uid)
    }

    /// Stages one item and returns its file, or nil when it failed or was cancelled.
    private func stage(uid: PhotoUID, destination: URL, stillNames: OutboundStillNames) async -> URL? {
        let activity = runtimeState.beginActivity(.userTransfer)
        defer { activity.end() }
        do {
            let relay = progressRelay
            try await fileProvider.writeOriginal(for: uid, to: destination) { fraction in
                relay.emit(uid: uid, fraction: fraction)
            }
            let removesLocation = removeLocationWhenSharing()
            let finalURL = await self.reserveFinalName(
                for: uid, downloadURL: destination, removesLocation: removesLocation, stillNames: stillNames)
            do {
                try? FileManager.default.removeItem(at: finalURL)
                let deliveredURL: URL
                if removesLocation {
                    deliveredURL = try await OriginalExportWriter.completeDownloadedOriginal(
                        from: destination, to: finalURL, removeLocation: true)
                    try FileManager.default.removeItem(at: destination)
                } else {
                    try FileManager.default.moveItem(at: destination, to: finalURL)
                    deliveredURL = finalURL
                }
                await self.finishJob(uid: uid, finalURL: deliveredURL, failure: nil)
                return deliveredURL
            } catch {
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.removeItem(at: finalURL)
                await self.finishJob(
                    uid: uid,
                    finalURL: nil,
                    failure: .writeFailed("rename failed: \(error)")
                )
                return nil
            }
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: destination)
            await self.finishJob(uid: uid, finalURL: nil, failure: .cancelled)
            return nil
        } catch {
            try? FileManager.default.removeItem(at: destination)
            await self.finishJob(uid: uid, finalURL: nil, failure: .writeFailed(String(describing: error)))
            return nil
        }
    }

    /// Atomic same-volume rename `X.download` → final unique name, reserving the target first.
    private func reserveFinalName(
        for uid: PhotoUID, downloadURL: URL, removesLocation: Bool, stillNames: OutboundStillNames
    ) async -> URL {
        var original = await Self.desiredFilename(for: uid, provider: fileProvider)
        if let still = stillOfMotion[uid], let stillName = await stillNames.name(of: still) {
            original = OriginalFileNaming.livePhotoMotionFilename(original, stillName: stillName)
        }
        // A location-free copy of a RAW photo is a JPEG; reserve that name so it never replaces another file.
        let desired = removesLocation ? LocationSanitizedCopy.outputFilename(forOriginalName: original) : original
        let reserved = await names.unique(desired)
        return stagingDirectory.appendingPathComponent(reserved)
    }

    private func finishJob(
        uid: PhotoUID,
        finalURL: URL?,
        failure: DragOutStagingFailure?
    ) {
        runningCount -= 1
        if let failure {
            // A late cancellation finishes an already-failed/removed job; never resurrect state.
            if case .running = jobs[uid] { jobs[uid] = .failed(failure) }
        } else if let finalURL {
            if case .running = jobs[uid] {
                jobs[uid] = .staged(finalURL)
            } else {
                // The session was cleaned up while this job finished. Nothing owns the file now, so it must not stay.
                try? FileManager.default.removeItem(at: finalURL)
            }
        }
        pumpQueue()
    }

    private func cancelJobsLocked() {
        for (uid, state) in jobs {
            if case .running(let task) = state { task.cancel() }
            _ = uid
        }
        runningCount = 0
    }

    private func uniqueDownloadURL() -> URL? {
        stagingDirectory.appendingPathComponent(".\(UUID().uuidString).download")
    }

    private func removeOrphanDownloadFiles() {
        let files =
            (try? FileManager.default.contentsOfDirectory(
                at: stagingDirectory, includingPropertiesForKeys: nil
            )) ?? []
        for file in files where file.pathExtension == "download" {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func desiredFilename(for uid: PhotoUID, provider: any OriginalFileProvider) async -> String {
        var meta: PhotoMetadata?
        if let lookup = provider as? any PhotoMetadataProvider {
            meta = try? await lookup.metadata(for: uid)
        }
        let ext = OriginalFileNaming.resolvedExtension(
            filename: meta?.filename,
            mimeType: meta?.mimeType,
            header: nil,
            fallbackMediaType: meta?.mimeType,
            isVideo: (meta?.mimeType ?? "").hasPrefix("video/")
        )
        let fallbackBase = "Encrypted-Memories-\(uid.nodeID)"
        return OriginalFileNaming.exportFilename(
            metadataFilename: meta?.filename,
            fallbackBase: fallbackBase,
            ext: ext
        )
    }

    /// Serialises unique final-name reservation (case-insensitive, mirroring the platform
    /// exporters) so concurrent stagings cannot clobber each other.
    private let names = UniqueNames()
}

// MARK: - Live sessions

/// The session folders that a stager owns right now, for the whole process. A sweep of the shared `DragOut` folder
/// leaves these alone: a session registers before it creates its folder and leaves the registry after its cleanup
/// removed its files.
private final class DragOutSessionRegistry: @unchecked Sendable {
    static let shared = DragOutSessionRegistry()

    private let lock = NSLock()
    private var paths: Set<String> = []

    func insert(_ directory: URL) {
        lock.lock()
        defer { lock.unlock() }
        paths.insert(directory.standardizedFileURL.path)
    }

    func remove(_ directory: URL) {
        lock.lock()
        defer { lock.unlock() }
        paths.remove(directory.standardizedFileURL.path)
    }

    func contains(_ directory: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return paths.contains(directory.standardizedFileURL.path)
    }
}

// MARK: - Progress relay

/// Bridges synchronous provider progress callbacks onto the stager actor's current handler.
/// `writeOriginal`'s `onProgress` is a synchronous `@Sendable` closure, so the handler is read
/// atomically here instead of hopping actors per chunk.
private final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (PhotoUID, Double) -> Void)?

    func update(_ handler: (@Sendable (PhotoUID, Double) -> Void)?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    func emit(uid: PhotoUID, fraction: Double) {
        lock.lock()
        let h = handler
        lock.unlock()
        h?(uid, min(max(fraction, 0), 1))
    }
}

// MARK: - Optional provider conformance seams

/// Optional capability: report a known size for a uid without touching the network. The stager
/// prefers this when computing `totalKnownBytes`; absence simply means unknown.
public protocol SizedOriginalFileProvider: Sendable {
    func size(of uid: PhotoUID) -> Int?
}

// MARK: - Unique naming

/// Name assignment for one export, so two items resolving to the same original name (`IMG_0001.HEIC` twice) get
/// `IMG_0001 2.HEIC` and so on. Case-insensitive to match the typical filesystem.
struct UniqueNameSet: Sendable {
    private var used: Set<String> = []

    init() {}

    /// Returns `name`, or `name 2`, `name 3` and so on before the extension, and reserves it.
    mutating func unique(_ name: String) -> String {
        if reserve(name) { return name }
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            if reserve(candidate) { return candidate }
            n += 1
        }
    }

    private mutating func reserve(_ name: String) -> Bool {
        used.insert(name.lowercased()).inserted
    }
}

/// Serialises `UniqueNameSet` for exports whose items finish concurrently.
public actor UniqueNames {
    private var names = UniqueNameSet()

    public init() {}

    public func unique(_ name: String) -> String { names.unique(name) }
}
